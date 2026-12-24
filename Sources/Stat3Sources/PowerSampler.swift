import CoreFoundation
import Darwin
import Foundation
import IOKit

public struct PowerSnapshot: Equatable, Sendable {
    public let cpuWatts: Double?, gpuWatts: Double?, aneWatts: Double?, ramWatts: Double?

    public var totalWatts: Double? {
        let components = [cpuWatts, gpuWatts, aneWatts, ramWatts].compactMap { $0 }
        return components.isEmpty ? nil : components.reduce(0, +)
    }

    public init(cpuWatts: Double?, gpuWatts: Double?, aneWatts: Double?, ramWatts: Double?) {
        (self.cpuWatts, self.gpuWatts, self.aneWatts, self.ramWatts) = (cpuWatts, gpuWatts, aneWatts, ramWatts)
    }
}

/// Unprivileged power from IOReport. macOS 27+ uses the `CLPC` counters with an `Energy Model`
/// fallback; older systems use `Energy Model`. Channel values are energy counters; the difference
/// between two samples divided by the interval is watts. Without IOReport the sampler reports
/// unavailable, never zero.
public final class PowerSampler {
    public typealias Unavailable = IOReportUnavailable

    struct ChannelKey: Hashable { let group, name: String }

    /// CLPC descriptors are not in IOReport's public channel enumeration, so they are built from the
    /// driver bundle suffix (`com.apple.driver.<suffix>`) and firmware table indices.
    private static let clpcDrivers: [String: (cpu: UInt64, gpu: UInt64, ane: UInt64)] = [
        "AppleT6000CLPCv3": (0x47479059, 0x4519bf1e, 0x9aaa17f8),
        "AppleT6002CLPC": (0xb501816b, 0x9e2c3e8b, 0x14d5a574),
        "AppleT6020CLPC": (0xe301cd75, 0x8f34cc7a, 0x7415fb0f),
        "AppleT6022CLPC": (0x76f5fd21, 0x90624499, 0x3c097307),
        "AppleT6030CLPC": (0xbe03a01a, 0x472d6c9c, 0xb8990c38),
        "AppleT6031CLPC": (0xd81e0084, 0x1085f98b, 0x313a3be1),
        "AppleT6032CLPC": (0xf4a21308, 0x85e80513, 0x63dc8e25),
        "AppleT6041CLPC": (0x263cf1f0, 0x22e4cf59, 0x7849fb5c),
        "AppleT6050CLPC": (0xd3ab60bb, 0x27cd4ce5, 0x8c0f1c59),
        "AppleT6050dCLPC": (0x18b3010e, 0xedeca11a, 0x188bd883),
        "AppleT8103CLPCv3": (0x2cdd31f2, 0x21becf42, 0x0667fb81),
        "AppleT8112CLPC": (0xb5435137, 0x638d9d52, 0xea089c36),
        "AppleT8122CLPC": (0x54b51c99, 0xce2dd9dc, 0x960afe2f),
        "AppleT8132CLPC": (0x4a854d94, 0x3b3e3b79, 0x1ff4a9ec),
        "AppleT8140CLPC": (0x9bf54436, 0xef70589c, 0x569d941b),
        "AppleT8142CLPC": (0x43708744, 0x6a010933, 0xbc5efdf0),
        "AppleT8152CLPC": (0x485d4bfc, 0x11784654, 0x9380c6bb),
    ]

    private static let clpcIndices = (cpu: UInt32(16), gpu: UInt32(25), ane: UInt32(24))
    private static let unitScales: [String: Double] = ["mj": 1, "uj": 1e-3, "nj": 1e-6, "j": 1e3]

    private let readCurrentCounters: () -> [ChannelKey: Double]?
    private let uptime: () -> TimeInterval
    private var baseline = RateCounter<[ChannelKey: Double]>()

    public init() throws {
        let base = try IOReportLibrary.loadBaseSymbols()
        let channelGroup = try IOReportLibrary.requireSymbol("IOReportChannelGetGroup", as: IOReportLibrary.ChannelStringFn.self)
        let channelUnit = try IOReportLibrary.requireSymbol("IOReportChannelGetUnitLabel", as: IOReportLibrary.ChannelStringFn.self)
        let integerValue = try IOReportLibrary.requireSymbol("IOReportSimpleGetIntegerValue", as: IOReportLibrary.IndexedInt64Fn.self)

        guard let energyChannels = base.copyChannels(inGroup: "Energy Model") else { throw Unavailable.channels }
        let clpcChannels = Self.clpcChannels()
        var allEnergy: [NSDictionary] = [], relevantEnergy: [NSDictionary] = [], dramOnly: [NSDictionary] = []
        guard IOReportLibrary.forEachChannel(in: energyChannels, { channel in
            let dict = channel as NSDictionary
            allEnergy.append(dict)
            if let rawName = base.name(of: channel) {
                let normalized = IOReportLibrary.stripDiePrefix(rawName)
                if normalized.hasPrefix("DRAM") {
                    dramOnly.append(dict)
                    relevantEnergy.append(dict)
                } else if normalized == "GPU Energy" || normalized == "ANE" || Self.isCPUChannel(normalized) {
                    relevantEnergy.append(dict)
                }
            }
        }) else { throw Unavailable.channels }

        // Prefer CLPC counters on macOS 27+, falling back to Energy Model if the subscription is rejected.
        let clpcResult = clpcChannels.isEmpty ? nil : base.subscribe(template: energyChannels, channels: dramOnly + clpcChannels)
        let preferredEnergy = relevantEnergy.isEmpty ? allEnergy : relevantEnergy
        guard let subscription = clpcResult
                ?? base.subscribe(template: energyChannels, channels: preferredEnergy)
                ?? (relevantEnergy.isEmpty ? nil : base.subscribe(template: energyChannels, channels: allEnergy)) else {
            throw Unavailable.subscription
        }
        self.uptime = { ProcessInfo.processInfo.systemUptime }
        self.readCurrentCounters = {
            var counters: [ChannelKey: Double] = [:]
            guard subscription.forEachSampleChannel({ channel in
                guard let name = base.name(of: channel),
                      let unit = IOReportLibrary.string(channelUnit, channel),
                      let scale = Self.unitScale(for: unit) else { return }
                let key = ChannelKey(group: IOReportLibrary.string(channelGroup, channel) ?? "", name: name)
                counters[key, default: 0] += Double(integerValue(channel, 0)) * scale
            }) else { return nil }
            return counters
        }
    }

    init(
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        readCounters: @escaping () -> [ChannelKey: Double]?
    ) {
        (self.uptime, self.readCurrentCounters) = (uptime, readCounters)
    }

    public func resetBaselines() { baseline.reset() }

    /// The first call returns nil: without a previous sample there is no interval to divide by.
    public func sample(at _: Date = Date()) -> PowerSnapshot? { sample(uptime: uptime()) }

    func sample(uptime now: TimeInterval) -> PowerSnapshot? {
        guard let counters = readCurrentCounters(), let step = baseline.advance(to: counters, uptime: now) else { return nil }
        return Self.computeSnapshot(previous: step.previous, current: step.current, interval: step.interval)
    }

    private static func unitScale(for unit: String) -> Double? {
        switch unit {
        case "mJ", "mj", "MJ": 1
        case "uJ", "uj", "UJ": 1e-3
        case "nJ", "nj", "NJ": 1e-6
        case "J", "j": 1e3
        default: unitScales[unit.lowercased()]
        }
    }

    static func computeSnapshot(
        previous previousCounters: [ChannelKey: Double], current counters: [ChannelKey: Double], interval: TimeInterval
    ) -> PowerSnapshot? {
        guard interval > 0.2 else { return nil }
        var clpcCPU: [ChannelKey] = [], legacyCPU: [ChannelKey] = []
        var clpcGPU: [ChannelKey] = [], legacyGPU: [ChannelKey] = []
        var clpcANE: [ChannelKey] = [], legacyANE: [ChannelKey] = []
        var ramKeys: [ChannelKey] = []

        for key in counters.keys {
            if key.group == "CLPC" {
                switch IOReportLibrary.stripDiePrefix(key.name) {
                case "CPU Energy": clpcCPU.append(key)
                case "GPU Energy": clpcGPU.append(key)
                case "ANE": clpcANE.append(key)
                default: break
                }
            } else if key.group == "Energy Model" {
                let normalized = IOReportLibrary.stripDiePrefix(key.name)
                if normalized == "GPU Energy" { legacyGPU.append(key) }
                else if normalized == "ANE" { legacyANE.append(key) }
                else if normalized.hasPrefix("DRAM") { ramKeys.append(key) }
                else if isCPUChannel(normalized) { legacyCPU.append(key) }
            }
        }

        let cpuKeys = clpcCPU.isEmpty ? legacyCPU : clpcCPU
        let gpuKeys = clpcGPU.isEmpty ? legacyGPU : clpcGPU
        let aneKeys = clpcANE.isEmpty ? legacyANE : clpcANE
        guard !cpuKeys.isEmpty || !gpuKeys.isEmpty || !aneKeys.isEmpty || !ramKeys.isEmpty else { return nil }

        func anyChanged(_ keys: [ChannelKey]) -> Bool { keys.contains { counters[$0] != previousCounters[$0] } }
        guard anyChanged(cpuKeys) || anyChanged(gpuKeys) || anyChanged(aneKeys) || anyChanged(ramKeys) else { return nil }

        func watts(_ keys: [ChannelKey]) -> Double? {
            guard !keys.isEmpty else { return nil }
            var total = 0.0
            for key in keys {
                guard let current = counters[key], let previous = previousCounters[key],
                      let w = RateCounter.rate(from: previous, to: current, interval: interval, divisor: 1_000) else { return nil }
                total += w
            }
            return total.isFinite ? total : nil
        }

        let (cpu, gpu, ane, ram) = (watts(cpuKeys), watts(gpuKeys), watts(aneKeys), watts(ramKeys))
        guard cpu != nil || gpu != nil || ane != nil || ram != nil else { return nil }
        return PowerSnapshot(cpuWatts: cpu, gpuWatts: gpu, aneWatts: ane, ramWatts: ram)
    }

    /// CPU power is summed over per-core channels; their sum matches the aggregate channel.
    private static func isCPUChannel(_ name: String) -> Bool {
        guard let underscore = name.firstIndex(of: "_") else { return false }
        let cluster = name[..<underscore], rest = name[name.index(after: underscore)...]
        guard (cluster.hasPrefix("EACC") || cluster.hasPrefix("PACC")), rest.hasPrefix("CPU") else { return false }
        let number = rest.dropFirst(3)
        return !number.isEmpty && number.allSatisfy(\.isNumber)
    }

    private static func clpcChannels() -> [NSMutableDictionary] {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else { return [] }
        var result: [NSMutableDictionary] = []
        _ = IOKitSupport.forEachService(matching: "AppleCLPC") { service in
            guard let bundle = IOKitSupport.property(service, key: "CFBundleIdentifier") as? String, bundle.hasPrefix("com.apple.driver."),
                  let driver = clpcDrivers[String(bundle.dropFirst("com.apple.driver.".count))] else { return }
            var driverID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &driverID) == KERN_SUCCESS else { return }
            for (index, key, name) in [(clpcIndices.cpu, driver.cpu, "CPU Energy"), (clpcIndices.gpu, driver.gpu, "GPU Energy"), (clpcIndices.ane, driver.ane, "ANE")] {
                result.append(channel(driverID: driverID, id: (UInt64(index) << 32) | key, name: name))
            }
        }
        return result
    }

    private static func channel(driverID: UInt64, id: UInt64, name: String) -> NSMutableDictionary {
        // IOReportTypes.h: simple integer, power category, one element; energy in nJ.
        let channelType: UInt64 = 1 | (2 << 16) | (1 << 32), unit: UInt64 = (3 << 56) | (118 << 32)
        return NSMutableDictionary(dictionary: [
            "DriverID": NSNumber(value: driverID), "DriverName": "AppleCLPC",
            "IOReportGroupName": "CLPC", "IOReportSubGroupName": "Energy Counters",
            "IOReportChannelInfo": ["IOReportChannelUnit": NSNumber(value: unit)],
            "LegendChannel": [NSNumber(value: id), NSNumber(value: channelType), name],
        ])
    }
}
