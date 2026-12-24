import XCTest
import os
@testable import Stat3Sources
import Stat3Model
import Darwin

final class ProcessSamplerTests: XCTestCase {
    private func entry(
        _ pid: Int32, _ name: String, cpu: UInt64, read: UInt64, write: UInt64, memory: UInt64 = 4_096, startTime: UInt64 = 0
    ) -> ProcessSampler.Entry {
        .init(pid: pid, name: name, reading: .init(cpuTime: cpu, diskRead: read, diskWritten: write, memory: memory, startTime: startTime))
    }

    private func machTicks(forSeconds seconds: Double) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64((seconds * 1_000_000_000 * Double(info.denom) / Double(info.numer)).rounded())
    }

    private func assertActiveRates(
        _ samples: [ProcessSample]?, pid: Int32, read: Double, write: Double,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let sample = try XCTUnwrap(samples?.first { $0.pid == pid }, file: file, line: line)
        XCTAssertGreaterThan(sample.cpuFraction, 0, file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(sample.diskReadBytesPerSecond, file: file, line: line), read, accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(sample.diskWrittenBytesPerSecond, file: file, line: line), write, accuracy: 1e-6, file: file, line: line)
    }

    /// A probe: process readings need the real kernel, so this runs against the live machine.
    func testSecondSampleHasABaselineAndFindsThisProcess() async throws {
        let sampler = ProcessSampler()
        let first = await sampler.sample()
        XCTAssertNil(first, "the first frame has no delta to report")

        try await Task.sleep(nanoseconds: 250_000_000)
        let second = await sampler.sample()
        XCTAssertNotNil(second)
        let samples = try XCTUnwrap(second)
        XCTAssertFalse(samples.isEmpty)
        let selfName = ProcessInfo.processInfo.processName
        XCTAssertTrue(
            samples.contains { $0.name == selfName },
            "the test process is readable: \(samples.prefix(5).map(\.name))"
        )
    }

    /// A probe: `proc_pidpath` reads the live process table. The test process and `launchd` are
    /// both readable without privilege, and a pid that cannot exist gives no path rather than an
    /// empty string.
    func testExecutablePathNamesARealFileAndAMissingPidGivesNothing() throws {
        let own = try XCTUnwrap(ProcessPaths.executablePath(pid: getpid()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own), own)
        XCTAssertEqual(
            ProcessPaths.executablePath(pid: 1),
            "/sbin/launchd",
            "the kernel's first process has a definite path"
        )
        XCTAssertNil(ProcessPaths.executablePath(pid: 999_999))
    }

    func testRecycledPIDCpuTimeUnderflowTreatedAsFreshBaseline() async throws {
        // Direct rate computation must reject CPU time moving backwards (PID recycled).
        XCTAssertNil(ProcessSampler.computeRates(
            previous: .init(cpuTime: 1_000_000_000, diskRead: 5_000, diskWritten: 2_000, at: 100),
            current: .init(cpuTime: 50_000, diskRead: 6_000, diskWritten: 3_000, memory: 4_096), now: 101
        ), "a recycled PID whose cpuTime decreased must yield a nil delta, never UInt64 underflow")

        let sampler = ProcessSampler()
        let tick1 = await sampler.sample(now: 1_000, entries: [
            entry(100, "p100", cpu: 10_000_000_000, read: 10_000, write: 4_000, memory: 8_192),
            entry(200, "p200", cpu: 500_000_000, read: 1_000, write: 500, memory: 16_384),
        ])
        XCTAssertNil(tick1, "first sample only records baselines")

        let tick2Raw = await sampler.sample(now: 1_001, entries: [
            entry(100, "p100", cpu: 10_000, read: 20_000, write: 8_000),
            entry(200, "p200", cpu: 524_000_000, read: 3_000, write: 1_500, memory: 16_384),
        ])
        let tick2 = try XCTUnwrap(tick2Raw)
        let p100Tick2 = try XCTUnwrap(tick2.first { $0.pid == 100 })
        XCTAssertTrue(abs(p100Tick2.cpuFraction) < 1e-12 && p100Tick2.diskReadBytesPerSecond == nil && p100Tick2.diskWrittenBytesPerSecond == nil)
        try assertActiveRates(tick2, pid: 200, read: 2_000, write: 1_000)

        let tick3Raw = await sampler.sample(now: 1_002, entries: [entry(100, "p100", cpu: 24_010_000, read: 25_000, write: 9_000)])
        let tick3 = try XCTUnwrap(tick3Raw)
        let p100Tick3 = try XCTUnwrap(tick3.first { $0.pid == 100 })
        XCTAssertTrue(p100Tick3.cpuFraction > 0 && p100Tick3.cpuFraction < 10)
        XCTAssertEqual(try XCTUnwrap(p100Tick3.diskReadBytesPerSecond), 5_000, accuracy: 1e-6)
        let tick4 = await sampler.sample(now: 1_003, entries: [entry(100, "p100", cpu: 100, read: 100, write: 100)])
        XCTAssertNil(tick4)
    }

    func testProcessSamplerComputesRatesFromInjectedMonotonicUptime() async throws {
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 1_000)
        let sampler = ProcessSampler(uptime: { clock.withLock { $0 } })
        let first = await sampler.sample(entries: [entry(42, "worker", cpu: 1_000_000, read: 2_000, write: 1_000)])
        XCTAssertNil(first)
        clock.withLock { $0 += 2 }
        try assertActiveRates(await sampler.sample(entries: [entry(42, "worker", cpu: 25_000_000, read: 6_000, write: 3_000)]), pid: 42, read: 2_000, write: 1_000)
    }

    func testResetBaselinesClearsPriorDeltaBaseline() async throws {
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 1_000)
        let sampler = ProcessSampler(uptime: { clock.withLock { $0 } })
        let tick1 = await sampler.sample(entries: [entry(77, "agent", cpu: 1_000_000, read: 2_000, write: 1_000)])
        XCTAssertNil(tick1)
        clock.withLock { $0 += 2 }
        let tick2 = await sampler.sample(entries: [entry(77, "agent", cpu: 25_000_000, read: 6_000, write: 3_000)])
        XCTAssertEqual(try XCTUnwrap(tick2?.first?.diskReadBytesPerSecond), 2_000, accuracy: 1e-6)
        await sampler.resetBaselines()
        clock.withLock { $0 += 2 }
        let afterReset = await sampler.sample(entries: [entry(77, "agent", cpu: 900_000_000, read: 500_000, write: 250_000)])
        XCTAssertNil(afterReset, "first sample after resetBaselines must establish a fresh baseline")
        clock.withLock { $0 += 2 }
        try assertActiveRates(await sampler.sample(entries: [entry(77, "agent", cpu: 924_000_000, read: 504_000, write: 252_000)]), pid: 77, read: 2_000, write: 1_000)
    }

    func testComputeRatesRejectsNonFiniteCpuAndDiskRates() throws {
        XCTAssertNil(ProcessSampler.computeRates(
            previous: .init(cpuTime: 0, diskRead: 0, diskWritten: 0, at: 0),
            current: .init(cpuTime: UInt64.max, diskRead: 1_000, diskWritten: 1_000, memory: 4_096), now: Double.leastNonzeroMagnitude
        ), "non-finite CPU rate must be rejected")

        let overflowDisk = try XCTUnwrap(ProcessSampler.computeRates(
            previous: .init(cpuTime: 100, diskRead: 0, diskWritten: 0, at: 0),
            current: .init(cpuTime: 100, diskRead: UInt64.max, diskWritten: UInt64.max, memory: 4_096), now: Double.leastNonzeroMagnitude
        ))
        XCTAssertTrue(overflowDisk.cpuFraction == 0 && overflowDisk.readRate == nil && overflowDisk.writeRate == nil)
    }

    func testExecutableNameExtractsUntruncatedBasename() {
        let cases: [(String?, String?)] = [
            ("/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)",
             "Antigravity Helper (Renderer)"),
            ("/sbin/launchd", "launchd"), ("/usr/local/bin/worker/", "worker"), ("worker", "worker"),
            (nil, nil), ("", nil), ("/", nil), ("///", nil),
        ]
        for (path, expected) in cases { XCTAssertEqual(ProcessPaths.executableName(fromPath: path), expected) }
    }

    func testStartTimeMismatchRejectsPIDReuseEvenWhenCpuTimeGrows() {
        for (currentStart, shouldSucceed) in [(UInt64(2_000), false), (1_000, true)] {
            let rates = ProcessSampler.computeRates(
                previous: .init(cpuTime: 100_000, diskRead: 1_000, diskWritten: 500, at: 100, startTime: 1_000),
                current: .init(cpuTime: 500_000, diskRead: 2_000, diskWritten: 1_000, memory: 4_096, startTime: currentStart), now: 101
            )
            XCTAssertEqual(rates != nil, shouldSucceed)
        }
    }

    func testNewlySpawnedProcessReportsFirstSampleRatesOnlyWhenBaselineExists() async throws {
        let baseTicks: UInt64 = machTicks(forSeconds: 1_000)
        let machClock = OSAllocatedUnfairLock<UInt64>(initialState: baseTicks)
        let uptimeClock = OSAllocatedUnfairLock<TimeInterval>(initialState: 1_000)
        let sampler = ProcessSampler(
            uptime: { uptimeClock.withLock { $0 } },
            machNow: { machClock.withLock { $0 } }
        )

        // Cold first call must still return nil even if every process was recently spawned.
        let cold = await sampler.sample(entries: [
            entry(100, "old-holder", cpu: machTicks(forSeconds: 0.2), read: 500, write: 250, startTime: baseTicks - machTicks(forSeconds: 5)),
            entry(200, "steady", cpu: machTicks(forSeconds: 0.5), read: 1_000, write: 500, startTime: baseTicks - machTicks(forSeconds: 1)),
        ])
        XCTAssertNil(cold, "cold first call must never report lifetime averages from spawn-age alone")

        // Advance 2s and include newly spawned + reused PIDs BEFORE the existing baseline PID.
        uptimeClock.withLock { $0 += 2 }
        let tick2Mach = baseTicks + machTicks(forSeconds: 2)
        machClock.withLock { $0 = tick2Mach }

        let warmRaw = await sampler.sample(entries: [
            entry(500, "child", cpu: machTicks(forSeconds: 0.5), read: 4_000, write: 2_000, startTime: tick2Mach - machTicks(forSeconds: 1)),
            entry(501, "instant", cpu: machTicks(forSeconds: 0.025), read: 500, write: 100, startTime: tick2Mach - machTicks(forSeconds: 0.01)),
            entry(502, "too-old", cpu: machTicks(forSeconds: 10), read: 9_000, write: 9_000, startTime: tick2Mach - machTicks(forSeconds: 20)),
            entry(100, "reused", cpu: machTicks(forSeconds: 0.25), read: 1_000, write: 500, startTime: tick2Mach - machTicks(forSeconds: 0.5)),
            entry(200, "steady", cpu: machTicks(forSeconds: 1.5), read: 5_000, write: 2_500, startTime: baseTicks - machTicks(forSeconds: 1)),
        ])
        let warm = try XCTUnwrap(warmRaw)

        // Expected rates for child, sub-50ms clamped instant, reused PID, too-old (0/nil), and steady baseline.
        for (pid, cpu, read, write) in [
            (Int32(500), 0.5, 4_000.0 as Double?, 2_000.0 as Double?),
            (501, 0.5, 10_000, 2_000),
            (100, 0.5, 2_000, 1_000),
            (502, 0.0, nil, nil),
        ] {
            let sample = try XCTUnwrap(warm.first { $0.pid == pid })
            XCTAssertEqual(sample.cpuFraction, cpu, accuracy: cpu == 0 ? 1e-12 : 1e-3)
            if let read, let write {
                XCTAssertEqual(try XCTUnwrap(sample.diskReadBytesPerSecond), read, accuracy: 1e-2)
                XCTAssertEqual(try XCTUnwrap(sample.diskWrittenBytesPerSecond), write, accuracy: 1e-2)
            } else {
                XCTAssertNil(sample.diskReadBytesPerSecond)
                XCTAssertNil(sample.diskWrittenBytesPerSecond)
            }
        }
        try assertActiveRates(warm, pid: 200, read: 2_000, write: 1_000)
    }

    func testSub100msCallsCoalesceWithoutOverwritingBaseline() async throws {
        let sampler = ProcessSampler()
        func sampleWorker(_ now: TimeInterval, cpu: UInt64, read: UInt64, write: UInt64) async -> [ProcessSample]? {
            await sampler.sample(now: now, entries: [entry(42, "worker", cpu: cpu, read: read, write: write)])
        }

        // Cold warm-up at t = 1_000.0; rapid call 50ms later coalesces without overwriting baseline.
        let cold = await sampleWorker(1_000.0, cpu: 1_000_000, read: 2_000, write: 1_000)
        XCTAssertNil(cold)
        let rapidCold = await sampleWorker(1_000.05, cpu: 999_000_000, read: 999_000, write: 999_000)
        XCTAssertNil(rapidCold)

        // Sample 1s after cold computes deltas against t = 1_000.0; rapid call 50ms later returns cached samples.
        let warmRaw = await sampleWorker(1_001.0, cpu: 25_000_000, read: 6_000, write: 3_000)
        let warm = try XCTUnwrap(warmRaw)
        try assertActiveRates(warm, pid: 42, read: 4_000, write: 2_000)
        let rapidWarmRaw = await sampleWorker(1_001.05, cpu: 999_000_000, read: 999_000, write: 999_000)
        XCTAssertEqual(try XCTUnwrap(rapidWarmRaw), warm)

        // Stale gap (> maximumGap) returns nil and clears cached samples.
        let stale = await sampleWorker(1_020.0, cpu: 50_000_000, read: 10_000, write: 5_000)
        XCTAssertNil(stale)
        let rapidAfterStale = await sampleWorker(1_020.05, cpu: 999_000_000, read: 999_000, write: 999_000)
        XCTAssertNil(rapidAfterStale, "stale nil tick must clear cached warm samples")

        // resetBaselines clears coalescing state so an immediate post-reset call records a fresh baseline.
        await sampler.resetBaselines()
        let postReset = await sampleWorker(1_020.06, cpu: 60_000_000, read: 12_000, write: 6_000)
        XCTAssertNil(postReset)
        let recovered = await sampleWorker(1_021.06, cpu: 84_000_000, read: 16_000, write: 8_000)
        try assertActiveRates(recovered, pid: 42, read: 4_000, write: 2_000)
    }

    func testDuplicatePIDsAreDeduplicatedAndTransientFallbackNameIsNotCached() async throws {
        let lookupState = OSAllocatedUnfairLock<(calls: Int, resolved: String?)>(initialState: (0, nil))
        let sampler = ProcessSampler(
            uptime: { 1_000 },
            resolveName: { _ in
                lookupState.withLock {
                    $0.calls += 1
                    return $0.resolved
                }
            }
        )

        // Tick 1: transient name failure falls back to "pid 42", and duplicate PID 42 is ignored.
        let tick1Name = await sampler.name(of: 42, startTime: 5_000)
        XCTAssertEqual(tick1Name, "pid 42")
        XCTAssertEqual(lookupState.withLock(\.calls), 1)
        let cold = await sampler.sample(now: 1_000, entries: [
            entry(42, tick1Name, cpu: 1_000_000, read: 2_000, write: 1_000, startTime: 5_000),
            entry(42, "duplicate-shadow", cpu: 999_000_000, read: 999_000, write: 999_000, startTime: 5_000),
        ])
        XCTAssertNil(cold)

        // Tick 2: fallback "pid 42" was NOT cached, so name resolution retries and picks up "worker".
        lookupState.withLock { $0.resolved = "worker" }
        let tick2Name = await sampler.name(of: 42, startTime: 5_000)
        XCTAssertEqual(tick2Name, "worker")
        XCTAssertEqual(lookupState.withLock(\.calls), 2)
        let warmRaw = await sampler.sample(now: 1_001, entries: [
            entry(42, tick2Name, cpu: 25_000_000, read: 6_000, write: 3_000, startTime: 5_000),
            entry(42, "duplicate-shadow", cpu: 999_000_000, read: 999_000, write: 999_000, startTime: 5_000),
        ])
        let warm = try XCTUnwrap(warmRaw)
        XCTAssertEqual(warm.count, 1, "duplicate PID in kernel snapshot must produce only one row")
        XCTAssertEqual(warm[0].name, "worker")
        try assertActiveRates(warm, pid: 42, read: 4_000, write: 2_000)

        // Tick 3: once resolved, the real name IS cached for the same (pid, startTime).
        let tick3Name = await sampler.name(of: 42, startTime: 5_000)
        XCTAssertEqual(tick3Name, "worker")
        XCTAssertEqual(lookupState.withLock(\.calls), 2, "resolved name should be served from cache")
    }
}
