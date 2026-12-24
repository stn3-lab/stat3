import Foundation

public struct BuiltinMetric: Hashable, Sendable {
    public let template: MetricTemplate
    public let display: MetricDisplay
    public let module: PopupModule
    public let isSlow: Bool
    public let capabilities: MenuBarCapabilities
    public let menuBarSource: MenuBarSource?
    public let dimensions: [LocalizationKey]
    public let provenanceSource: LocalizationKey?

    public var name: MetricName { template.name }

    public func descriptor(source: SourceID, resource: ResourceID) throws -> MetricDescriptor {
        try template.descriptor(source: source, resource: resource)
    }

    func ref(attributes: MetricAttributes? = nil, aggregation: Aggregation = .single) -> MetricRef {
        .local(name, attributes: attributes, aggregation: aggregation)
    }
}

/// The metrics the local source knows how to collect. Names follow OpenTelemetry conventions where
/// one exists; derived rates use an explicit `.rate` suffix rather than pretending to be cumulative
/// counters.
public enum BuiltinMetrics {
    // MARK: - CPU

    public static let cpuUtilization = cpu("system.cpu.utilization", role: .primary, title: "metric.cpu.utilization.title", short: "metric.cpu.title")
    public static let cpuUser = cpu("system.cpu.user.utilization", role: .primary, title: "metric.cpu.user.title", short: "metric.cpu.user.short")
    public static let cpuSystem = cpu("system.cpu.system.utilization", role: .secondary, title: "metric.cpu.system.title", short: "metric.cpu.system.short")
    /// Mean utilization of performance/efficiency clusters; omitted when the device tree does not name them.
    public static let cpuPerformanceUtilization = cpu("system.cpu.performance.utilization", role: .primary, title: "metric.cpu.performance.title", short: "metric.cpu.performance.short")
    public static let cpuEfficiencyUtilization = cpu("system.cpu.efficiency.utilization", role: .secondary, title: "metric.cpu.efficiency.title", short: "metric.cpu.efficiency.short")
    /// Per-core utilization (`cpu` index in `host_processor_info` order; `cluster` is `E` or `P`).
    public static let cpuCoreUtilization = cpu("system.cpu.core.utilization", role: .primary, title: "metric.cpu.core.title", short: "metric.cpu.core.short", dimensions: ["settings.diagnostics.dimension.core"])
    public static let cpuFrequency = make("system.cpu.frequency", module: .cpu, unit: .hertz, semantics: .frequency, format: .frequency, role: .secondary, title: "metric.cpu.frequency.title", shortTitle: "metric.cpu.frequency.short", slow: true, source: "settings.diagnostics.source.ioReportCPU")
    public static let load1 = make("system.cpu.load_average.1m", module: .cpu, unit: .one, semantics: .load, role: .accent, title: "metric.load1.title", shortTitle: "metric.load.title", source: "settings.diagnostics.source.getloadavg")
    public static let load5 = make("system.cpu.load_average.5m", module: .cpu, unit: .one, semantics: .load, role: .accent, title: "metric.load5.title", shortTitle: "metric.load.title", source: "settings.diagnostics.source.getloadavg")
    public static let load15 = make("system.cpu.load_average.15m", module: .cpu, unit: .one, semantics: .load, role: .accent, title: "metric.load15.title", shortTitle: "metric.load.title", source: "settings.diagnostics.source.getloadavg")
    public static let uptime = make("system.uptime", module: .cpu, unit: .second, semantics: .duration, role: .secondary, title: "metric.uptime.title", group: "metric.group.system", source: "settings.diagnostics.source.bootTime")

    // MARK: - Memory

    public static let memoryUtilization = ratio("system.memory.utilization", module: .memory, semantics: .memory, role: .primary, title: "metric.memory.utilization.title", short: "metric.memory.title", capabilities: [.fraction, .usedFree])
    public static let memoryUsed = make("system.memory.usage", module: .memory, unit: .bytes, semantics: .memory, role: .secondary, title: "metric.memory.used.title", capabilities: .usedFree)
    public static let memoryLimit = make("system.memory.limit", module: .memory, unit: .bytes, semantics: .memory, role: .tertiary, title: "metric.memory.limit.title", capabilities: .usedFree)
    public static let memoryPressure = ratio("system.memory.pressure", module: .memory, role: .primary, title: "metric.memory.pressure.title", short: "metric.memory.pressure.short", capabilities: .fraction, source: "settings.diagnostics.source.memoryPressure")
    /// App / wired / compressed in bytes so the ring divides by total capacity without a second scale.
    public static let memoryComposition = make("system.memory.composition", module: .memory, unit: .bytes, semantics: .memory, shape: .multiSeries, role: .primary, title: "metric.memory.composition.title", components: [
        component("app", "metric.memory.composition.app", .primary),
        component("wired", "metric.memory.composition.wired", .secondary),
        component("compressed", "metric.memory.composition.compressed", .tertiary),
    ], dimensions: ["settings.diagnostics.dimension.state"])
    /// Kernel page deltas printed through the byte formatter, while the unit stays `{page}`.
    public static let memoryPageIns = make("system.memory.page.ins", module: .memory, unit: .page, semantics: .count, format: .bytes, role: .secondary, title: "metric.memory.page.ins.title")
    public static let memoryPageOuts = make("system.memory.page.outs", module: .memory, unit: .page, semantics: .count, format: .bytes, role: .secondary, title: "metric.memory.page.outs.title")
    /// Swap used and total bytes (0 / 0 prints "—" when no swap file exists).
    public static let memorySwapUsed = make("system.memory.swap.usage", module: .memory, unit: .bytes, semantics: .memory, role: .accent, title: "metric.memory.swap.used.title", source: "settings.diagnostics.source.swap")
    public static let memorySwapLimit = make("system.memory.swap.limit", module: .memory, unit: .bytes, semantics: .memory, role: .accent, title: "metric.memory.swap.limit.title", source: "settings.diagnostics.source.swap")

    // MARK: - Disk & Network

    public static let diskIO = make("system.disk.io.rate", module: .disk, unit: .bytesPerSecond, semantics: .rate, shape: .multiSeries, role: .tertiary, title: "metric.disk.io.title", components: [
        component("read", "metric.disk.read", .tertiary),
        component("write", "metric.disk.write", .accent),
    ], capabilities: [.diskActivity, .history], dimensions: ["settings.diagnostics.dimension.direction"])
    public static let diskVolumeUtilization = diskVolume("system.disk.volume.utilization", unit: .one, semantics: .utilization, role: .primary, title: "metric.disk.volume.utilization.title")
    public static let diskVolumeAvailable = diskVolume("system.disk.volume.available", role: .secondary, title: "metric.disk.volume.available.title")
    /// Bytes in use per volume (`available + used == total`).
    public static let diskVolumeUsed = diskVolume("system.disk.volume.used", role: .primary, title: "metric.disk.volume.used.title")
    /// Reclaimable part of a volume's available space; missing when the volume does not report it.
    public static let diskVolumePurgeable = diskVolume("system.disk.volume.purgeable", role: .accent, title: "metric.disk.volume.purgeable.title", capabilities: [])
    public static let diskUtilization = ratio("system.disk.utilization", module: .disk, role: .tertiary, title: "metric.disk.utilization.title", short: "metric.disk.title", slow: true, capabilities: .fraction)

    private static let networkComponents: [MetricComponent] = [
        component("receive", "metric.network.receive", .primary),
        component("transmit", "metric.network.transmit", .secondary),
    ]
    public static let networkIO = make("system.network.io.rate", module: .network, unit: .bytesPerSecond, semantics: .rate, shape: .multiSeries, role: .primary, title: "metric.network.io.title", components: networkComponents, capabilities: [.rates, .networkStatus, .history], dimensions: ["settings.diagnostics.dimension.direction"])
    /// One interface's own throughput, distinct from whole-machine `networkIO`.
    public static let networkInterfaceIO = make("system.network.interface.io.rate", module: .network, unit: .bytesPerSecond, semantics: .rate, shape: .multiSeries, role: .primary, title: "metric.network.interface.title", components: networkComponents, capabilities: [.rates, .networkStatus, .history], dimensions: ["settings.diagnostics.dimension.interface", "settings.diagnostics.dimension.direction"])

    // MARK: - GPU, Sensors & Power

    public static let gpuUtilization = ratio("system.gpu.utilization", module: .gpu, role: .primary, title: "metric.gpu.utilization.title", short: "metric.gpu.title", capabilities: .fraction)
    public static let gpuFrequency = make("system.gpu.frequency", module: .gpu, unit: .hertz, semantics: .frequency, role: .tertiary, title: "metric.gpu.frequency.title", shortTitle: "metric.gpu.frequency.short", source: "settings.diagnostics.source.ioReportGPU")
    public static let gpuMemoryUtilization = ratio("system.gpu.memory.utilization", module: .gpu, semantics: .memory, role: .primary, title: "metric.gpu.memory.utilization.title", short: "metric.gpu.memory.short", capabilities: .fraction)
    public static let gpuMemoryUsed = make("system.gpu.memory.usage", module: .gpu, unit: .bytes, semantics: .memory, role: .secondary, title: "metric.gpu.memory.title")

    public static let cpuTemperature = make("system.temperature.cpu", module: .sensors, unit: .celsius, semantics: .temperature, role: .secondary, title: "metric.temperature.cpu.title", shortTitle: "metric.temperature.cpu.short")
    public static let gpuTemperature = make("system.temperature.gpu", module: .sensors, unit: .celsius, semantics: .temperature, role: .primary, title: "metric.temperature.gpu.title", shortTitle: "metric.temperature.gpu.short")
    public static let temperature = make("system.temperature", module: .sensors, unit: .celsius, semantics: .temperature, shape: .multiSeries, role: .primary, title: "metric.temperature.title", menuBarSource: .temperature, dimensions: ["settings.diagnostics.dimension.sensor"])
    public static let fanSpeed = make("system.fan.speed", module: .sensors, unit: .rpm, semantics: .frequency, shape: .multiSeries, format: .number(fractionDigits: 0), role: .secondary, title: "metric.fan.speed.title", dimensions: ["settings.diagnostics.dimension.fan"])
    public static let fanUtilization = ratio("system.fan.utilization", module: .sensors, role: .tertiary, title: "metric.fan.utilization.title", short: "metric.fan.utilization.short", dimensions: ["settings.diagnostics.dimension.fan"])

    public static let powerTotal = make("system.power.usage", module: .power, unit: .watt, semantics: .power, role: .primary, title: "metric.power.total.title", shortTitle: "metric.power.title")
    public static let powerComponents = make("system.power.component", module: .power, unit: .watt, semantics: .power, shape: .multiSeries, role: .accent, title: "metric.power.components.title", components: [
        component("cpu", "metric.power.cpu", .primary),
        component("gpu", "metric.power.gpu", .secondary),
        component("ane", "panel.ane.short", .accent),
        component("memory", "metric.power.memory", .tertiary),
    ], dimensions: ["settings.diagnostics.dimension.component"])
    public static let batteryPower = make("system.battery.power", module: .power, unit: .watt, semantics: .power, role: .secondary, title: "metric.battery.power.title", source: "settings.diagnostics.source.battery")
    public static let batteryLevel = ratio("system.battery.level", module: .power, semantics: .ratio, role: .primary, title: "metric.battery.level.title", source: "settings.diagnostics.source.battery")

    // MARK: - Catalog & Lookup

    public static let all: [BuiltinMetric] = [
        cpuUtilization, cpuUser, cpuSystem, cpuPerformanceUtilization, cpuEfficiencyUtilization,
        cpuCoreUtilization, cpuFrequency,
        memoryUtilization, memoryPressure, memoryComposition, memoryUsed, memoryLimit,
        memoryPageIns, memoryPageOuts, memorySwapUsed, memorySwapLimit,
        diskIO, diskUtilization, diskVolumeUtilization, diskVolumeAvailable, diskVolumeUsed, diskVolumePurgeable,
        networkIO, networkInterfaceIO,
        load1, load5, load15, uptime,
        gpuUtilization, gpuFrequency, gpuMemoryUtilization, gpuMemoryUsed,
        cpuTemperature, gpuTemperature, temperature, fanSpeed, fanUtilization,
        powerTotal, powerComponents, batteryPower, batteryLevel,
    ]

    private static let byName: [MetricName: BuiltinMetric] = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })

    public static func metric(for name: MetricName) -> BuiltinMetric? { byName[name] }
    public static func template(for name: MetricName) -> MetricTemplate? { byName[name]?.template }
    public static func display(for name: MetricName) -> MetricDisplay? { byName[name]?.display }

    public static func descriptor(for name: MetricName, source: SourceID, resource: ResourceID) throws -> MetricDescriptor? {
        try template(for: name)?.descriptor(source: source, resource: resource)
    }

    // MARK: - Builders

    private static func component(_ key: String, _ title: LocalizationKey, _ role: ColorRole) -> MetricComponent { MetricComponent(key: key, title: .localized(title), role: role) }

    private static func cpu(_ name: MetricName, role: ColorRole, title: LocalizationKey, short: LocalizationKey, dimensions: [LocalizationKey] = []) -> BuiltinMetric {
        ratio(name, module: .cpu, role: role, title: title, short: short, capabilities: [.cores, .fraction, .history], dimensions: dimensions)
    }

    private static func ratio(
        _ name: MetricName, module: PopupModule, semantics: MetricSemantics = .utilization, shape: MetricShape = .scalar,
        role: ColorRole, title: LocalizationKey, short: LocalizationKey? = nil, slow: Bool? = nil,
        capabilities: MenuBarCapabilities = [], dimensions: [LocalizationKey] = [], source: LocalizationKey? = nil
    ) -> BuiltinMetric {
        make(name, module: module, unit: .one, semantics: semantics, shape: shape, format: .ratio(fractionDigits: 0),
             role: role, title: title, shortTitle: short, slow: slow, capabilities: capabilities, dimensions: dimensions, source: source)
    }

    private static func diskVolume(
        _ name: MetricName, unit: MetricUnit = .bytes, semantics: MetricSemantics = .memory,
        role: ColorRole, title: LocalizationKey, capabilities: MenuBarCapabilities = .usedFree
    ) -> BuiltinMetric {
        make(name, module: .disk, unit: unit, semantics: semantics, shape: .multiSeries,
             role: role, title: title, slow: true, capabilities: capabilities, menuBarSource: .diskVolume,
             dimensions: ["settings.diagnostics.dimension.volume"], source: "settings.diagnostics.source.volume")
    }

    private static let defaultSources: [PopupModule: LocalizationKey] = [
        .cpu: "settings.diagnostics.source.hostProcessorInfo", .gpu: "settings.diagnostics.source.gpu",
        .memory: "settings.diagnostics.source.hostStatistics", .disk: "settings.diagnostics.source.diskStatistics",
        .network: "settings.diagnostics.source.networkTable", .sensors: "settings.diagnostics.source.smc",
        .power: "settings.diagnostics.source.energy",
    ]

    private static func make(
        _ name: MetricName, module: PopupModule, unit: MetricUnit, semantics: MetricSemantics, shape: MetricShape = .scalar,
        format: MetricFormat? = nil, role: ColorRole, title: LocalizationKey, shortTitle: LocalizationKey? = nil,
        group: LocalizationKey? = nil, components: [MetricComponent] = [], slow: Bool? = nil,
        capabilities: MenuBarCapabilities = [], menuBarSource: MenuBarSource? = nil,
        dimensions: [LocalizationKey] = [], source: LocalizationKey? = nil
    ) -> BuiltinMetric {
        let template = MetricTemplate(uncheckedGauge: name, unit: unit, shape: shape, semantics: semantics)
        let display = MetricDisplay(
            title: .localized(title), shortTitle: shortTitle.map { .localized($0) },
            groupTitle: .localized(group ?? module.groupKey),
            format: format ?? MetricFormat.defaultFor(unit: unit, semantics: semantics), role: role, components: components)
        precondition(display.isValid, "invalid display for \(name.rawValue)")
        return BuiltinMetric(
            template: template, display: display, module: module,
            isSlow: slow ?? (module == .gpu || module == .sensors || module == .power),
            capabilities: capabilities, menuBarSource: menuBarSource,
            dimensions: dimensions, provenanceSource: source ?? defaultSources[module])
    }
}
