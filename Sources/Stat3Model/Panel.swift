import Foundation

/// The popup organizes its cards into built-in modules. Hovering a card opens that module's
/// second-level list; each row there can open a third-level history card.
public enum PopupModule: String, CaseIterable, Codable, Sendable {
    case cpu, gpu, memory, disk, network, sensors, power

    /// The module a metric belongs to. Uptime and load live in the CPU panel.
    public static func of(_ name: MetricName) -> PopupModule? { BuiltinMetrics.metric(for: name)?.module }
    var groupKey: LocalizationKey { self == .disk ? "metric.group.disks" : LocalizationKey(rawValue: "metric.group.\(rawValue)") }
    /// The module a card opens: the first metric that names one.
    public static func of(_ binding: ChartBinding) -> PopupModule? { binding.metrics.lazy.compactMap { of($0.name) }.first }
    /// The title the second-level panel carries, matching the card title.
    public var titleKey: LocalizationKey { self == .sensors ? "popup.temperature" : LocalizationKey(rawValue: "popup.\(rawValue)") }
    /// The metric the embedded trend viewport plots until the user picks a row.
    public var primaryMetricName: MetricName {
        switch self {
        case .cpu: BuiltinMetrics.cpuUtilization.name
        case .gpu: BuiltinMetrics.gpuUtilization.name
        case .memory: BuiltinMetrics.memoryUtilization.name
        case .disk: BuiltinMetrics.diskIO.name
        case .network: BuiltinMetrics.networkIO.name
        case .sensors: BuiltinMetrics.cpuTemperature.name
        case .power: BuiltinMetrics.powerTotal.name
        }
    }
}

/// One entry in a section legend: a label, reading, and semantic colour role.
public struct PanelLegendItem: Hashable, Sendable {
    public let title: DisplayText, value: MetricRef, role: ColorRole

    public init(title: DisplayText, value: MetricRef, role: ColorRole) {
        (self.title, self.value, self.role) = (title, value, role)
    }
}

/// One line in a readouts section: a name, reading, optional ring fraction, and its own detail refs.
public struct PanelReadout: Hashable, Sendable {
    public let title: DisplayText, value: MetricRef, fraction: MetricRef?, detail: [MetricRef], scaleMaximum: Double?

    public init(
        title: DisplayText, value: MetricRef, fraction: MetricRef? = nil,
        detail: [MetricRef] = [], scaleMaximum: Double? = nil
    ) {
        (self.title, self.value, self.fraction, self.detail, self.scaleMaximum) =
            (title, value, fraction, detail.isEmpty ? [value] : detail, scaleMaximum)
    }
}

/// One line of a composition card (memory). A `nil` role draws a neutral dot for free space.
public struct PanelCompositionItem: Hashable, Sendable {
    public let title: DisplayText, value: MetricRef, role: ColorRole?

    public init(title: DisplayText, value: MetricRef, role: ColorRole?) {
        (self.title, self.value, self.role) = (title, value, role)
    }
}

/// Which of the network panel's text cards a row draws.
public enum NetworkCardKind: String, Hashable, Sendable { case location, addresses, inactive, publicIP }

/// The symbol family a network row shows (mapped to SF Symbols in the view layer).
public enum NetworkInterfaceSymbol: String, Hashable, Sendable { case wifi, ethernet, other }

/// What a second-level row draws below its label.
public enum PanelRowContent: Hashable, Sendable {
    case value
    case coreRings(legend: [PanelLegendItem])
    case powerFlow(total: MetricRef, components: [PanelLegendItem])
    case composition([PanelCompositionItem])
    case lines([PanelReadout])
    case swap(used: MetricRef, total: MetricRef)
    case diskActivity(read: MetricRef, write: MetricRef, graph: MirroredGraphStyle)
    case volume(utilization: MetricRef, available: MetricRef, usage: VolumeUsage?, mountPoint: String)
    case volumeList(VolumeClass)
    case interfaceListWithBandwidth(graph: MirroredGraphStyle)
    case interfaceBandwidth(interface: String, graph: MirroredGraphStyle)
    case interfaceList
    case interfaceRow(name: String, symbol: NetworkInterfaceSymbol, bsdName: String)
    case networkCard(NetworkCardKind)
    case metrics([MetricRef])
    case readouts([PanelReadout])
    case sensorReadings(scaleMaximum: Double)
    case sensorGroups([PanelSensorGroup])
    case processes(sort: ProcessSample.Sort, limit: Int)
    case readWriteProcesses(limit: Int, order: ProcessSample.DiskProcessSort)
}

/// One chip zone of the grouped temperature summary and the individual readings it collapses.
public struct PanelSensorGroup: Hashable, Sendable, Identifiable {
    public let id: String, title: DisplayText, members: [PanelReadout], scaleMaximum: Double?

    public init(id: String, title: DisplayText, members: [PanelReadout], scaleMaximum: Double? = nil) {
        (self.id, self.title, self.members, self.scaleMaximum) = (id, title, members, scaleMaximum)
    }
}

/// One row in a second-level panel: a label, optional live value, and optional third-level detail.
public struct PanelRow: Hashable, Sendable, Identifiable {
    public let id: String, title: DisplayText, value: MetricRef?, detail: [MetricRef]
    public let scaleMaximum: Double?, content: PanelRowContent

    public init(
        id: String, title: DisplayText, value: MetricRef?, detail: [MetricRef] = [],
        scaleMaximum: Double? = nil, content: PanelRowContent = .value
    ) {
        (self.id, self.title, self.value, self.detail, self.scaleMaximum, self.content) =
            (id, title, value, detail, scaleMaximum, content)
    }

    public var hasDetail: Bool { !detail.isEmpty }
    public var isInterfaceRow: Bool { if case .interfaceRow = content { true } else { false } }
    public var isUptimeRow: Bool { id == "cpu.uptime" }
    public var opensCard: Bool { hasDetail || isInterfaceRow || isUptimeRow }
    public var isProcessTable: Bool {
        if case .processes = content { true } else if case .readWriteProcesses = content { true } else { false }
    }

    func withContent(_ content: PanelRowContent) -> PanelRow {
        PanelRow(id: id, title: title, value: value, detail: detail, scaleMaximum: scaleMaximum, content: content)
    }
}

/// How a process row prints its reading, chosen per module.
public enum ProcessFormat: String, CaseIterable, Codable, Sendable {
    case percentOfMachine, percentPerCore, size, usePercent, sizeAndPercent

    public static func choices(for module: PopupModule) -> [ProcessFormat] { module == .memory ? [.size, .usePercent, .sizeAndPercent] : [.percentPerCore, .percentOfMachine] }
    public static func `default`(for module: PopupModule) -> ProcessFormat { module == .memory ? .size : .percentPerCore }
}

/// How a mirrored two-direction card (network bandwidth or disk activity) draws its bars (`centered` / `separate` / `stacked`).
public enum MirroredGraphStyle: String, Codable, Hashable, Sendable, CaseIterable, PrefixedTitleKey {
    case centered, separate, stacked
    public static let titleKeyPrefix = "panel.graph"
}

/// Where the disk activity group sits in the disk panel (`combined` or `separate`).
public enum DiskActivityPlacement: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case combined, separate
    public static let titleKeyPrefix = "settings.modules.activityPlacement"
}

/// Whether the network panel draws one combined bandwidth card or one per connected interface.
public enum NetworkBandwidthMode: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case combined, separate
    public static let titleKeyPrefix = "network.bandwidth"
}

/// How the Temperature detail opens: `grouped` by chip zone (default) or `all` individual sensors.
public enum SensorsDisplayMode: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case grouped, all
    public static let titleKeyPrefix = "settings.modules.sensorDisplay"
}

public enum DefaultProcessCountProvider: ClampedIntDefaultProvider {
    public static let defaultValue = 8, validRange = 0...20
}

public enum ClampedTemperatureRowsProvider: ClampedIntDefaultProvider {
    public static let defaultValue = 0, validRange = 0...60
}

/// Per-module second-level panel preferences. `nil` fields fall back to factory defaults.
public struct ModulePanelSettings: Hashable, Sendable, Codable {
    @DefaultCodable<DefaultProcessCountProvider> public var processCount: Int
    @DefaultEmptySet public var hiddenRows: Set<String>
    @Defaulted public var historyWindow: HistoryWindow
    public var processFormat: ProcessFormat?
    public var diskSort: ProcessSample.DiskProcessSort?
    public var networkGraph: MirroredGraphStyle?
    public var diskActivityGraph: MirroredGraphStyle?
    public var diskActivityPlacement: DiskActivityPlacement?
    public var bandwidthMode: NetworkBandwidthMode?
    public var sensorsDisplayMode: SensorsDisplayMode?
    public var effectiveSensorsDisplayMode: SensorsDisplayMode { sensorsDisplayMode ?? .grouped }
    /// Temperature line cap (`0` means all lines).
    @DefaultCodable<ClampedTemperatureRowsProvider> public var temperatureRows: Int
    @DefaultTrue public var showPurgeable: Bool
    @DefaultEmptyArray public var rowOrder: [String]
    @DefaultEmptySet public var hiddenVolumes: Set<String>
    @DefaultEmptyArray public var volumeOrder: [String]
    @DefaultEmptySet public var hiddenInterfaces: Set<String>
    @DefaultEmptyArray public var interfaceOrder: [String]
    @DefaultEmptySet public var hiddenSensors: Set<String>
    @DefaultEmptyArray public var sensorOrder: [String]
    @DefaultEmptySet public var hiddenFans: Set<Int>
    @LenientDefaulted public var addressFilter: NetworkAddressFilter
    /// Opt-in public-IP lookup; off by default so the app makes no outbound request unasked.
    @DefaultFalse public var showsPublicIP: Bool

    public init(
        processCount: Int, hiddenRows: Set<String> = [], historyWindow: HistoryWindow = .hour,
        processFormat: ProcessFormat? = nil, diskSort: ProcessSample.DiskProcessSort? = nil,
        networkGraph: MirroredGraphStyle? = nil, diskActivityGraph: MirroredGraphStyle? = nil,
        diskActivityPlacement: DiskActivityPlacement? = nil, bandwidthMode: NetworkBandwidthMode? = nil,
        sensorsDisplayMode: SensorsDisplayMode? = nil, temperatureRows: Int = 0, showPurgeable: Bool = true,
        rowOrder: [String] = [], hiddenVolumes: Set<String> = [], volumeOrder: [String] = [],
        hiddenInterfaces: Set<String> = [], interfaceOrder: [String] = [],
        hiddenSensors: Set<String> = [], sensorOrder: [String] = [], hiddenFans: Set<Int> = [],
        addressFilter: NetworkAddressFilter = .default, showsPublicIP: Bool = false
    ) {
        (self.processCount, self.hiddenRows, self.historyWindow, self.processFormat, self.diskSort) =
            (DefaultProcessCountProvider.clamp(processCount), hiddenRows, historyWindow, processFormat, diskSort)
        (self.networkGraph, self.diskActivityGraph, self.diskActivityPlacement, self.bandwidthMode, self.sensorsDisplayMode) =
            (networkGraph, diskActivityGraph, diskActivityPlacement, bandwidthMode, sensorsDisplayMode)
        (self.temperatureRows, self.showPurgeable, self.rowOrder, self.hiddenVolumes, self.volumeOrder) =
            (ClampedTemperatureRowsProvider.clamp(temperatureRows), showPurgeable, rowOrder, hiddenVolumes, volumeOrder)
        (self.hiddenInterfaces, self.interfaceOrder, self.hiddenSensors, self.sensorOrder, self.hiddenFans) =
            (hiddenInterfaces, interfaceOrder, hiddenSensors, sensorOrder, hiddenFans)
        (self.addressFilter, self.showsPublicIP) = (addressFilter, showsPublicIP)
    }

    public func processFormat(for module: PopupModule) -> ProcessFormat { processFormat ?? .default(for: module) }
    public static func `default`(for module: PopupModule) -> ModulePanelSettings {
        ModulePanelSettings(processCount: module == .cpu ? 8 : (module == .memory || module == .disk ? 5 : 0))
    }
    public static let temperatureRowChoices = [0, 5, 10, 20, 40, 60]
}

public struct PopupPanelModel: Hashable, Sendable {
    public let module: PopupModule, rows: [PanelRow]
    public init(module: PopupModule, rows: [PanelRow]) { (self.module, self.rows) = (module, rows) }
}

/// Which history window a third-level card shows, mapped to one store resolution.
public enum HistoryWindow: String, CaseIterable, Codable, Sendable, Identifiable, PrefixedTitleKey {
    case minute, fiveMinutes, hour, day, week

    public static let titleKeyPrefix = "history.window"
    public var id: String { rawValue }

    public var seconds: TimeInterval {
        switch self {
        case .minute: 60
        case .fiveMinutes: 300
        case .hour: 3_600
        case .day: 86_400
        case .week: 7 * 86_400
        }
    }

    public var selectorKey: LocalizationKey { LocalizationKey(rawValue: "history.selector.\(rawValue)") }
}

/// Builds the second-level rows for each module without AppKit.
public enum PanelCatalog {
    private typealias M = BuiltinMetrics

    /// Applies user module settings to declared rows (visibility, ordering, process limit, graph style).
    public static func model(
        for module: PopupModule, settings provided: ModulePanelSettings? = nil,
        fanIndices: [Int], sensorModel: String? = nil
    ) -> PopupPanelModel {
        let settings = provided ?? .default(for: module)
        let configured: [PanelRow] = orderedRows(for: module, order: settings.rowOrder, sensorModel: sensorModel).compactMap { row in
            guard !settings.hiddenRows.contains(row.id) else { return nil }
            switch (module, row.id, row.content) {
            case (.sensors, "sensors.fans", _):
                let readouts = fanReadouts(indices: fanIndices, hidden: settings.hiddenFans)
                return readouts.isEmpty ? nil : row.withContent(.readouts(readouts))
            case (.sensors, "sensors.temperature", .readouts(let lines)):
                let individual = CatalogFilter.apply(
                    lines, order: settings.sensorOrder, hidden: settings.hiddenSensors,
                    id: { $0.value.attributes?["sensor"] ?? $0.value.name.rawValue }
                )
                if settings.effectiveSensorsDisplayMode == .grouped {
                    let grouped = groupedSensorReadouts(individual)
                    if !grouped.isEmpty { return row.withContent(.sensorGroups(grouped)) }
                }
                let limit = settings.temperatureRows > 0 ? min(settings.temperatureRows, individual.count) : individual.count
                return row.withContent(.readouts(Array(individual.prefix(limit))))
            case (.network, _, .interfaceList) where settings.bandwidthMode == .separate:
                return row.withContent(.interfaceListWithBandwidth(graph: settings.networkGraph ?? .centered))
            case (_, _, .diskActivity(let read, let write, _)):
                return row.withContent(.diskActivity(read: read, write: write, graph: settings.diskActivityGraph ?? .centered))
            case (_, _, .readWriteProcesses):
                return settings.processCount > 0
                    ? row.withContent(.readWriteProcesses(limit: settings.processCount, order: settings.diskSort ?? .automatic))
                    : nil
            case (_, _, .processes(let sort, _)) where row.id.hasSuffix(".processes"):
                return settings.processCount > 0 ? row.withContent(.processes(sort: sort, limit: settings.processCount)) : nil
            default:
                return row
            }
        }
        return PopupPanelModel(module: module, rows: configured)
    }

    /// Convenience overload for callers that only know the fan count (`0..<fanCount`).
    public static func model(
        for module: PopupModule, settings provided: ModulePanelSettings? = nil,
        fanCount: Int = 1, sensorModel: String? = nil
    ) -> PopupPanelModel {
        model(for: module, settings: provided, fanIndices: Array(0..<max(fanCount, 0)), sensorModel: sensorModel)
    }

    /// Display title for one fan index within the machine's reported `indices`.
    public static func fanTitle(index: Int, in indices: [Int]) -> DisplayText {
        indices == [0] ? .localized("panel.fan") : .counted("panel.fan.numbered", index + 1)
    }

    /// One readout line per reported fan; numbering follows SMC indices even when fans are hidden or sparse.
    static func fanReadouts(indices: [Int], hidden: Set<Int> = []) -> [PanelReadout] {
        let unique = CatalogFilter.unique(indices.filter { $0 >= 0 })
        return unique.compactMap { index in
            guard !hidden.contains(index) else { return nil }
            let attrs: MetricAttributes = ["fan": "\(index)"]
            return PanelReadout(title: fanTitle(index: index, in: unique), value: M.fanSpeed.ref(attributes: attrs), fraction: M.fanUtilization.ref(attributes: attrs))
        }
    }

    /// Group a flat sensor list by chip zone, preserving zone and sensor order; empty zones are omitted.
    private static func groupedSensorReadouts(_ individual: [PanelReadout]) -> [PanelSensorGroup] {
        let buckets = Dictionary(grouping: individual.compactMap { line -> (SensorNameTable.Domain, PanelReadout)? in
            if case .literal(let name) = line.title { (SensorNameTable.Domain.of(sensorName: name), line) } else { nil }
        }, by: \.0)
        return SensorNameTable.Domain.allCases.compactMap { domain in
            buckets[domain].map { PanelSensorGroup(id: domain.rawValue, title: .localized(domain.titleKey), members: $0.map(\.1), scaleMaximum: 100) }
        }
    }

    public static func model(for binding: ChartBinding) -> PopupPanelModel? { PopupModule.of(binding).map { model(for: $0) } }
    /// Catalog rows in saved order; unseen ids follow in catalog order.
    public static func orderedRows(for module: PopupModule, order: [String], sensorModel: String? = nil) -> [PanelRow] {
        CatalogFilter.apply(rows(for: module, sensorModel: sensorModel), order: order, hidden: [], id: \.id)
    }
    /// Factory row order for disk activity placement (`combined` keeps catalog order, `separate` places activity right after local volumes).
    public static func diskOrder(placement: DiskActivityPlacement) -> [String] {
        var order = rows(for: .disk).map(\.id)
        guard placement == .separate, let activity = order.firstIndex(of: "disk.activity") else { return order }
        order.remove(at: activity)
        order.insert("disk.activity", at: order.firstIndex(of: "disk.volumes").map { $0 + 1 } ?? 0)
        return order
    }
    /// `sensorModel` selects the Mac sensor name table; `nil` falls back to collector-reported names.
    public static func rows(for module: PopupModule, sensorModel: String? = nil) -> [PanelRow] {
        module == .sensors ? sensorRows(forModel: sensorModel) : (staticRows[module] ?? [])
    }

    private static let staticRows: [PopupModule: [PanelRow]] = {
        let ane = M.powerComponents.ref(attributes: ["component": "ane"])
        let memState = { (key: String) in M.memoryComposition.ref(attributes: ["state": key]) }
        let memComponents = M.memoryComposition.display.components
        let memComposition = memComponents.map { PanelCompositionItem(title: $0.title, value: memState($0.key), role: $0.role) }
            + [PanelCompositionItem(title: .localized("metric.memory.composition.free"), value: memState("free"), role: nil)]
        let swapUsed = M.memorySwapUsed.ref()
        let diskRead = M.diskIO.ref(attributes: ["direction": "read"]), diskWrite = M.diskIO.ref(attributes: ["direction": "write"])
        let powerTotal = M.powerTotal.ref()
        let powerItems = M.powerComponents.display.components.map {
            PanelLegendItem(title: $0.title, value: M.powerComponents.ref(attributes: ["component": $0.key]), role: $0.role)
        }
        let clusterLegend: (LocalizationKey, CoreCluster, ColorRole) -> PanelLegendItem = {
            PanelLegendItem(title: .localized($0), value: M.cpuCoreUtilization.ref(attributes: ["cluster": $1.rawValue], aggregation: .average), role: $2)
        }
        return [
            .cpu: sections([
                ("cpu.cores", "panel.cores", .coreRings(legend: [
                    clusterLegend("panel.efficiency", .efficiency, .secondary),
                    clusterLegend("panel.performance", .performance, .primary),
                ])),
                ("cpu.processes", "panel.processes", .processes(sort: .cpu, limit: 8)),
                ("cpu.load", "metric.load.title", .metrics([M.load1.ref(), M.load5.ref(), M.load15.ref()])),
            ]) + [PanelRow(id: "cpu.uptime", title: M.uptime.display.title, value: M.uptime.ref())],
            .gpu: [PanelRow(id: "gpu.ane", title: .localized("metric.power.ane"), value: ane, detail: [ane])],
            .memory: [
                section("memory.composition", "metric.memory.composition.title", detail: memComponents.map { memState($0.key) }, content: .composition(memComposition)),
                section("memory.processes", "panel.processes", content: .processes(sort: .memory, limit: 5)),
                section("memory.pages", "panel.memory.pages", content: .lines(readouts([
                    ("metric.memory.page.ins.title", M.memoryPageIns.ref()),
                    ("metric.memory.page.outs.title", M.memoryPageOuts.ref()),
                ]))),
                section("memory.swap", "metric.memory.swap.used.title", detail: [swapUsed], content: .swap(used: swapUsed, total: M.memorySwapLimit.ref())),
            ],
            .disk: sections([
                ("disk.volumes", VolumeClass.local.titleKey, .volumeList(.local)),
                ("disk.networkVolumes", VolumeClass.network.titleKey, .volumeList(.network)),
                ("disk.removableVolumes", VolumeClass.removable.titleKey, .volumeList(.removable)),
            ]) + [
                section("disk.activity", "panel.disk.activity", detail: [diskRead, diskWrite], content: .diskActivity(read: diskRead, write: diskWrite, graph: .centered)),
                section("disk.processes", "panel.processes", content: .readWriteProcesses(limit: 5, order: .automatic)),
            ],
            .network: sections([
                ("network.location", "panel.network.location", .networkCard(.location)),
                ("network.interfaces", "panel.network.interfaces", .interfaceList),
                ("network.publicIP", "panel.network.publicIP", .networkCard(.publicIP)),
                ("network.addresses", "panel.network.addresses", .networkCard(.addresses)),
                ("network.inactive", "panel.network.inactive", .networkCard(.inactive)),
            ]),
            .power: [section("power.flow", "panel.power.breakdown", detail: [powerTotal], content: .powerFlow(total: powerTotal, components: powerItems))],
        ]
    }()

    private static func sensorRows(forModel model: String?) -> [PanelRow] {
        let temperature: PanelRowContent = SensorNameTable.entries(forModel: model).map { entries in
            .readouts(entries.map {
                let ref = M.temperature.ref(attributes: ["sensor": $0.key])
                return PanelReadout(title: .literal($0.name), value: ref, fraction: ref, scaleMaximum: 100)
            })
        } ?? .sensorReadings(scaleMaximum: 100)
        return [
            section("sensors.temperature", "panel.temperature", detail: [M.cpuTemperature.ref()], scaleMaximum: 100, content: temperature),
            section("sensors.fans", "panel.fans", content: .readouts(fanReadouts(indices: [0]))),
            section("sensors.frequency", "panel.frequency", content: .readouts(readouts([
                ("panel.efficiency.cores", M.cpuFrequency.ref(attributes: ["cluster": "E"])),
                ("panel.performance.cores", M.cpuFrequency.ref(attributes: ["cluster": "P"])),
                ("panel.graphics", M.gpuFrequency.ref()),
            ]))),
        ]
    }

    private static func sections(_ specs: [(String, LocalizationKey, PanelRowContent)]) -> [PanelRow] { specs.map { section($0.0, $0.1, content: $0.2) } }
    private static func section(_ id: String, _ title: LocalizationKey, detail: [MetricRef] = [], scaleMaximum: Double? = nil, content: PanelRowContent) -> PanelRow {
        PanelRow(id: id, title: .localized(title), value: nil, detail: detail, scaleMaximum: scaleMaximum, content: content)
    }
    private static func readouts(_ specs: [(LocalizationKey, MetricRef)]) -> [PanelReadout] { specs.map { PanelReadout(title: .localized($0.0), value: $0.1) } }
}

/// Filters and orders a runtime catalog (volumes, interfaces, sensors): unknown ids drop,
/// duplicates collapse, and unseen items keep their runtime position at the end.
public enum CatalogFilter {
    static func unique<ID: Hashable>(_ ids: [ID]) -> [ID] {
        var seen = Set<ID>()
        return ids.filter { seen.insert($0).inserted }
    }

    public static func sanitized<ID: Hashable>(_ order: [ID], known: [ID]) -> [ID] {
        let knownSet = Set(known)
        return unique(order.filter { knownSet.contains($0) } + known)
    }

    /// Splices a reordered visible subset back into `existing` (plus any unseen `allIDs`),
    /// leaving hidden or filtered-out entries in their original slots.
    public static func splicing<ID: Hashable>(
        visibleOrder: [ID], into existing: [ID], allIDs: [ID] = []
    ) -> [ID] {
        let uniqueVisible = unique(visibleOrder), visibleSet = Set(uniqueVisible)
        var nextVisible = uniqueVisible.makeIterator()
        var merged = unique(existing + allIDs).map { visibleSet.contains($0) ? (nextVisible.next() ?? $0) : $0 }
        while let extra = nextVisible.next() { merged.append(extra) }
        return merged
    }

    public static func apply<T>(_ items: [T], order: [String], hidden: Set<String>, id: (T) -> String) -> [T] {
        let visible = hidden.isEmpty ? items : items.filter { !hidden.contains(id($0)) }
        guard !order.isEmpty else { return visible }
        let byID = Dictionary(visible.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        return sanitized(order, known: visible.map(id)).compactMap { byID[$0] }
    }
}
