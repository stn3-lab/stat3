import Foundation

/// How one menu bar element draws its reading. Every mode here has a renderer, and a mode the
/// bound metric cannot feed is not offered.
public enum MenuBarMode: String, CaseIterable, Codable, Sendable {
    case graph, history, cores, bar, labeledBar, pie, circular
    case label, labeledValue, value, icon
    case bandwidth, networkStatus, wifiStatus, vpnStatus
    case usedFree, activity

    /// Default Edit Menu display-mode order.
    public static let referenceOrder: [MenuBarMode] = [
        .label, .icon, .history, .cores, .bar, .pie, .circular, .labeledBar,
        .labeledValue, .value, .bandwidth, .networkStatus, .wifiStatus, .vpnStatus,
        .usedFree, .activity, .graph,
    ]

    /// The network element's own menu order: Bandwidth ahead of History.
    public static let networkOrder: [MenuBarMode] = [
        .label, .icon, .bandwidth, .history, .labeledValue, .value,
        .networkStatus, .wifiStatus, .vpnStatus, .activity, .graph,
    ]

    public var titleKey: LocalizationKey? {
        self == .graph ? "settings.mode.waveform" : LocalizationKey(rawValue: "settings.mode.\(rawValue)")
    }

    /// Default display mode for a chart kind when the user has not chosen one.
    public static func defaultMode(for chart: ChartKind) -> MenuBarMode {
        switch chart {
        case .mirroredBars: .bandwidth
        case .sparkline, .line: .history
        case .bars, .stackedBars: .graph
        case .value, .ring, .ringGroup, .detailCard: .value
        }
    }
}

/// What the data behind a slot can feed. A mode with nothing to draw is not offered, and a stored
/// mode outside the list falls back to the slot's default instead of drawing an empty shape.
public struct MenuBarCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let history = MenuBarCapabilities(rawValue: 1 << 0)
    public static let fraction = MenuBarCapabilities(rawValue: 1 << 1)
    public static let cores = MenuBarCapabilities(rawValue: 1 << 2)
    public static let rates = MenuBarCapabilities(rawValue: 1 << 3)
    public static let networkStatus = MenuBarCapabilities(rawValue: 1 << 4)
    public static let diskActivity = MenuBarCapabilities(rawValue: 1 << 5)
    public static let usedFree = MenuBarCapabilities(rawValue: 1 << 6)
}

public enum MenuBarModeCatalog {
    /// The modes a binding offers, in canonical menu order.
    public static func choices(
        for refs: [MetricRef], descriptors: [MetricIdentity: MetricDescriptor], hasHistory: Bool
    ) -> [MenuBarMode] {
        let caps = capabilities(for: refs, descriptors: descriptors, hasHistory: hasHistory)
        let order = caps.contains(.networkStatus) ? MenuBarMode.networkOrder : MenuBarMode.referenceOrder
        return order.filter { mode in
            switch mode {
            case .label, .icon, .labeledValue, .value: true
            case .graph, .history: caps.contains(.history)
            case .cores: caps.contains(.cores)
            case .bar, .labeledBar, .pie, .circular: caps.contains(.fraction)
            case .bandwidth: caps.contains(.rates)
            case .networkStatus, .wifiStatus, .vpnStatus: caps.contains(.networkStatus)
            case .usedFree: caps.contains(.usedFree)
            case .activity: !caps.isDisjoint(with: [.rates, .diskActivity])
            }
        }
    }

    /// The mode a slot actually draws: the stored choice when the metric can feed it, else the
    /// chart's own default when that is offered, else `value`.
    public static func resolved(stored: MenuBarMode?, chart: ChartKind, choices: [MenuBarMode]) -> MenuBarMode {
        [stored, MenuBarMode.defaultMode(for: chart), .value]
            .compactMap { $0 }.first(where: choices.contains) ?? choices.first ?? .value
    }

    public static let cpuMetricNames: Set<MetricName> = Set(
        BuiltinMetrics.all.filter { $0.capabilities.contains(.cores) }.map(\.name)
    )

    public static func capabilities(
        for refs: [MetricRef], descriptors: [MetricIdentity: MetricDescriptor], hasHistory: Bool
    ) -> MenuBarCapabilities {
        refs.reduce(into: []) { result, ref in
            let descriptor = descriptor(for: ref, in: descriptors)
            if let builtin = BuiltinMetrics.metric(for: ref.name) { result.formUnion(builtin.capabilities) }
            if hasHistory || (descriptor.map { $0.semantics != .state && $0.semantics != .other } ?? false) { result.insert(.history) }
            if let descriptor, [.utilization, .pressure, .ratio].contains(descriptor.semantics) || descriptor.unit == .percent {
                result.insert(.fraction)
            }
        }
    }

    private static func descriptor(for ref: MetricRef, in descriptors: [MetricIdentity: MetricDescriptor]) -> MetricDescriptor? {
        if case .id(let resource) = ref.resource {
            return descriptors[MetricIdentity(source: ref.source, resource: resource, name: ref.name)]
        }
        return descriptors.first { $0.key.source == ref.source && $0.key.name == ref.name }?.value
    }
}

/// How many decimals a menu-bar rate prints; `automatic` keeps the formatter's own precision.
public enum NetworkRateDecimals: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, zero, one, two
    public var digits: Int? { [.zero: 0, .one: 1, .two: 2][self] }
}

/// How much of the unit a menu-bar rate writes (`22 KB/s` → `22 K` / `22 KB`).
public enum NetworkUnitSize: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, magnitude, magnitudeAndUnit, fullRate
}

/// When a menu-bar activity dot becomes solid. Missing readings never draw a dot.
public enum ActivityThreshold: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, oneKB, tenKB, hundredKB, oneMB

    /// `automatic` behaves as 1 KB/s.
    public var bytesPerSecond: Double {
        switch self {
        case .automatic, .oneKB: 1_024
        case .tenKB: 10 * 1_024
        case .hundredKB: 100 * 1_024
        case .oneMB: 1_024 * 1_024
        }
    }
}

/// Which two series a CPU menu-bar graph stacks.
public enum CPUGraphBreakdown: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, performanceAndEfficiencyCores, performanceCores, efficiencyCores, userAndSystem
}

/// Which reading a memory menu-bar graph draws.
public enum MemoryGraphDisplay: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, pressure, memory, appWiredCompressed
}

/// Which GPU reading a menu-bar graph draws.
public enum GPUGraphDisplay: String, CaseIterable, Codable, Sendable, Hashable {
    case automatic, processor, memory
}

/// A metric family whose menu-bar slot can pick one series out of several.
public enum MenuBarSource: String, CaseIterable, Codable, Sendable, Hashable {
    case diskVolume, temperature
    public static func forMetric(_ name: MetricName) -> MenuBarSource? { BuiltinMetrics.metric(for: name)?.menuBarSource }
    /// The series attribute the choice filters on.
    public var attribute: String { self == .diskVolume ? "mount" : "sensor" }
}

/// The network element's own options. They belong to the slot, not to the metric.
public struct NetworkMenuBarOptions: Hashable, Sendable, Codable {
    @Defaulted public var decimals: NetworkRateDecimals
    @Defaulted public var units: NetworkUnitSize
    @DefaultTrue public var showArrows: Bool
    /// BSD interface name. `nil` keeps the bound reading, which usually means every interface.
    public var primaryInterface: String?
    @Defaulted public var activityThreshold: ActivityThreshold

    public static let `default` = NetworkMenuBarOptions()

    public init(
        decimals: NetworkRateDecimals = .automatic, units: NetworkUnitSize = .automatic,
        showArrows: Bool = true, primaryInterface: String? = nil, activityThreshold: ActivityThreshold = .automatic
    ) {
        (self.decimals, self.units, self.showArrows, self.primaryInterface, self.activityThreshold) =
            (decimals, units, showArrows, primaryInterface, activityThreshold)
    }
}

/// Every option a menu-bar slot carries beside its display mode. Defaults reproduce today's
/// drawing, so an untouched layout writes no option entries at all.
public struct MenuBarOptions: Hashable, Sendable, Codable {
    @Defaulted public var cpuBreakdown: CPUGraphBreakdown
    @Defaulted public var memoryDisplay: MemoryGraphDisplay
    @Defaulted public var gpuDisplay: GPUGraphDisplay
    @Defaulted public var network: NetworkMenuBarOptions
    @Defaulted public var diskActivityThreshold: ActivityThreshold
    /// The chosen disk mount (`system.disk.volume.*`) or SMC sensor (`system.temperature`); `nil` uses default.
    public var volume: String?, sensor: String?

    public static let `default` = MenuBarOptions()

    public init(
        cpuBreakdown: CPUGraphBreakdown = .automatic, memoryDisplay: MemoryGraphDisplay = .automatic,
        gpuDisplay: GPUGraphDisplay = .automatic, network: NetworkMenuBarOptions = .default,
        diskActivityThreshold: ActivityThreshold = .automatic, volume: String? = nil, sensor: String? = nil
    ) {
        (self.cpuBreakdown, self.memoryDisplay, self.gpuDisplay, self.network, self.diskActivityThreshold, self.volume, self.sensor) =
            (cpuBreakdown, memoryDisplay, gpuDisplay, network, diskActivityThreshold, volume, sensor)
    }

    public var isDefault: Bool { self == .default }
}
