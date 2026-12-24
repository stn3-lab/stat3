import AppKit
import Foundation
import Stat3Charts
import Stat3Model

public enum AppearanceMode: String, CaseIterable, Codable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case system, light, dark
    public static let titleKeyPrefix = "appearance", defaultValue = Self.system
    public var appearance: NSAppearance? { self == .light ? NSAppearance(named: .aqua) : (self == .dark ? NSAppearance(named: .darkAqua) : nil) }
}

public enum EdgeStripEdge: String, CaseIterable, Codable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case left, right, top
    public static let titleKeyPrefix = "settings.edge", defaultValue = Self.right
}

public enum DockIconStyle: String, CaseIterable, Codable, Hashable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case bars, history, ring, dual
    public static let titleKeyPrefix = "settings.dock.style", defaultValue = Self.bars
}

/// Which display the screen-edge strip belongs to (`specific` stores its display id alongside).
public enum EdgeStripDisplay: String, CaseIterable, Codable, Hashable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case primary, main, active, specific
    public static let titleKeyPrefix = "settings.edge.display", defaultValue = Self.main
}

public enum DockIconMetric: String, CaseIterable, Codable, Sendable, DefaultCodableValue {
    case cpu, memory, gpu, temperature, gpuTemperature, fan, power, frequency
    public static let defaultValue = Self.memory

    private var spec: (metric: BuiltinMetric, role: ColorRole) {
        switch self {
        case .cpu: (BuiltinMetrics.cpuUtilization, .primary)
        case .memory: (BuiltinMetrics.memoryUtilization, .secondary)
        case .gpu: (BuiltinMetrics.gpuUtilization, .tertiary)
        case .temperature: (BuiltinMetrics.cpuTemperature, .accent)
        case .gpuTemperature: (BuiltinMetrics.gpuTemperature, .primary)
        case .fan: (BuiltinMetrics.fanSpeed, .secondary)
        case .power: (BuiltinMetrics.powerTotal, .primary)
        case .frequency: (BuiltinMetrics.cpuFrequency, .secondary)
        }
    }
    public var titleKey: LocalizationKey { if case .localized(let key) = spec.metric.display.title { key } else { LocalizationKey(rawValue: spec.metric.name.rawValue) } }
    public var role: ColorRole { spec.role }
    public var metricName: MetricName { spec.metric.name }
}

public enum DockClickAction: String, CaseIterable, Codable, Sendable, DefaultCodableValue {
    case togglePopup, openSettings
    public static let defaultValue = Self.togglePopup
    public var titleKey: LocalizationKey { self == .openSettings ? "settings.dock.click.settings" : "settings.dock.click.popup" }
}

public enum SampleInterval: String, CaseIterable, Codable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case slow, medium, fast
    public static let titleKeyPrefix = "settings.sample", defaultValue = Self.medium
    public var seconds: TimeInterval { self == .slow ? 5 : (self == .fast ? 1 : 2) }
}

public enum PopupNavigationMode: String, CaseIterable, Codable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case dualColumn, singleWindow
    public static let titleKeyPrefix = "settings.popup.navigation", defaultValue = Self.dualColumn
}

public enum MenuBarSpacing: String, CaseIterable, Codable, Sendable, PrefixedTitleKey, DefaultCodableValue {
    case compact, regular
    public static let titleKeyPrefix = "settings.spacing", defaultValue = Self.regular
    public var gap: CGFloat { self == .compact ? 4 : 8 }
}

/// The popup toolbar's eight slots, in canonical icon order.
public enum ToolSlot: String, CaseIterable, Codable, Sendable {
    case activityMonitor = "tool.activityMonitor", terminal = "tool.terminal"
    case diskUtility = "tool.diskUtility", systemSettings = "tool.systemSettings"
    case pause = "tool.pause", editMenu = "tool.editMenu", settings = "tool.settings", quit = "tool.quit"

    public var titleKey: LocalizationKey { LocalizationKey(rawValue: rawValue) }
    private var meta: (symbol: String, bundleID: String?) {
        switch self {
        case .activityMonitor: ("waveform.path.ecg", "com.apple.ActivityMonitor")
        case .terminal: ("terminal", "com.apple.Terminal")
        case .diskUtility: ("externaldrive", "com.apple.DiskUtility")
        case .systemSettings: ("gearshape.2", "com.apple.systempreferences")
        case .pause: ("pause.fill", nil)
        case .editMenu: ("square.grid.2x2", nil)
        case .settings: ("gearshape", nil)
        case .quit: ("power", nil)
        }
    }
    public var bundleID: String? { meta.bundleID }
    public var symbol: String { meta.symbol }
}

/// Which toolbar slots the popup draws and in what order (`order` keeps hidden slots in place).
public struct ToolRow: Hashable, Sendable {
    public var order: [ToolSlot], hidden: Set<ToolSlot>
    public static let factory = ToolRow()
    public init(order: [ToolSlot] = ToolSlot.allCases, hidden: Set<ToolSlot> = []) { (self.order, self.hidden) = (order, hidden) }
    public var visible: [ToolSlot] { order.filter { !hidden.contains($0) } }

    /// Unknown-to-file slots come last so an old file never hides a new tool, and at least one stays visible.
    public func normalized() -> ToolRow {
        let sanitizedOrder = CatalogFilter.sanitized(order, known: ToolSlot.allCases)
        var sanitizedHidden = hidden
        if sanitizedOrder.allSatisfy({ sanitizedHidden.contains($0) }), let fallback = sanitizedOrder.first {
            sanitizedHidden.remove(fallback)
        }
        return ToolRow(order: sanitizedOrder, hidden: sanitizedHidden)
    }
    public mutating func hide(_ slot: ToolSlot) { if visible.count > 1 { hidden.insert(slot) } }
}

extension AppLanguage: DefaultCodableValue { public static let defaultValue = Self.system }

public protocol LenientSettingsProvider: DefaultValueProvider {
    associatedtype Raw: Decodable = Value
    static func normalize(_ raw: Raw) -> Value
}
public extension LenientSettingsProvider {
    static func decode(from decoder: Decoder) throws -> Value { (try? decoder.singleValueContainer().decode(Raw.self)).map(normalize) ?? defaultValue }
}
public extension LenientSettingsProvider where Raw == Value { static func normalize(_ raw: Value) -> Value { raw } }

public enum SettingsDefaults {
    public enum Theme: LenientSettingsProvider { public static let defaultValue = ColorTheme.aurora }
    public enum Style: LenientSettingsProvider { public static let defaultValue = ChartStyle.fineTicks }
    public enum OTLPPort: LenientSettingsProvider {
        public static let defaultValue = UserSettings.defaultOTLPPort
        public static func normalize(_ raw: Int) -> UInt16 { UserSettings.clampedOTLPPort(raw) }
    }
    public enum EdgeOffset: LenientSettingsProvider {
        public static let defaultValue = UserSettings.defaultEdgeStripOffset
        public static func normalize(_ raw: Double) -> Double { UserSettings.clampedEdgeStripOffset(raw) }
    }
    private static func decodeSlots(_ decoder: Decoder) throws -> [ToolSlot] {
        try decoder.singleValueContainer().decode([String].self).compactMap(ToolSlot.init(rawValue:))
    }
    public enum ToolOrder: DefaultValueProvider {
        public static let defaultValue = ToolSlot.allCases
        public static func decode(from decoder: Decoder) throws -> [ToolSlot] { CatalogFilter.sanitized(try decodeSlots(decoder), known: ToolSlot.allCases) }
    }
    public enum HiddenTools: DefaultValueProvider {
        public static let defaultValue: [ToolSlot] = []
        public static func decode(from decoder: Decoder) throws -> [ToolSlot] { try decodeSlots(decoder) }
    }
    public enum Panels: DefaultValueProvider { public static let defaultValue: [String: ModulePanelSettings] = [:] }
}

/// User preferences that are not part of the chart layout.
@dynamicMemberLookup
public struct UserSettings: Hashable, Codable, Sendable {
    public static let currentSchemaVersion = 1
    public static let defaultOTLPPort: UInt16 = 4_318, validOTLPPortRange: ClosedRange<UInt16> = 1_024...65_535
    public static let defaultEdgeStripOffset = 0.5, factory = UserSettings()

    private enum SchemaCodingKeys: String, CodingKey { case schemaVersion }

    public static func clampedOTLPPort<T: BinaryInteger>(_ value: T) -> UInt16 { UInt16(clamping: clamp(Int(clamping: value), Int(validOTLPPortRange.lowerBound), Int(validOTLPPortRange.upperBound))) }
    public static func parsedOTLPPort(_ raw: String) -> UInt16? { Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)).map(clampedOTLPPort) }
    public static func clampedEdgeStripOffset(_ offset: Double) -> Double { offset.isFinite ? clamp(offset, 0, 1) : defaultEdgeStripOffset }
    private static func sortedHidden(_ slots: Set<ToolSlot>, order: [ToolSlot]) -> [ToolSlot] { ToolRow(order: order, hidden: slots).normalized().hidden.sorted { $0.rawValue < $1.rawValue } }

    public struct Storage: Hashable, Codable, Sendable {
        @LenientDefaulted public var language: AppLanguage = .system
        @DefaultCodable<SettingsDefaults.Theme> public var theme: ColorTheme = .aurora
        @LenientDefaulted public var appearance: AppearanceMode = .system
        @DefaultCodable<SettingsDefaults.Style> public var chartStyle: ChartStyle = .fineTicks
        @DefaultFalse public var edgeStripEnabled = false
        @DefaultFalse public var dockTileEnabled = false
        @DefaultFalse public var otlpEnabled = false
        @DefaultCodable<SettingsDefaults.OTLPPort> public var otlpPort: UInt16 = UserSettings.defaultOTLPPort
        @DefaultFalse public var collectionPaused = false
        @DefaultFalse public var combineProcesses = false
        @DefaultTrue public var monitorFrequency = true
        @DefaultTrue public var menuBarItemVisible = true
        @DefaultFalse public var menuBarMonochrome = false
        @DefaultTrue public var popupEnabled = true
        @LenientDefaulted public var popupNavigationMode: PopupNavigationMode = .dualColumn
        @LenientDefaulted public var edgeStripEdge: EdgeStripEdge = .right
        @DefaultCodable<SettingsDefaults.EdgeOffset> public var edgeStripOffset: Double = UserSettings.defaultEdgeStripOffset
        @LenientDefaulted public var edgeStripDisplay: EdgeStripDisplay = .main
        public var edgeStripDisplayID: String?
        @DefaultTrue public var autoHideInFullScreen = true
        @LenientDefaulted public var dockSecondaryMetric: DockIconMetric = .memory
        @LenientDefaulted public var dockIconStyle: DockIconStyle = .bars
        @LenientDefaulted public var dockClickAction: DockClickAction = .togglePopup
        @LenientDefaulted public var sampleInterval: SampleInterval = .medium
        @LenientDefaulted public var menuBarSpacing: MenuBarSpacing = .regular
        @DefaultCodable<SettingsDefaults.ToolOrder> public var toolRowOrder: [ToolSlot] = ToolSlot.allCases
        @DefaultCodable<SettingsDefaults.HiddenTools> fileprivate var hiddenToolRowItems: [ToolSlot] = []
        @LenientDefaulted public var temperatureUnit: TemperatureUnit = .auto
        @LenientDefaulted public var spaceUnit: SpaceUnit = .auto
        @LenientDefaulted public var bandwidthFormat: BandwidthFormat = .kilobytes
        @DefaultCodable<SettingsDefaults.Panels> public var modulePanels: [String: ModulePanelSettings] = [:]
        public var settingsPage: String?
    }

    private var storage: Storage

    public subscript<T>(dynamicMember keyPath: WritableKeyPath<Storage, T>) -> T {
        get { storage[keyPath: keyPath] }
        set { storage[keyPath: keyPath] = newValue }
    }

    public init(from decoder: Decoder) throws {
        storage = try Storage(from: decoder)
        toolRow = ToolRow(order: storage.toolRowOrder, hidden: Set(storage.hiddenToolRowItems))
    }

    public func encode(to encoder: Encoder) throws {
        try storage.encode(to: encoder)
        var container = encoder.container(keyedBy: SchemaCodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
    }

    public var hiddenTools: Set<ToolSlot> {
        get { ToolRow(order: storage.toolRowOrder, hidden: Set(storage.hiddenToolRowItems)).normalized().hidden }
        set { storage.hiddenToolRowItems = Self.sortedHidden(newValue, order: storage.toolRowOrder) }
    }

    public init(
        language: AppLanguage = .system, theme: ColorTheme = .aurora, appearance: AppearanceMode = .system,
        chartStyle: ChartStyle = .fineTicks, edgeStripEnabled: Bool = false, dockTileEnabled: Bool = false,
        otlpEnabled: Bool = false, otlpPort: UInt16 = UserSettings.defaultOTLPPort,
        collectionPaused: Bool = false, combineProcesses: Bool = false, monitorFrequency: Bool = true,
        menuBarItemVisible: Bool = true, menuBarMonochrome: Bool = false, popupEnabled: Bool = true,
        popupNavigationMode: PopupNavigationMode = .dualColumn, edgeStripEdge: EdgeStripEdge = .right,
        edgeStripOffset: Double = UserSettings.defaultEdgeStripOffset, edgeStripDisplay: EdgeStripDisplay = .main,
        edgeStripDisplayID: String? = nil, autoHideInFullScreen: Bool = true,
        dockSecondaryMetric: DockIconMetric = .memory, dockIconStyle: DockIconStyle = .bars,
        dockClickAction: DockClickAction = .togglePopup, sampleInterval: SampleInterval = .medium,
        menuBarSpacing: MenuBarSpacing = .regular, toolRowOrder: [ToolSlot] = ToolSlot.allCases,
        hiddenTools: Set<ToolSlot> = [], temperatureUnit: TemperatureUnit = .auto,
        spaceUnit: SpaceUnit = .auto, bandwidthFormat: BandwidthFormat = .kilobytes,
        modulePanels: [String: ModulePanelSettings] = [:], settingsPage: String? = nil
    ) {
        var s = Storage()
        (s.language, s.theme, s.appearance, s.chartStyle) = (language, theme, appearance, chartStyle)
        (s.edgeStripEnabled, s.dockTileEnabled, s.otlpEnabled) = (edgeStripEnabled, dockTileEnabled, otlpEnabled)
        (s.otlpPort, s.edgeStripOffset) = (Self.clampedOTLPPort(otlpPort), Self.clampedEdgeStripOffset(edgeStripOffset))
        (s.collectionPaused, s.combineProcesses, s.monitorFrequency) = (collectionPaused, combineProcesses, monitorFrequency)
        (s.menuBarItemVisible, s.menuBarMonochrome, s.popupEnabled) = (menuBarItemVisible, menuBarMonochrome, popupEnabled)
        (s.popupNavigationMode, s.edgeStripEdge) = (popupNavigationMode, edgeStripEdge)
        (s.edgeStripDisplay, s.edgeStripDisplayID, s.autoHideInFullScreen) = (edgeStripDisplay, edgeStripDisplayID, autoHideInFullScreen)
        (s.dockSecondaryMetric, s.dockIconStyle, s.dockClickAction) = (dockSecondaryMetric, dockIconStyle, dockClickAction)
        (s.sampleInterval, s.menuBarSpacing) = (sampleInterval, menuBarSpacing)
        let normalizedRow = ToolRow(order: toolRowOrder, hidden: hiddenTools).normalized()
        (s.toolRowOrder, s.hiddenToolRowItems) = (normalizedRow.order, normalizedRow.hidden.sorted { $0.rawValue < $1.rawValue })
        (s.temperatureUnit, s.spaceUnit, s.bandwidthFormat) = (temperatureUnit, spaceUnit, bandwidthFormat)
        (s.modulePanels, s.settingsPage) = (modulePanels, settingsPage)
        self.storage = s
    }

    public func panelSettings(for module: PopupModule) -> ModulePanelSettings { storage.modulePanels[module.rawValue] ?? .default(for: module) }
    public mutating func setPanelSettings(_ panel: ModulePanelSettings, for module: PopupModule) {
        storage.modulePanels[module.rawValue] = (panel == .default(for: module)) ? nil : panel
    }
    subscript(panel module: PopupModule) -> ModulePanelSettings {
        get { panelSettings(for: module) }
        set { setPanelSettings(newValue, for: module) }
    }
    public var toolRow: ToolRow {
        get { ToolRow(order: storage.toolRowOrder, hidden: hiddenTools).normalized() }
        set {
            let normalized = newValue.normalized()
            (storage.toolRowOrder, hiddenTools) = (normalized.order, normalized.hidden)
        }
    }
}
