import XCTest
@testable import Stat3Model

final class SampleTests: XCTestCase {
    private typealias M = ModelTestSupport
    private let identity = M.identity()
    private let now = M.referenceDate

    private func freshness(offset: TimeInterval?, cadence: Cadence) -> Freshness {
        Freshness.evaluate(lastSeen: offset.map { now.addingTimeInterval($0) }, cadence: cadence, now: now)
    }

    func testSampleRoundTripAndValidation() throws {
        let scalar = try Sample(
            series: SeriesKey(metric: identity, attributes: ["core": "0"]),
            timestamp: Date(timeIntervalSince1970: 100), value: .scalar(42)
        )
        XCTAssertEqual(try M.roundTrip(scalar), scalar)

        let dist = try Sample(
            series: SeriesKey(metric: identity),
            timestamp: Date(timeIntervalSince1970: 200), value: .distribution(count: 7, sum: 12.5)
        )
        XCTAssertEqual(try M.roundTrip(dist), dist)

        let key = SeriesKey(metric: identity)
        for value in [SampleValue.scalar(.nan), .scalar(.infinity), .scalar(-.infinity), .distribution(count: 1, sum: .infinity)] {
            M.assertThrows(try Sample(series: key, timestamp: Date(), value: value), SampleError.nonFiniteValue)
        }
        for badTS in [TimeInterval.nan, .infinity, -.infinity] {
            M.assertThrows(
                try Sample(series: key, timestamp: Date(timeIntervalSinceReferenceDate: badTS), value: .scalar(1)),
                SampleError.nonFiniteTimestamp
            )
        }
        M.assertThrows(
            try Sample(series: SeriesKey(metric: M.identity(source: "")), timestamp: Date(), value: .scalar(1)),
            SampleError.invalidSeries
        )

        let badTimestampJSON = #"{"series":{"metric":{"source":"local","resource":"host-1","name":"system.cpu.utilization"},"attributes":{}},"timestamp":1e400,"value":{"scalar":{"_0":1}}}"#
        let badValueJSON = #"{"series":{"metric":{"source":"local","resource":"host-1","name":"system.cpu.utilization"},"attributes":{}},"timestamp":0,"value":{"scalar":{"_0":1e400}}}"#
        XCTAssertThrowsError(try M.decode(Sample.self, badTimestampJSON))
        XCTAssertThrowsError(try M.decode(Sample.self, badValueJSON))
    }

    func testFreshnessThresholdsUnknownCadenceAndClockChanges() {
        XCTAssertEqual(freshness(offset: nil, cadence: .declared(1)), .unavailable(reason: .noData))
        XCTAssertTrue(freshness(offset: -5, cadence: .declared(1)).isFresh)
        XCTAssertEqual(freshness(offset: -10, cadence: .declared(1)), .stale(lastSeen: now.addingTimeInterval(-10), reason: .intervalMissed))
        XCTAssertTrue(freshness(offset: -20, cadence: .declared(10)).isFresh)
        XCTAssertFalse(freshness(offset: -31, cadence: .declared(10)).isFresh)
        XCTAssertEqual(freshness(offset: 30, cadence: .declared(1)), .stale(lastSeen: now.addingTimeInterval(30), reason: .clockChanged))

        // Unknown cadence ages instead of claiming a missed interval, while future timestamps still flag clockChanged.
        let two = freshness(offset: -2, cadence: .unknown)
        let hour = freshness(offset: -3_600, cadence: .unknown)
        XCTAssertEqual(two, .aged(lastSeen: now.addingTimeInterval(-2)))
        XCTAssertEqual(hour, .aged(lastSeen: now.addingTimeInterval(-3_600)))
        XCTAssertFalse(two.isFresh)
        XCTAssertTrue(two.isAvailable)
        XCTAssertTrue(hour.isAvailable, "an hour-old reading still draws")
        XCTAssertEqual(freshness(offset: 30, cadence: .unknown), .stale(lastSeen: now.addingTimeInterval(30), reason: .clockChanged))

        XCTAssertTrue(freshness(offset: -20, cadence: .observed(10)).isFresh)
        XCTAssertEqual(freshness(offset: -31, cadence: .observed(10)), .stale(lastSeen: now.addingTimeInterval(-31), reason: .intervalMissed))

        for bad in [Cadence.declared(.infinity), .declared(.nan), .observed(.infinity), .declared(.greatestFiniteMagnitude)] {
            XCTAssertEqual(freshness(offset: -100, cadence: bad), .aged(lastSeen: now.addingTimeInterval(-100)))
        }
    }
}

final class CadenceTests: XCTestCase {
    private func dates(_ offsets: [TimeInterval]) -> [Date] {
        offsets.map { ModelTestSupport.referenceDate.addingTimeInterval($0) }
    }

    func testCadenceResolutionAndTimestampSpacings() {
        XCTAssertEqual(Cadence.resolve(declared: 8, spacings: [2, 2, 2]), .declared(8))
        XCTAssertEqual(Cadence.resolve(declared: 8, spacings: [2, 2, 2]).interval, 8)
        XCTAssertEqual(Cadence.resolve(declared: nil, spacings: [10, 10, 10, 10]), .observed(10))
        // Lower quartile ignores a sleep-sized gap.
        XCTAssertEqual(Cadence.resolve(declared: nil, spacings: [600, 10, 10, 10, 10]).interval, 10)
        XCTAssertEqual(Cadence.resolve(declared: nil, spacings: []), .unknown)
        XCTAssertNil(Cadence.resolve(declared: nil, spacings: []).interval)
        XCTAssertEqual(Cadence.resolve(declared: 0, spacings: [5, 5]), .observed(5))
        XCTAssertEqual(Cadence.resolve(declared: .infinity, spacings: [5, 5]), .observed(5))
        XCTAssertEqual(Cadence.resolve(declared: .nan, spacings: [.infinity, .nan]), .unknown)
        XCTAssertNil(Cadence.declared(.infinity).interval)
        XCTAssertNil(Cadence.observed(.infinity).interval)
        XCTAssertNil(Cadence.observed(spacings: [.infinity, .nan]))

        XCTAssertEqual(Cadence.spacings(dates([0, 2, 4, 10])), [2, 2, 6])
        XCTAssertEqual(Cadence.spacings(dates([0])), [])
        XCTAssertEqual(Cadence.spacings([]), [])
    }
}

final class CoreClusterAveragesTests: XCTestCase {
    func testClusterAveragesHandleValidMismatchedAndEmptyInputs() {
        let averages = CoreClusterAverages.of(perCore: [0.2, 0.4, 0.6], clusters: [.efficiency, .performance, .performance])
        XCTAssertEqual(averages?[.efficiency] ?? -1, 0.2, accuracy: 1e-12)
        XCTAssertEqual(averages?[.performance] ?? -1, 0.5, accuracy: 1e-12)
        XCTAssertNil(CoreClusterAverages.of(perCore: [0.2, 0.4, 0.6], clusters: [.performance, .performance]))
        XCTAssertNil(CoreClusterAverages.of(perCore: [], clusters: []))
    }
}

final class ProcessSampleTests: XCTestCase {
    private func sample(
        _ pid: Int32, name: String? = nil, cpu: Double = 0, memory: UInt64 = 0, read: Double? = nil, write: Double? = nil
    ) -> ProcessSample {
        ProcessSample(
            pid: pid, name: name ?? "proc\(pid)", cpuFraction: cpu, memoryBytes: memory,
            diskReadBytesPerSecond: read, diskWrittenBytesPerSecond: write
        )
    }

    func testTopProcessesByCPUMemoryAndDisk() {
        let cpuTop = ProcessSample.top([sample(1, cpu: 0.05, memory: 10), sample(2, cpu: 2.4, memory: 20), sample(3, cpu: 0.8, memory: 30)], by: .cpu, count: 2)
        XCTAssertEqual(cpuTop.map(\.pid), [2, 3])
        XCTAssertEqual(cpuTop.first?.cpuFraction, 2.4)
        XCTAssertEqual(ProcessSample.top([sample(1, cpu: 1, memory: 100), sample(2, cpu: 0, memory: 900)], by: .memory, count: 5).map(\.pid), [2, 1])

        let diskSamples = [sample(1, memory: 10, read: 1_000, write: 1_000), sample(2, memory: 10), sample(3, memory: 10, read: 5_000)]
        XCTAssertEqual(ProcessSample.top(diskSamples, by: .disk, count: 5).map(\.pid), [3, 1])
        XCTAssertTrue(ProcessSample.top([sample(1, cpu: 1, memory: 1)], by: .cpu, count: 0).isEmpty)

        XCTAssertEqual(sample(1, read: 300, write: 200).diskBytesPerSecond, 500)
        XCTAssertNil(sample(2).diskBytesPerSecond)

        let sortSamples = [sample(1, read: 100, write: 900), sample(2, read: 600, write: 600), sample(3, read: nil, write: 50)]
        for (order, expected) in [(ProcessSample.DiskProcessSort.automatic, [Int32(1), 2, 3]), (.read, [2, 1]), (.write, [1, 2, 3])] {
            XCTAssertEqual(ProcessSample.topDisk(sortSamples, order: order, count: 3).map(\.pid), expected)
        }
    }

    func testCombiningProcessesSumsCompleteMetricsAndPreservesAnonymousEntries() throws {
        let combined = ProcessSample.combined([
            sample(10, name: "mdworker", cpu: 0.2, memory: 100),
            sample(11, name: "mdworker", cpu: 0.5, memory: 200),
            sample(12, name: "other", cpu: 0.1, memory: 50),
        ])
        XCTAssertEqual(combined.map(\.name), ["mdworker", "other"])
        let group = try XCTUnwrap(combined.first)
        XCTAssertEqual(group.cpuFraction, 0.7)
        XCTAssertEqual(group.memoryBytes, 300)
        XCTAssertEqual(group.pid, 11, "the busiest member represents the group")

        let partial = ProcessSample.combined([
            sample(1, name: "worker", cpu: 1, memory: 1, read: 100, write: 100),
            sample(2, name: "worker", cpu: 1, memory: 1),
        ])
        XCTAssertEqual(partial.count, 1)
        XCTAssertNil(partial[0].diskReadBytesPerSecond, "one unreadable member makes the whole group unknown, not partial")
        XCTAssertNil(partial[0].diskWrittenBytesPerSecond)

        let anonymous = [sample(1, name: "", cpu: 0.1, memory: 1), sample(2, name: "pid 2", cpu: 0.2, memory: 1), sample(3, name: "pid 2", cpu: 0.3, memory: 1)]
        XCTAssertEqual(ProcessSample.combined(anonymous).map(\.pid), [1, 2, 3])

        let saturated = ProcessSample.combined([
            sample(1, name: "huge", memory: UInt64.max - 10),
            sample(2, name: "huge", memory: 50),
        ])
        XCTAssertEqual(saturated.first?.memoryBytes, UInt64.max)
    }
}
