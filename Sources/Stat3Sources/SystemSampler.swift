import Darwin
import Foundation
import Stat3Model

/// One pass over the local, unprivileged system readings the first version ships.
public final class SystemSampler {
    private typealias M = BuiltinMetrics
    private let interval: TimeInterval
    private let descriptorList: [MetricDescriptor]
    private let scalarSeriesKeys: [MetricName: SeriesKey]
    private var attributedSeriesKeys: [SamplePass.CacheID: SeriesKey] = [:]
    private let cpuSampler = CPUSampler(), memorySampler = MemorySampler(), diskSampler = DiskSampler()
    private let networkSampler = NetworkSampler(), gpuSampler = GPUSampler(), batteryCollector = BatteryCollector()
    private let thermalSampler: ThermalSampler
    private let powerSampler = try? PowerSampler(), frequencySampler = try? FrequencySampler()
    /// The battery state from the last slow pass; `nil` on a machine without a battery.
    public private(set) var batteryStatus: BatteryStatus?
    /// Reading the device tree costs an IORegistry walk; the grouping never changes while the
    /// process lives, so it is read once.
    private let coreClusters: [CoreCluster]? = CoreTopology.clusters()
    /// Mount point → class from the last slow pass. The UI reads it as structured snapshot data;
    /// keeping it out of the series attributes preserves the volume history's identity.
    public private(set) var volumeClasses: [String: VolumeClass] = [:]
    /// Mount point → the physical drive's live throughput, read on the fast lane. Like the class,
    /// this is structured data: it is not a measurement of the volume itself.
    public private(set) var volumeActivity: [String: VolumeActivity] = [:]
    /// Cumulative bytes read / written since boot from the last fast pass; `nil` when the machine's
    /// drivers expose no byte counters.
    public private(set) var diskByteTotals: DiskByteTotals?

    public init(resource: ResourceID, interval: TimeInterval = 1, thermalSampler: ThermalSampler = ThermalSampler()) {
        precondition(resource.isValid, "SystemSampler needs a valid resource id")
        (self.interval, self.thermalSampler) = (interval, thermalSampler)
        // Every built-in metric is collected locally. Deriving the map keeps this descriptor list
        // from drifting out of sync with `BuiltinMetrics.all`.
        let list = BuiltinMetrics.all.compactMap { try? $0.descriptor(source: "local", resource: resource) }
        self.descriptorList = list
        self.scalarSeriesKeys = Dictionary(uniqueKeysWithValues: list.map { ($0.identity.name, SeriesKey(metric: $0.identity, attributes: .empty)) })
    }

    /// Drops delta sampler baselines so the next sample establishes fresh reference counters
    /// instead of emitting sleep-spanning spikes or diluted rates.
    public func resetBaselines() {
        cpuSampler.resetBaselines()
        memorySampler.resetBaselines()
        diskSampler.resetBaselines()
        networkSampler.resetBaselines()
        powerSampler?.resetBaselines()
        frequencySampler?.resetBaselines()
    }

    func resetFrequencyBaseline() { frequencySampler?.resetBaselines() }

    /// One pass. Fast metrics (CPU, memory, load, disk, network) are read every call; the slow
    /// ones (GPU, temperature, fans, frequency, power) only when `includeSlow` is set, because the
    /// SMC sweep and the IOReport reads cost far more than everything else together.
    public func sample(
        now: Date = Date(), includeSlow: Bool = true, slowInterval: TimeInterval? = nil, monitorsFrequency: Bool = true
    ) -> SourceBatch {
        var attributedKeys: [SamplePass.CacheID: SeriesKey] = [:]
        swap(&attributedKeys, &attributedSeriesKeys)
        var pass = SamplePass(scalarSeriesKeys: scalarSeriesKeys, attributedKeys: attributedKeys, now: now, expectedSampleCount: includeSlow ? 64 : 32)
        defer { swap(&attributedSeriesKeys, &pass.attributedKeys) }

        collectCPU(into: &pass)
        collectMemory(into: &pass)
        collectLoad(into: &pass)
        collectDiskActivity(into: &pass)
        collectNetwork(into: &pass)

        // The expensive half: SMC thermal sensors, IOReport frequency and power, the GPU reader,
        // and the per-volume capacity queries. Skipped entirely when nothing on screen shows them.
        if includeSlow {
            collectDiskCapacity(into: &pass)
            collectGPU(into: &pass)
            collectThermal(into: &pass)
            collectFrequency(into: &pass, monitorsFrequency: monitorsFrequency)
            collectPower(into: &pass)
            collectBattery(into: &pass, now: now)
        }

        // Wall-clock time since boot (`kern.boottime`), not `ProcessInfo.systemUptime`: the latter
        // stops while the machine sleeps, whereas wall-clock uptime counts the whole interval.
        pass.recordOptional((M.uptime, Self.bootTime().map { max(0, now.timeIntervalSince($0)) }), unavailable: .sourceError("kern.boottime unreadable"))

        return SourceBatch(
            descriptors: descriptorList, samples: pass.samples,
            expectedIntervals: expectedIntervals(for: pass.samples, slowInterval: slowInterval),
            unavailable: pass.unavailable
        )
    }

    private func collectCPU(into pass: inout SamplePass) {
        guard let cpu = cpuSampler.sample() else {
            return pass.markUnavailable(
                M.cpuUtilization, M.cpuUser, M.cpuSystem, M.cpuCoreUtilization,
                M.cpuPerformanceUtilization, M.cpuEfficiencyUtilization
            )
        }
        pass.record((M.cpuUtilization, cpu.total), (M.cpuUser, cpu.user), (M.cpuSystem, cpu.system))
        let hasClusters = coreClusters?.count == cpu.perCore.count
        for (index, value) in cpu.perCore.enumerated() {
            pass.record(M.cpuCoreUtilization, value, ("cpu", "\(index)"), (hasClusters ? coreClusters?[index].rawValue : nil).map { ("cluster", $0) })
        }
        let averages = CoreClusterAverages.of(perCore: cpu.perCore, clusters: coreClusters ?? [])
        pass.recordOptional((M.cpuPerformanceUtilization, averages?[.performance]), (M.cpuEfficiencyUtilization, averages?[.efficiency]), unavailable: .unsupported)
    }

    private func collectMemory(into pass: inout SamplePass) {
        guard let memory = memorySampler.sample() else {
            return pass.markUnavailable(
                M.memoryUtilization, M.memoryUsed, M.memoryLimit, M.memoryPressure, M.memoryComposition,
                M.memoryPageIns, M.memoryPageOuts, M.memorySwapUsed, M.memorySwapLimit
            )
        }
        pass.record(
            (M.memoryUtilization, memory.utilization), (M.memoryUsed, Double(memory.usedBytes)),
            (M.memoryLimit, Double(memory.totalBytes)), (M.memoryPageIns, Double(memory.pageInsPages)),
            (M.memoryPageOuts, Double(memory.pageOutsPages))
        )
        pass.recordSeries(M.memoryComposition, attribute: "state", [
            ("app", Double(memory.appBytes)), ("wired", Double(memory.wiredBytes)),
            ("compressed", Double(memory.compressedBytes)), ("free", Double(memory.freeBytes)),
        ])
        if memory.swapTotalBytes > 0 {
            pass.record((M.memorySwapUsed, Double(memory.swapUsedBytes)), (M.memorySwapLimit, Double(memory.swapTotalBytes)))
        } else {
            pass.markUnavailable(M.memorySwapUsed, M.memorySwapLimit)
        }
        pass.recordOptional((M.memoryPressure, memory.pressure))
    }

    private func collectLoad(into pass: inout SamplePass) {
        guard let loads = Self.loadAverages() else { return pass.markUnavailable(M.load1, M.load5, M.load15) }
        pass.record((M.load1, loads.0), (M.load5, loads.1), (M.load15, loads.2))
    }

    private func collectDiskActivity(into pass: inout SamplePass) {
        let activity = diskSampler.ratesAndTotals()
        diskByteTotals = activity.totals
        if let rates = activity.rates {
            pass.recordSeries(M.diskIO, attribute: "direction", [("read", rates.read), ("write", rates.write)])
        } else {
            pass.markUnavailable(M.diskIO)
        }
        volumeActivity = diskSampler.volumeActivities()
    }

    private func collectNetwork(into pass: inout SamplePass) {
        guard let network = networkSampler.sample() else { return pass.markUnavailable(M.networkIO) }
        pass.recordSeries(M.networkIO, attribute: "direction", [
            ("receive", network.receivedBytesPerSecond), ("transmit", network.sentBytesPerSecond),
        ])
        for (name, rate) in network.interfaceRates {
            pass.record(M.networkInterfaceIO, rate.receivedBytesPerSecond, ("interface", name), ("direction", "receive"))
            pass.record(M.networkInterfaceIO, rate.sentBytesPerSecond, ("interface", name), ("direction", "transmit"))
        }
        // Evict disappeared interfaces so hot-plugged adapters cannot grow the cache unbounded.
        pass.pruneCache(metric: M.networkInterfaceIO.name) { network.interfaceRates[$0] != nil }
    }

    private func collectDiskCapacity(into pass: inout SamplePass) {
        let capacity = diskSampler.capacity()
        volumeClasses = Dictionary(capacity.volumes.map { ($0.mountPoint, $0.kind) }, uniquingKeysWith: { _, latest in latest })
        pass.recordOptional((M.diskUtilization, capacity.utilization))
        for volume in capacity.volumes {
            let attributes: MetricAttributes = ["volume": volume.name, "mount": volume.mountPoint]
            pass.record(M.diskVolumeUtilization, volume.usedFraction, attributes: attributes)
            pass.record(M.diskVolumeAvailable, Double(volume.availableBytes), attributes: attributes)
            pass.record(M.diskVolumeUsed, Double(volume.usedBytes), attributes: attributes)
            if let purgeable = volume.purgeableBytes { pass.record(M.diskVolumePurgeable, Double(purgeable), attributes: attributes) }
        }
    }

    private func collectGPU(into pass: inout SamplePass) {
        guard let gpu = gpuSampler.sample() else { return pass.markUnavailable(M.gpuUtilization, M.gpuMemoryUsed, M.gpuMemoryUtilization) }
        pass.recordOptional((M.gpuUtilization, gpu.utilization), (M.gpuMemoryUsed, gpu.usedBytes.map(Double.init)), (M.gpuMemoryUtilization, gpu.memoryFraction))
    }

    private func collectThermal(into pass: inout SamplePass) {
        guard let thermal = thermalSampler.sample() else {
            return pass.markUnavailable(M.cpuTemperature, M.gpuTemperature, M.fanSpeed, M.fanUtilization, M.temperature)
        }
        pass.recordOptional((M.cpuTemperature, thermal.cpuCelsius), (M.gpuTemperature, thermal.gpuCelsius))
        if thermal.fans.isEmpty {
            pass.markUnavailable(M.fanSpeed, M.fanUtilization, reason: thermal.fanCount == 0 ? .unsupported : .noData)
        } else {
            var recordedAnyUtilization = false
            for fan in thermal.fans {
                let utilization = fan.maxRPM.flatMap { $0 > 0 ? min(1, max(0, fan.rpm / $0)) : nil }
                if utilization != nil { recordedAnyUtilization = true }
                let (fan0, attr) = (fan.index == 0, ("fan", "\(fan.index)"))
                pass.record(M.fanSpeed, fan.rpm, attr)
                if let utilization { pass.record(M.fanUtilization, utilization, attr) }
                if fan0 {
                    pass.record(M.fanSpeed, fan.rpm)
                    if let utilization { pass.record(M.fanUtilization, utilization) }
                }
            }
            if !recordedAnyUtilization { pass.markUnavailable(M.fanUtilization) }
        }
        pass.recordSeries(M.temperature, attribute: "sensor", thermal.sensors.map { ($0.key, $0.celsius) })
    }

    private func collectFrequency(into pass: inout SamplePass, monitorsFrequency: Bool) {
        guard monitorsFrequency else {
            frequencySampler?.resetBaselines()
            return pass.markUnavailable(M.cpuFrequency, M.gpuFrequency, reason: .notMonitored)
        }
        guard let frequency = frequencySampler?.sample() else { return pass.markUnavailable(M.cpuFrequency, M.gpuFrequency) }
        let hertzPerMHz = 1_000_000.0
        pass.recordOptional((M.cpuFrequency, frequency.cpuMHz.map { $0 * hertzPerMHz }), (M.gpuFrequency, frequency.gpuMHz.map { $0 * hertzPerMHz }))
        for (cluster, mhz) in [("E", frequency.eCoreMHz), ("P", frequency.pCoreMHz)] {
            if let mhz, mhz > 0 { pass.record(M.cpuFrequency, mhz * hertzPerMHz, ("cluster", cluster)) }
        }
    }

    private func collectPower(into pass: inout SamplePass) {
        guard let power = powerSampler?.sample() else { return pass.markUnavailable(M.powerTotal, M.powerComponents) }
        pass.recordOptional((M.powerTotal, power.totalWatts))
        pass.recordSeries(M.powerComponents, attribute: "component", [
            ("cpu", power.cpuWatts), ("gpu", power.gpuWatts), ("ane", power.aneWatts), ("memory", power.ramWatts),
        ])
    }

    private func collectBattery(into pass: inout SamplePass, now: Date) {
        batteryStatus = batteryCollector.read(now: now)
        guard let battery = batteryStatus else { return pass.markUnavailable(M.batteryLevel, M.batteryPower, reason: .unsupported) }
        pass.recordOptional((M.batteryLevel, battery.percent.map { Double($0) / 100 }), (M.batteryPower, battery.watts))
    }

    /// Each series declares the cadence it was sampled at: slow metrics age at the slow interval,
    /// so skipping a tick does not make them look stale.
    private func expectedIntervals(for samples: [Sample], slowInterval: TimeInterval?) -> [SeriesKey: TimeInterval] {
        let slowExpected = slowInterval ?? interval
        var result: [SeriesKey: TimeInterval] = [:]
        result.reserveCapacity(samples.count)
        for sample in samples {
            result[sample.series] = SlowMetrics.contains(sample.series.metric.name) ? slowExpected : interval
        }
        return result
    }

    /// The machine's boot instant from `kern.boottime`, unprivileged and without a subprocess.
    /// Read live so NTP or wall-clock steps never drift; `nil` only when the kernel refuses the sysctl.
    public static func bootTime() -> Date? {
        Sysctl.value("kern.boottime").flatMap { (tv: timeval) in tv.tv_sec > 0 ? Date(timeIntervalSince1970: TimeInterval(tv.tv_sec)) : nil }
    }

    private static func loadAverages() -> (Double, Double, Double)? {
        var loads: (Double, Double, Double) = (0, 0, 0)
        let count = withUnsafeMutablePointer(to: &loads) { $0.withMemoryRebound(to: Double.self, capacity: 3) { getloadavg($0, 3) } }
        return count == 3 ? loads : nil
    }
}

/// Accumulates one pass's samples and unavailable identities, sharing descriptor lookups,
/// attributed series key caching, and the recorded timestamp across every subsystem collector.
private struct SamplePass {
    struct CacheID: Hashable {
        let metric: MetricName, firstKey: String, firstValue: String, secondKey: String?, secondValue: String?
    }

    let scalarSeriesKeys: [MetricName: SeriesKey]
    var attributedKeys: [CacheID: SeriesKey]
    let now: Date
    var samples: [Sample] = []
    var unavailable: [MetricIdentity: UnavailableReason] = [:]

    init(scalarSeriesKeys: [MetricName: SeriesKey], attributedKeys: [CacheID: SeriesKey], now: Date, expectedSampleCount: Int) {
        (self.scalarSeriesKeys, self.attributedKeys, self.now) = (scalarSeriesKeys, attributedKeys, now)
        self.samples.reserveCapacity(expectedSampleCount)
    }

    mutating func record(_ metric: BuiltinMetric, _ value: Double) { if let key = scalarSeriesKeys[metric.name] { record(series: key, value) } }
    mutating func record(_ pairs: (BuiltinMetric, Double)...) { for (metric, value) in pairs { record(metric, value) } }
    mutating func recordOptional(_ pairs: (BuiltinMetric, Double?)..., unavailable reason: UnavailableReason = .noData) {
        for (metric, value) in pairs { if let value { record(metric, value) } else { markUnavailable(metric, reason: reason) } }
    }
    mutating func recordSeries(_ metric: BuiltinMetric, attribute: String, _ entries: [(String, Double?)], unavailable reason: UnavailableReason = .noData) {
        var recorded = false
        for (label, value) in entries {
            guard let value else { continue }
            record(metric, value, (attribute, label))
            recorded = true
        }
        if !recorded { markUnavailable(metric, reason: reason) }
    }
    mutating func record(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes) {
        if let identity = scalarSeriesKeys[metric.name]?.metric { record(series: SeriesKey(metric: identity, attributes: attributes), value) }
    }

    mutating func record(_ metric: BuiltinMetric, _ value: Double, _ first: (String, String), _ second: (String, String)? = nil) {
        let id = CacheID(metric: metric.name, firstKey: first.0, firstValue: first.1, secondKey: second?.0, secondValue: second?.1)
        let key: SeriesKey
        if let cached = attributedKeys[id] {
            key = cached
        } else {
            guard let identity = scalarSeriesKeys[metric.name]?.metric else { return }
            var attrs = [first.0: first.1]
            if let second { attrs[second.0] = second.1 }
            key = SeriesKey(metric: identity, attributes: MetricAttributes(attrs))
            attributedKeys[id] = key
        }
        record(series: key, value)
    }

    mutating func pruneCache(metric: MetricName, keeping keep: (String) -> Bool) {
        if attributedKeys.keys.contains(where: { $0.metric == metric && !keep($0.firstValue) }) {
            attributedKeys = attributedKeys.filter { $0.key.metric != metric || keep($0.key.firstValue) }
        }
    }

    private mutating func record(series key: SeriesKey, _ value: Double) {
        if let sample = try? Sample(series: key, timestamp: now, value: .scalar(value)) { samples.append(sample) }
    }

    mutating func markUnavailable(_ metrics: BuiltinMetric..., reason: UnavailableReason = .noData) {
        for metric in metrics {
            if let identity = scalarSeriesKeys[metric.name]?.metric { unavailable[identity] = reason }
        }
    }
}

/// Metrics whose collectors are expensive (SMC, IOReport, GPU, per-volume capacity) and share the slow lane.
public enum SlowMetrics {
    public static let names: Set<MetricName> = Set(BuiltinMetrics.all.filter(\.isSlow).map(\.name))
    public static func contains(_ name: MetricName) -> Bool { names.contains(name) }
    /// True when any reference reads a slow metric.
    public static func needed(by refs: some Sequence<MetricRef>) -> Bool { refs.contains { names.contains($0.name) } }
}
