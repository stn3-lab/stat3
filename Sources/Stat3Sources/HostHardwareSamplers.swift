import Darwin
import Foundation
import IOKit
import Stat3Model

// MARK: - CPU

public struct CPUTicks: Equatable, Sendable {
    public let user, system, idle, nice: UInt32
    public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
        (self.user, self.system, self.idle, self.nice) = (user, system, idle, nice)
    }
}

public struct CPUSnapshot: Equatable, Sendable {
    /// Busy time and user (including nice) / system shares of the whole machine, all `0...1`.
    public let total, user, system: Double
    public let perCore: [Double]

    public init(total: Double, user: Double, system: Double, perCore: [Double]) {
        (self.total, self.user, self.system, self.perCore) = (total, user, system, perCore)
    }
}

/// Pure tick arithmetic, separated from Mach so it can be tested without hardware.
public enum CPUUsage {
    public static func snapshot(previous: [CPUTicks], current: [CPUTicks]) -> CPUSnapshot? {
        guard previous.count == current.count, !current.isEmpty else { return nil }
        var userSum = 0.0, systemSum = 0.0, totalSum = 0.0, perCore: [Double] = []
        perCore.reserveCapacity(current.count)
        for (old, new) in zip(previous, current) {
            let user = Double(new.user &- old.user) + Double(new.nice &- old.nice)
            let system = Double(new.system &- old.system)
            let total = user + system + Double(new.idle &- old.idle)
            userSum += user
            systemSum += system
            totalSum += total
            perCore.append(total > 0 ? (user + system) / total : 0)
        }
        guard totalSum > 0 else { return nil }
        let userRatio = userSum / totalSum, systemRatio = systemSum / totalSum
        return CPUSnapshot(total: userRatio + systemRatio, user: userRatio, system: systemRatio, perCore: perCore)
    }
}

/// Reads CPU tick counters through Mach. The first call establishes a baseline and returns nil.
public final class CPUSampler {
    private var baseline = RateCounter<[CPUTicks]>()

    public init() {}
    public func resetBaselines() { baseline.reset() }

    public func sample() -> CPUSnapshot? {
        var cpuCount: natural_t = 0, info: processor_info_array_t?, infoCount: mach_msg_type_number_t = 0
        let status = withMachHost { host_processor_info($0, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) }
        guard status == KERN_SUCCESS, let info else { return nil }
        defer {
            let size = vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: UnsafeMutableRawPointer(info))), size)
        }

        let count = Int(cpuCount), stride = Int(CPU_STATE_MAX)
        guard count > 0, stride > 0, Int(infoCount) >= count * stride else { return nil }
        let current = (0..<count).map { core -> CPUTicks in
            let base = core * stride
            return CPUTicks(
                user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
            )
        }
        guard let step = baseline.step(to: current) else { return nil }
        return CPUUsage.snapshot(previous: step.previous, current: step.current)
    }
}

// MARK: - Memory

public struct MemorySnapshot: Equatable, Sendable {
    public let totalBytes, usedBytes, appBytes, wiredBytes, compressedBytes, freeBytes: UInt64
    /// System memory pressure as a `0...1` ratio (complement of `kern.memorystatus_level`); `nil` when unreadable.
    public let pressure: Double?
    public let pageInsPages, pageOutsPages, swapUsedBytes, swapTotalBytes: UInt64

    public init(
        totalBytes: UInt64, usedBytes: UInt64, appBytes: UInt64 = 0, wiredBytes: UInt64 = 0,
        compressedBytes: UInt64 = 0, pressure: Double?, freeBytes: UInt64 = 0,
        pageInsPages: UInt64 = 0, pageOutsPages: UInt64 = 0,
        swapUsedBytes: UInt64 = 0, swapTotalBytes: UInt64 = 0
    ) {
        (self.totalBytes, self.usedBytes, self.appBytes, self.wiredBytes, self.compressedBytes, self.pressure) =
            (totalBytes, usedBytes, appBytes, wiredBytes, compressedBytes, pressure)
        (self.freeBytes, self.pageInsPages, self.pageOutsPages, self.swapUsedBytes, self.swapTotalBytes) =
            (freeBytes, pageInsPages, pageOutsPages, swapUsedBytes, swapTotalBytes)
    }

    public var utilization: Double { totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0 }
}

/// Reads physical memory through Mach (`used = app + wired + compressed`), plus unprivileged swap and pressure.
public final class MemorySampler {
    private static let totalBytes: UInt64? = Sysctl.value("hw.memsize").flatMap { ($0 as UInt64) > 0 ? $0 : nil }
    private static let pageSize = UInt64(getpagesize())

    private var pageBaseline = RateCounter<(UInt64, UInt64)>()

    public init() {}
    public func resetBaselines() { pageBaseline.reset() }

    public func sample() -> MemorySnapshot? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withMachHost { host in
            withUnsafeMutablePointer(to: &stats) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics64(host, HOST_VM_INFO64, $0, &count)
                }
            }
        }
        guard result == KERN_SUCCESS, let total = Self.totalBytes else { return nil }

        let page = Self.pageSize, wired = UInt64(stats.wire_count) * page, compressed = UInt64(stats.compressor_page_count) * page
        let internalPages = UInt64(stats.internal_page_count), purgeable = min(UInt64(stats.purgeable_count), internalPages)
        let app = (internalPages - purgeable) * page, used = min(total, app + wired + compressed)
        let pageIns = UInt64(stats.pageins), pageOuts = UInt64(stats.pageouts)
        let previous = pageBaseline.step(to: (pageIns, pageOuts))?.previous
        let swap = Self.swapUsage()

        return MemorySnapshot(
            totalBytes: total, usedBytes: used, appBytes: app, wiredBytes: wired, compressedBytes: compressed,
            pressure: Self.pressure(), freeBytes: total > used ? total - used : 0,
            pageInsPages: RateCounter.monotonicDelta(from: previous?.0, to: pageIns),
            pageOutsPages: RateCounter.monotonicDelta(from: previous?.1, to: pageOuts),
            swapUsedBytes: swap.used, swapTotalBytes: swap.total
        )
    }

    static func swapUsage() -> (used: UInt64, total: UInt64) {
        guard let usage: xsw_usage = Sysctl.value("vm.swapusage") else { return (0, 0) }
        return (usage.xsu_used, usage.xsu_total)
    }

    private static func pressure() -> Double? {
        guard let level: Int32 = Sysctl.value("kern.memorystatus_level") else { return nil }
        return min(1, max(0, Double(100 - Int(level)) / 100))
    }
}

// MARK: - GPU

public struct GPUSnapshot: Equatable, Sendable {
    public let utilization: Double?, usedBytes: UInt64?, memoryFraction: Double?

    public init(utilization: Double?, usedBytes: UInt64?, memoryFraction: Double? = nil) {
        (self.utilization, self.usedBytes, self.memoryFraction) = (utilization, usedBytes, memoryFraction)
    }
}

/// Reads GPU `PerformanceStatistics` from IORegistry (`IOAccelerator`), unprivileged.
public final class GPUSampler {
    nonisolated(unsafe) private static let performanceStatisticsKey = "PerformanceStatistics" as CFString
    nonisolated(unsafe) private static let utilizationKey = "Device Utilization %" as CFString
    nonisolated(unsafe) private static let inUseMemoryKey = "In use system memory" as CFString
    nonisolated(unsafe) private static let allocMemoryKey = "Alloc system memory" as CFString

    public init() {}

    public func sample() -> GPUSnapshot? {
        var utilization: Double?, usedBytes: UInt64?, memoryFraction: Double?
        guard IOKitSupport.forEachService(matching: "IOAccelerator", { service in
            guard let stats = IOKitSupport.cfDictionaryProperty(service, key: Self.performanceStatisticsKey) else { return }
            Self.accumulate(
                percent: IOKitSupport.cfDouble(in: stats, key: Self.utilizationKey),
                inUse: IOKitSupport.cfDouble(in: stats, key: Self.inUseMemoryKey),
                allocated: IOKitSupport.cfDouble(in: stats, key: Self.allocMemoryKey),
                utilization: &utilization, usedBytes: &usedBytes, memoryFraction: &memoryFraction
            )
        }) else { return nil }
        guard utilization != nil || usedBytes != nil else { return nil }
        return GPUSnapshot(utilization: utilization, usedBytes: usedBytes, memoryFraction: memoryFraction)
    }

    static func snapshot(from statisticsList: [[String: Any]]) -> GPUSnapshot? {
        var utilization: Double?, usedBytes: UInt64?, memoryFraction: Double?
        for statistics in statisticsList {
            accumulate(
                percent: number(statistics["Device Utilization %"]),
                inUse: number(statistics["In use system memory"]),
                allocated: number(statistics["Alloc system memory"]),
                utilization: &utilization, usedBytes: &usedBytes, memoryFraction: &memoryFraction
            )
        }
        guard utilization != nil || usedBytes != nil else { return nil }
        return GPUSnapshot(utilization: utilization, usedBytes: usedBytes, memoryFraction: memoryFraction)
    }

    private static func accumulate(
        percent: Double?, inUse: Double?, allocated: Double?,
        utilization: inout Double?, usedBytes: inout UInt64?, memoryFraction: inout Double?
    ) {
        if let percent {
            utilization = max(utilization ?? 0, min(max(percent / 100, 0), 1))
        }
        if let inUse {
            if let bytes = clampedBytes(inUse) { usedBytes = max(usedBytes ?? 0, bytes) }
            if inUse >= 0, let allocated, allocated > 0 {
                let ratio = inUse / allocated
                if ratio.isFinite { memoryFraction = max(memoryFraction ?? 0, min(max(ratio, 0), 1)) }
            }
        }
    }

    static func clampedBytes(_ value: Double) -> UInt64? {
        value.isFinite && value >= 0 && value < Double(UInt64.max) ? UInt64(value) : nil
    }

    private static func number(_ value: Any?) -> Double? {
        ((value as? NSNumber)?.doubleValue).flatMap { $0.isFinite ? $0 : nil }
    }
}

// MARK: - Core Topology & Platform Support

/// The cluster of each core from device-tree `/cpus/cpuN` `cluster-type`, in `host_processor_info` order.
public enum CoreTopology {
    public static func clusters() -> [CoreCluster]? {
        var iterator: io_iterator_t = 0
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return nil }
        defer { IOObjectRelease(cpus) }
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var found: [CoreCluster] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let raw = IOKitSupport.property(entry, key: "cluster-type")
            let text: String? = (raw as? String) ?? (raw as? Data).map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if let text, let cluster = CoreCluster(rawValue: text) { found.append(cluster) }
        }
        guard !found.isEmpty, let cpuCount: Int32 = Sysctl.value("hw.ncpu"), found.count == Int(cpuCount) else { return nil }
        return found
    }
}

func withMachHost<T>(_ body: (mach_port_t) throws -> T) rethrows -> T {
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    return try body(host)
}

extension String {
    init(cBuffer buffer: [CChar]) {
        self = buffer.withUnsafeBytes { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

enum IOKitSupport {
    static func forEachService(matching className: String, _ body: (io_service_t) -> Void) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            body(service)
        }
        return true
    }

    static func property(_ entry: io_registry_entry_t, key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func cfDictionaryProperty(_ entry: io_registry_entry_t, key: CFString) -> CFDictionary? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0) else { return nil }
        guard CFGetTypeID(unmanaged.takeUnretainedValue()) == CFDictionaryGetTypeID() else {
            unmanaged.release()
            return nil
        }
        return Unmanaged<CFDictionary>.fromOpaque(unmanaged.toOpaque()).takeRetainedValue()
    }

    static func cfUInt64(in dict: CFDictionary, key: CFString) -> UInt64? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let object = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(object) == CFNumberGetTypeID() else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var signed: Int64 = 0
        if CFNumberGetValue(number, .sInt64Type, &signed) { return UInt64(bitPattern: signed) }
        return (object as? NSNumber)?.uint64Value
    }

    static func cfDouble(in dict: CFDictionary, key: CFString) -> Double? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let object = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(object) == CFNumberGetTypeID() else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var value = 0.0
        if CFNumberGetValue(number, .float64Type, &value) { return value.isFinite ? value : nil }
        return (object as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite ? $0 : nil }
    }

    static func parentEntry(of entry: io_registry_entry_t) -> io_registry_entry_t? {
        var parent: io_registry_entry_t = 0
        return IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS ? parent : nil
    }

    static func className(of entry: io_registry_entry_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 128) { buffer in
            guard let base = buffer.baseAddress, IOObjectGetClass(entry, base) == KERN_SUCCESS else { return nil }
            return String(decoding: UnsafeRawBufferPointer(buffer).prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func hasClassName(_ entry: io_registry_entry_t, equalTo expected: StaticString) -> Bool {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 128) { buffer in
            guard let base = buffer.baseAddress, IOObjectGetClass(entry, base) == KERN_SUCCESS else { return false }
            let raw = UnsafeRawBufferPointer(buffer)
            let length = raw.firstIndex(of: 0) ?? raw.count
            return expected.withUTF8Buffer { exp in
                length == exp.count && (length == 0 || memcmp(base, exp.baseAddress, length) == 0)
            }
        }
    }

    static func properties(matching dictionary: CFMutableDictionary?) -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, dictionary)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS else {
            return nil
        }
        return properties?.takeRetainedValue() as? [String: Any]
    }
}
