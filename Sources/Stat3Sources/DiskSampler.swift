import Darwin
import Foundation
import IOKit
import Stat3Model

public struct VolumeSnapshot: Equatable, Sendable {
    public let kind: VolumeClass, name: String, mountPoint: String
    public let totalBytes: UInt64, availableBytes: UInt64, purgeableBytes: UInt64?, usedFraction: Double

    public init(
        kind: VolumeClass, name: String, mountPoint: String,
        totalBytes: UInt64, availableBytes: UInt64, purgeableBytes: UInt64? = nil, usedFraction: Double
    ) {
        (self.kind, self.name, self.mountPoint, self.totalBytes, self.availableBytes, self.purgeableBytes, self.usedFraction) =
            (kind, name, mountPoint, totalBytes, availableBytes, purgeableBytes, usedFraction)
    }

    public var usedBytes: UInt64 { totalBytes >= availableBytes ? totalBytes - availableBytes : 0 }
}

/// Whole-machine disk throughput from `IOBlockStorageDriver` counters, plus root-volume capacity.
public final class DiskSampler {
    private var baseline = RateCounter<(UInt64, UInt64)>()
    private var volumeDevices: [String: String] = [:], volumeBaselines: [String: RateCounter<(UInt64, UInt64)>] = [:]
    private var driverEntries: [String: io_registry_entry_t] = [:]
    private let releaseEntry: (io_registry_entry_t) -> Void, uptime: () -> TimeInterval
    private let readSystemTotals: (() -> (read: UInt64, write: UInt64)?)?

    public convenience init() { self.init(readTotals: nil) }

    init(
        releaseEntry: @escaping (io_registry_entry_t) -> Void = { IOObjectRelease($0) },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        readTotals: (() -> (read: UInt64, write: UInt64)?)? = nil
    ) {
        (self.releaseEntry, self.uptime, self.readSystemTotals) = (releaseEntry, uptime, readTotals)
    }

    deinit { driverEntries.values.forEach(releaseEntry) }

    public func resetBaselines() {
        baseline.reset()
        volumeBaselines.removeAll(keepingCapacity: true)
    }

    /// One sweep over `IOBlockStorageDriver`: returns cumulative totals and, once at least 0.2 s
    /// of monotonic uptime has elapsed since the previous sweep, read/write rates.
    public func ratesAndTotals(now _: Date = Date()) -> (rates: (read: Double, write: Double)?, totals: DiskByteTotals?) {
        ratesAndTotals(uptime: uptime(), readTotals: readSystemTotals ?? totals)
    }

    func ratesAndTotals(
        uptime now: TimeInterval, readTotals: () -> (read: UInt64, write: UInt64)?
    ) -> (rates: (read: Double, write: Double)?, totals: DiskByteTotals?) {
        guard let current = readTotals() else { return (nil, nil) }
        let rates = baseline.advanceRates(to: (current.read, current.write), uptime: now).map { (read: $0.0, write: $0.1) }
        return (rates, DiskByteTotals(read: current.read, write: current.write))
    }

    /// Root utilization and mounted-volume list (slow lane: `resourceValues` per volume).
    public func capacity() -> (utilization: Double?, volumes: [VolumeSnapshot]) {
        let volumes = self.volumes()
        return (volumes.first(where: { $0.mountPoint == "/" })?.usedFraction ?? capacityUtilization(), volumes)
    }

    /// Per-volume throughput for each mounted local volume; network volumes have no local drive.
    public func volumeActivities(now _: Date = Date()) -> [String: VolumeActivity] {
        volumeActivities(uptime: uptime(), readCounters: driveByteCounters(bsdName:))
    }

    func volumeActivities(
        uptime now: TimeInterval, readCounters: (String) -> (read: UInt64, write: UInt64)?
    ) -> [String: VolumeActivity] {
        var activityByDevice: [String: VolumeActivity] = [:], seenDevices: Set<String> = []
        seenDevices.reserveCapacity(volumeDevices.count)
        for device in volumeDevices.values where seenDevices.insert(device).inserted {
            guard let counters = readCounters(device) else {
                volumeBaselines[device] = nil
                continue
            }
            if let rates = volumeBaselines[device, default: RateCounter()].advanceRates(to: (counters.read, counters.write), uptime: now) {
                activityByDevice[device] = VolumeActivity(readBytesPerSecond: rates.0, writeBytesPerSecond: rates.1)
            }
        }
        return volumeDevices.compactMapValues { activityByDevice[$0] }
    }

    func updateVolumeDevices(_ devices: [String: String]) {
        volumeDevices = devices
        pruneStaleDevices(active: Set(devices.values))
    }

    func pruneStaleDevices(active: Set<String>) {
        volumeBaselines = volumeBaselines.filter { active.contains($0.key) }
        for device in Array(driverEntries.keys) where !active.contains(device) {
            if let entry = driverEntries.removeValue(forKey: device) { releaseEntry(entry) }
        }
    }

    var cachedDriverDevices: Set<String> { Set(driverEntries.keys) }

    /// Boot volume and mounts under `/Volumes`, excluding system-owned mounts.
    private func volumes() -> [VolumeSnapshot] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let (byteCount, overflow) = MemoryLayout<Darwin.statfs>.stride.multipliedReportingOverflow(by: Int(count))
        guard !overflow, let bufferSize = Int32(exactly: byteCount) else { return [] }
        var stats = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count))
        let actual = getfsstat(&stats, bufferSize, MNT_NOWAIT)
        guard actual > 0 else { return [] }

        var result: [VolumeSnapshot] = [], devices: [String: String] = [:]
        for entry in stats.prefix(Int(actual)) {
            let mountPoint = Self.cString(fromFixedBuffer: entry.f_mntonname)
            guard !Self.systemMounts.contains(mountPoint), mountPoint == "/" || mountPoint.hasPrefix("/Volumes/"),
                  let bytes = Self.volumeByteCounts(blocks: entry.f_blocks, availableBlocks: entry.f_bavail, blockSize: entry.f_bsize) else { continue }
            let kind = Self.volumeClass(flags: entry.f_flags)
            result.append(Self.volumeSnapshot(mountPoint: mountPoint, kind: kind, totalBytes: bytes.total, rawFreeBytes: bytes.available))
            if kind != .network {
                let device = Self.cString(fromFixedBuffer: entry.f_mntfromname)
                let bsdName = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
                if !bsdName.isEmpty { devices[mountPoint] = bsdName }
            }
        }
        updateVolumeDevices(devices)
        return result.sorted { $0.totalBytes > $1.totalBytes }
    }

    static func volumeSnapshot(
        mountPoint: String, kind: VolumeClass, totalBytes total: UInt64, rawFreeBytes rawFree: UInt64,
        lookupResourceValues: (URL, Set<URLResourceKey>) -> (importantAvailable: Int64?, localizedName: String?) = {
            let values = try? $0.resourceValues(forKeys: $1)
            return (values?.volumeAvailableCapacityForImportantUsage, values?.volumeLocalizedName)
        }
    ) -> VolumeSnapshot {
        let url = URL(fileURLWithPath: mountPoint)
        // Skip synchronous resourceValues on network mounts (no APFS purgeable space; can hang stale SMB shares).
        let keys: Set<URLResourceKey> = mountPoint == "/"
            ? [.volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey]
            : [.volumeAvailableCapacityForImportantUsageKey]
        let (importantAvailable, localizedName) = kind == .network ? (nil, nil) : lookupResourceValues(url, keys)
        let important = importantAvailable.map { UInt64(max(0, $0)) }, clamped = min(max(rawFree, important ?? 0), total)
        let used = total >= clamped ? total - clamped : 0
        let name = mountPoint == "/" ? (localizedName.flatMap { $0.isEmpty ? nil : $0 } ?? "Macintosh HD") : url.lastPathComponent
        return VolumeSnapshot(kind: kind, name: name, mountPoint: mountPoint, totalBytes: total, availableBytes: clamped,
                              purgeableBytes: important.map { _ in clamped >= rawFree ? clamped - rawFree : 0 }, usedFraction: Double(used) / Double(total))
    }

    /// Multiplies `statfs` block counts by block size, rejecting zero-sized or overflowing metadata.
    static func volumeByteCounts(blocks: UInt64, availableBlocks: UInt64, blockSize: UInt32) -> (total: UInt64, available: UInt64)? {
        guard blocks > 0, blockSize > 0 else { return nil }
        let size = UInt64(blockSize)
        let (total, totalOverflow) = blocks.multipliedReportingOverflow(by: size)
        let (available, availableOverflow) = availableBlocks.multipliedReportingOverflow(by: size)
        return !totalOverflow && !availableOverflow && total > 0 ? (total, available) : nil
    }

    /// `MNT_LOCAL` absent means network; `MNT_REMOVABLE` on a local mount means removable media.
    static func volumeClass(flags: UInt32) -> VolumeClass {
        guard flags & UInt32(MNT_LOCAL) != 0 else { return .network }
        return flags & UInt32(MNT_REMOVABLE) != 0 ? .removable : .local
    }

    private static let systemMounts: Set<String> = [
        "/System/Volumes/Data", "/System/Volumes/VM", "/System/Volumes/Preboot",
        "/System/Volumes/Update", "/System/Volumes/xarts", "/System/Volumes/iSCPreboot",
        "/System/Volumes/Hardware", "/System/Volumes/Recovery", "/Volumes/Recovery",
        "/private/var/vm", "/dev",
    ]

    static func cString<T>(fromFixedBuffer buffer: T) -> String {
        withUnsafeBytes(of: buffer) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Cumulative bytes of the drive behind one BSD device, resolved once and cached.
    private func driveByteCounters(bsdName: String) -> (read: UInt64, write: UInt64)? {
        driveByteCounters(
            bsdName: bsdName, isEntryValid: { IORegistryEntryInPlane($0, kIOServicePlane) != 0 },
            resolveDriver: Self.driverEntry(forBSDName:), readStatistics: Self.statistics(of:)
        )
    }

    func driveByteCounters(
        bsdName: String,
        isEntryValid: (io_registry_entry_t) -> Bool = { _ in true },
        resolveDriver: (String) -> io_registry_entry_t?,
        readStatistics: (io_registry_entry_t) -> (read: UInt64, write: UInt64)?
    ) -> (read: UInt64, write: UInt64)? {
        if let entry = driverEntries[bsdName] {
            if isEntryValid(entry), let counters = readStatistics(entry) { return counters }
            releaseEntry(entry)
            driverEntries[bsdName] = nil
            // A hot-swapped drive can reuse the same BSD name; clear the old baseline so the new
            // drive's cumulative counters cannot produce a bogus rate spike.
            volumeBaselines[bsdName] = nil
        }
        guard let entry = resolveDriver(bsdName) else { return nil }
        guard let counters = readStatistics(entry) else {
            releaseEntry(entry)
            return nil
        }
        driverEntries[bsdName] = entry
        return counters
    }

    /// Walks from the volume's IOMedia up to its `IOBlockStorageDriver`, returning a +1 reference.
    private static func driverEntry(forBSDName bsdName: String) -> io_registry_entry_t? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return nil }
        defer { if entry != 0 { IOObjectRelease(entry) } }
        for _ in 0..<16 {
            guard let parent = IOKitSupport.parentEntry(of: entry) else { return nil }
            IOObjectRelease(entry)
            entry = parent
            if IOKitSupport.hasClassName(entry, equalTo: "IOBlockStorageDriver") {
                let found = entry
                entry = 0
                return found
            }
        }
        return nil
    }

    private func capacityUtilization() -> Double? {
        let url = URL(fileURLWithPath: "/")
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = values.volumeTotalCapacity,
              let available = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return Self.utilization(totalBytes: total, availableBytes: available)
    }

    static func utilization(totalBytes total: Int, availableBytes available: Int64) -> Double? {
        guard total > 0 else { return nil }
        let total64 = Int64(total)
        return Double(total64 - min(max(Int64(0), available), total64)) / Double(total64)
    }

    private func totals() -> (read: UInt64, write: UInt64)? {
        var read: UInt64 = 0, write: UInt64 = 0, found = false
        guard IOKitSupport.forEachService(matching: "IOBlockStorageDriver", { entry in
            guard countsTowardTotals(entry), let stats = Self.statistics(of: entry) else { return }
            found = true
            read &+= stats.read
            write &+= stats.write
        }) else { return nil }
        return found ? (read, write) : nil
    }

    nonisolated(unsafe) private static let statisticsKey = "Statistics" as CFString
    nonisolated(unsafe) private static let bytesReadKey = "Bytes (Read)" as CFString
    nonisolated(unsafe) private static let bytesWriteKey = "Bytes (Write)" as CFString

    private func countsTowardTotals(_ entry: io_registry_entry_t) -> Bool {
        guard let provider = IOKitSupport.parentEntry(of: entry) else { return true }
        defer { IOObjectRelease(provider) }
        return !IOKitSupport.hasClassName(provider, equalTo: "AppleDiskImageDevice")
    }

    private static func statistics(of entry: io_registry_entry_t) -> (read: UInt64, write: UInt64)? {
        guard let property = IOKitSupport.cfDictionaryProperty(entry, key: statisticsKey),
              let read = IOKitSupport.cfUInt64(in: property, key: bytesReadKey),
              let write = IOKitSupport.cfUInt64(in: property, key: bytesWriteKey) else { return nil }
        return (read, write)
    }
}
