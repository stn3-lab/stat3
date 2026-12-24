import Darwin
import IOKit
import XCTest
@testable import Stat3Sources
import Stat3Model

final class DiskSamplerTests: XCTestCase {
    func testMountFlagsDecideTheVolumeClass() {
        let cases: [(UInt32, VolumeClass)] = [
            (UInt32(MNT_LOCAL), .local),
            (UInt32(MNT_LOCAL) | UInt32(MNT_REMOVABLE), .removable),
            (0, .network), (UInt32(MNT_REMOVABLE), .network),
        ]
        for (flags, expected) in cases { XCTAssertEqual(DiskSampler.volumeClass(flags: flags), expected) }
    }

    func testTheBootVolumeIsClassifiedAsALocalVolume() throws {
        let volumes = DiskSampler().capacity().volumes
        let boot = try XCTUnwrap(volumes.first { $0.mountPoint == "/" })
        XCTAssertEqual(boot.kind, .local)
    }

    func testADriveCounterPairBecomesTwoRates() {
        let sampler = DiskSampler(releaseEntry: { _ in })
        sampler.updateVolumeDevices(["/Volumes/Data": "disk2s1"])
        XCTAssertTrue(sampler.volumeActivities(uptime: 1_000) { _ in (read: 1_000, write: 500) }.isEmpty)
        XCTAssertEqual(sampler.volumeActivities(uptime: 1_002) { _ in (read: 3_000, write: 1_500) }["/Volumes/Data"],
                       VolumeActivity(readBytesPerSecond: 1_000, writeBytesPerSecond: 500))
    }

    func testADriveCounterGoingBackwardsHasNoRate() {
        let sampler = DiskSampler(releaseEntry: { _ in })
        sampler.updateVolumeDevices(["/Volumes/Data": "disk2s1"])
        XCTAssertTrue(sampler.volumeActivities(uptime: 1_000) { _ in (read: 3_000, write: 500) }.isEmpty)
        XCTAssertNil(sampler.volumeActivities(uptime: 1_002) { _ in (read: 1_000, write: 1_500) }["/Volumes/Data"])
    }

    func testTheFirstVolumeSampleOnlySetsABaseline() {
        let sampler = DiskSampler()
        _ = sampler.capacity()
        XCTAssertTrue(sampler.volumeActivities(now: Date(timeIntervalSince1970: 1_000)).isEmpty, "the first reading has no previous counter, so there is no rate to claim")
    }

    /// Probe: this machine's `IOBlockStorageDriver` entries expose cumulative counters, which is
    /// what the disk activity history card prints. A machine with none returns `nil` (the card
    /// then prints `—`), so the absence is a skip with a reason, not a failure.
    func testTheCumulativeByteTotalsComeFromTheCountedDrives() throws {
        guard let totals = DiskSampler().ratesAndTotals().totals else {
            throw XCTSkip("this machine's drivers expose no cumulative byte counters")
        }
        XCTAssertGreaterThan(totals.read, 1_000_000, "bytes read since boot cannot be a rounding error")
        XCTAssertGreaterThan(totals.write, 1_000_000)
    }

    func testSinglePassRatesAndTotalsReadsCountersOncePerTick() {
        let sampler = DiskSampler()
        var sweepCount = 0
        func read(_ r: UInt64, _ w: UInt64) -> () -> (read: UInt64, write: UInt64)? {
            {
                sweepCount += 1
                return (r, w)
            }
        }
        let first = sampler.ratesAndTotals(uptime: 1_000, readTotals: read(10_000, 5_000))
        XCTAssertTrue(sweepCount == 1 && first.rates == nil && first.totals == DiskByteTotals(read: 10_000, write: 5_000))

        let second = sampler.ratesAndTotals(uptime: 1_002, readTotals: read(16_000, 9_000))
        XCTAssertTrue(sweepCount == 2 && second.totals == DiskByteTotals(read: 16_000, write: 9_000)
                      && second.rates?.read == 3_000 && second.rates?.write == 2_000)
    }

    func testCapacityUtilizationMatchesTheBootVolumeEntry() throws {
        let capacity = DiskSampler().capacity()
        let boot = try XCTUnwrap(capacity.volumes.first { $0.mountPoint == "/" })
        XCTAssertEqual(capacity.utilization, boot.usedFraction)
    }

    func testDriveByteCountersReleasesEntryOnStatisticsFailure() {
        var released: [io_registry_entry_t] = []
        let sampler = DiskSampler(releaseEntry: { released.append($0) })

        // Fresh resolution whose statistics fail must release immediately and never cache.
        XCTAssertNil(sampler.driveByteCounters(bsdName: "disk9s1", resolveDriver: { _ in 101 }, readStatistics: { _ in nil }))
        XCTAssertEqual(released, [101])
        XCTAssertTrue(sampler.cachedDriverDevices.isEmpty)

        // Successful resolution caches the handle; a subsequent failure releases both old and failed replacement.
        let ok = sampler.driveByteCounters(bsdName: "disk9s1", resolveDriver: { _ in 102 }, readStatistics: { $0 == 102 ? (100, 200) : nil })
        XCTAssertEqual(ok?.read, 100)
        XCTAssertEqual(ok?.write, 200)
        XCTAssertEqual(sampler.cachedDriverDevices, ["disk9s1"])

        XCTAssertNil(sampler.driveByteCounters(bsdName: "disk9s1", resolveDriver: { _ in 103 }, readStatistics: { _ in nil }))
        XCTAssertEqual(released, [101, 102, 103])
        XCTAssertTrue(sampler.cachedDriverDevices.isEmpty)
    }

    func testPruneStaleDevicesReleasesDriverEntriesEvenWithoutPreviousCounters() {
        var released: [io_registry_entry_t] = []
        let sampler = DiskSampler(releaseEntry: { released.append($0) })
        _ = sampler.driveByteCounters(bsdName: "disk4s1", resolveDriver: { _ in 201 }, readStatistics: { _ in (10, 20) })
        _ = sampler.driveByteCounters(bsdName: "disk5s1", resolveDriver: { _ in 202 }, readStatistics: { _ in (30, 40) })
        XCTAssertEqual(sampler.cachedDriverDevices, ["disk4s1", "disk5s1"])

        // disk5s1 unmounted; even with no entry in previousVolumeCounters, its IOKit handle must be released.
        sampler.updateVolumeDevices(["/Volumes/Keep": "disk4s1"])
        XCTAssertEqual(released, [202])
        XCTAssertEqual(sampler.cachedDriverDevices, ["disk4s1"])
    }

    func testVolumeActivitiesDeduplicatesReadsAcrossMountsSharingABSDDevice() {
        let sampler = DiskSampler(releaseEntry: { _ in })
        sampler.updateVolumeDevices(["/Volumes/Alpha": "disk7s1", "/Volumes/Beta": "disk7s1"])
        var readCalls = 0, counters: (read: UInt64, write: UInt64) = (1_000, 500)
        func sample(_ uptime: TimeInterval) -> [String: VolumeActivity] {
            sampler.volumeActivities(uptime: uptime) { device in
                XCTAssertEqual(device, "disk7s1")
                readCalls += 1
                return counters
            }
        }
        XCTAssertTrue(sample(1_000).isEmpty, "first tick establishes baseline only")
        XCTAssertEqual(readCalls, 1, "shared BSD device must only be read once per tick")

        counters = (3_000, 1_500)
        let second = sample(1_002)
        XCTAssertEqual(readCalls, 2, "shared BSD device must still only be read once on second tick")
        let expected = VolumeActivity(readBytesPerSecond: 1_000, writeBytesPerSecond: 500)
        XCTAssertEqual([second["/Volumes/Alpha"], second["/Volumes/Beta"]], [expected, expected])
    }

    func testMonotonicRatesIgnoreBackwardAndForwardWallClockJumps() throws {
        var monotonic: TimeInterval = 500, counters: (read: UInt64, write: UInt64) = (10_000, 5_000)
        let sampler = DiskSampler(releaseEntry: { _ in }, uptime: { monotonic }, readTotals: { counters })
        let wall = Date(timeIntervalSince1970: 10_000)
        XCTAssertNil(sampler.ratesAndTotals(now: wall).rates)

        for (wallOffset, nextCounters, expectedRead, expectedWrite) in [
            (-3_600.0, (UInt64(16_000), UInt64(9_000)), 3_000.0, 2_000.0),
            (3_600.0, (20_000, 11_000), 2_000.0, 1_000.0),
        ] {
            monotonic += 2
            counters = nextCounters
            let rates = try XCTUnwrap(sampler.ratesAndTotals(now: wall.addingTimeInterval(wallOffset)).rates)
            XCTAssertEqual(rates.read, expectedRead, accuracy: 1e-6)
            XCTAssertEqual(rates.write, expectedWrite, accuracy: 1e-6)
        }
    }

    func testDriveByteCountersReleasesAndReResolvesEjectedEntryOutsideServicePlane() {
        var released: [io_registry_entry_t] = []
        let sampler = DiskSampler(releaseEntry: { released.append($0) })
        let stats: (io_registry_entry_t) -> (read: UInt64, write: UInt64)? = { $0 == 301 ? (100, 200) : (500, 600) }

        // Cache handle 301, then simulate ejection from kIOServicePlane so it must be released and re-resolved.
        let initial = sampler.driveByteCounters(bsdName: "disk8s1", isEntryValid: { _ in true }, resolveDriver: { _ in 301 }, readStatistics: stats)
        XCTAssertEqual(initial?.read, 100)
        let afterEject = sampler.driveByteCounters(bsdName: "disk8s1", isEntryValid: { $0 != 301 }, resolveDriver: { _ in 302 }, readStatistics: stats)
        XCTAssertEqual(released, [301])
        XCTAssertEqual(afterEject?.read, 500)
        XCTAssertEqual(afterEject?.write, 600)
    }

    func testBoundedFixedBufferStringStopsAtNulOrBufferEnd() {
        let terminated: (CChar, CChar, CChar, CChar) = (CChar(UInt8(ascii: "/")), CChar(UInt8(ascii: "a")), 0, CChar(UInt8(ascii: "z")))
        let unterminated: (CChar, CChar, CChar, CChar) = (CChar(UInt8(ascii: "d")), CChar(UInt8(ascii: "i")), CChar(UInt8(ascii: "s")), CChar(UInt8(ascii: "k")))
        XCTAssertEqual(DiskSampler.cString(fromFixedBuffer: terminated), "/a")
        XCTAssertEqual(DiskSampler.cString(fromFixedBuffer: unterminated), "disk")
    }

    func testVolumeByteCountsRejectsOverflowAndZeroMetadata() {
        for (blocks, avail, size) in [
            (UInt64.max / 2, UInt64(10), UInt32(4_096)), (1_000, UInt64.max / 2, 4_096), (0, 0, 4_096), (1_000, 500, 0),
        ] {
            XCTAssertNil(DiskSampler.volumeByteCounts(blocks: blocks, availableBlocks: avail, blockSize: size))
        }
        let valid = DiskSampler.volumeByteCounts(blocks: 1_000, availableBlocks: 250, blockSize: 4_096)
        XCTAssertEqual(valid?.total, 4_096_000)
        XCTAssertEqual(valid?.available, 1_024_000)
    }

    func testUtilizationClampsNegativeAvailableCapacity() {
        for (total, avail, expected) in [
            (1_000, Int64(-500), 1.0 as Double?), (1_000, Int64.min, 1.0), (1_000, 2_000, 0.0), (1_000, 250, 0.75), (0, 0, nil),
        ] {
            XCTAssertEqual(DiskSampler.utilization(totalBytes: total, availableBytes: avail), expected)
        }
    }

    func testHotSwappedDriveReusingBSDNameResetsBaselineWithoutSpike() throws {
        var released: [io_registry_entry_t] = []
        let sampler = DiskSampler(releaseEntry: { released.append($0) })
        sampler.updateVolumeDevices(["/Volumes/Ext": "disk8s1"])

        var validEntry: io_registry_entry_t = 401, resolvedEntry: io_registry_entry_t = 401
        var statsByEntry: [io_registry_entry_t: (read: UInt64, write: UInt64)] = [401: (1_000, 500), 402: (50_000_000, 25_000_000)]
        func sampleAt(_ uptime: TimeInterval) -> [String: VolumeActivity] {
            sampler.volumeActivities(uptime: uptime) {
                sampler.driveByteCounters(bsdName: $0, isEntryValid: { $0 == validEntry }, resolveDriver: { _ in resolvedEntry }, readStatistics: { statsByEntry[$0] })
            }
        }

        XCTAssertTrue(sampleAt(1_000).isEmpty)
        statsByEntry[401] = (3_000, 1_500)
        XCTAssertEqual(try XCTUnwrap(sampleAt(1_002)["/Volumes/Ext"]), VolumeActivity(readBytesPerSecond: 1_000, writeBytesPerSecond: 500))

        // Hot-swap: drive 401 leaves kIOServicePlane and drive 402 takes over disk8s1, so baseline must reset.
        (validEntry, resolvedEntry) = (402, 402)
        XCTAssertTrue(sampleAt(1_004).isEmpty, "hot-swapped drive must re-baseline instead of spiking")
        XCTAssertEqual(released, [401])

        statsByEntry[402] = (50_004_000, 25_002_000)
        XCTAssertEqual(try XCTUnwrap(sampleAt(1_006)["/Volumes/Ext"]), VolumeActivity(readBytesPerSecond: 2_000, writeBytesPerSecond: 1_000))
    }
}
