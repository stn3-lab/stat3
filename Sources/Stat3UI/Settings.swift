import AppKit
import Foundation
import Stat3Charts
import Stat3Model
import Stat3Store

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
    public static let defaultOTLPPort: UInt16 = 4_318, validOTLPPortRange: ClosedRange<UInt16> = 1_024...65_535
    public static let defaultEdgeStripOffset = 0.5, factory = UserSettings()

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
    public func encode(to encoder: Encoder) throws { try storage.encode(to: encoder) }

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

/// Current registration state of the launch-at-login item, mirroring `SMAppService.Status`.
public enum LoginItemStatus: Equatable, Sendable {
    case enabled, requiresApproval, notRegistered, notFound
    public func apply(enabled: Bool, register: () throws -> Void, unregister: () throws -> Void) rethrows {
        if enabled { if self != .enabled { try register() } }
        else if self != .notRegistered, self != .notFound { try unregister() }
    }
}

/// A launch-at-login backend (`SMAppService.mainApp` in the app, a fake in tests).
@MainActor
public protocol LoginItemService: AnyObject {
    var status: LoginItemStatus { get }
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
    func openSystemSettingsLoginItems()
}

public extension LoginItemService {
    var status: LoginItemStatus { isEnabled ? .enabled : .notRegistered }
    func openSystemSettingsLoginItems() {}
}

@MainActor
public final class NoopLoginItemService: LoginItemService {
    public private(set) var isEnabled: Bool
    public init(isEnabled: Bool = false) { self.isEnabled = isEnabled }
    public func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}

/// The portable part of a user-initiated backup: preferences plus surface layouts.
public struct ConfigurationBackup: Codable, Sendable {
    public static let currentVersion = 1, maxFileBytes = 2 * 1024 * 1024
    public var version: Int, settings: UserSettings, configuration: Configuration

    public init(settings: UserSettings, configuration: Configuration) {
        (self.version, self.settings, self.configuration) = (Self.currentVersion, settings, configuration)
    }
    public func encoded() throws -> Data { try BoundedJSON.encode(self) }
    public static func decoded(contentsOf url: URL) throws -> ConfigurationBackup {
        do { return try decoded(from: try BoundedJSON.read(at: url, maxBytes: maxFileBytes)) }
        catch is BoundedJSON.ReadError { throw ConfigurationBackupError.invalid }
    }
    public static func decoded(from data: Data) throws -> ConfigurationBackup {
        guard data.count <= maxFileBytes else { throw ConfigurationBackupError.invalid }
        let backup = try JSONDecoder().decode(ConfigurationBackup.self, from: data)
        guard backup.version == currentVersion, backup.configuration.isValid, BoundedJSON.supportsSettingsSchema(data, nested: true) else { throw ConfigurationBackupError.invalid }
        return backup
    }
}

public enum ConfigurationBackupError: Error, Equatable { case invalid }

/// Reads and writes the two small JSON files that survive a launch: chart layout and preferences.
public struct ConfigurationStore: Sendable {
    public static let maxConfigurationBytes = 2 * 1024 * 1024, maxSettingsBytes = 1 * 1024 * 1024, maxDeclarationBytes = 1 * 1024 * 1024
    public let directory: URL
    public init(directory: URL = ConfigurationStore.defaultDirectory) { self.directory = directory }

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Stat3", isDirectory: true)
    }
    public var configurationURL: URL { directory.appendingPathComponent("configuration.json") }
    public var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    public var declarationsDirectory: URL { directory.appendingPathComponent("declarations", isDirectory: true) }

    /// Reads every `*.json` in `declarations/`. Any file with issues is rejected whole.
    public func loadDeclarations() -> DeclarationLoad {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: declarationsDirectory.path) else { return .empty }
        var load = DeclarationLoad(), seen: Set<String> = []
        func reject(_ file: String, _ message: String) {
            load.rejected.append(DeclarationRejection(file: file, issues: [DeclarationIssue(path: file, message: message)]))
        }
        for name in names.filter({ $0.hasSuffix(".json") }).sorted() {
            do {
                let data = try BoundedJSON.read(at: declarationsDirectory.appendingPathComponent(name), maxBytes: Self.maxDeclarationBytes)
                let declaration = try JSONDecoder().decode(SourceDeclaration.self, from: data)
                let origins = declaration.charts.map { DeclaredChartInstaller.origin(source: declaration.source, chart: $0) }
                let issues = declaration.issues() + origins.filter(seen.contains).map {
                    DeclarationIssue(path: "charts", message: "\($0) is already declared by another file")
                }
                if issues.isEmpty {
                    seen.formUnion(origins)
                    load.declarations.append(declaration)
                } else { load.rejected.append(DeclarationRejection(file: name, issues: issues)) }
            } catch BoundedJSON.ReadError.tooLarge(_, let limit) { reject(name, "file exceeds \(limit) byte limit") }
            catch is BoundedJSON.ReadError { reject(name, "file cannot be read") }
            catch { reject(name, "\(error)") }
        }
        return load
    }

    public func loadConfiguration() -> Configuration { loadOrQuarantine(Configuration.self, from: configurationURL, maxBytes: Self.maxConfigurationBytes) { _, v in v.isValid } ?? .factory }
    public func saveConfiguration(_ configuration: Configuration) throws { try BoundedJSON.write(configuration, to: configurationURL) }
    public func loadSettings() -> UserSettings { loadOrQuarantine(UserSettings.self, from: settingsURL, maxBytes: Self.maxSettingsBytes) { data, _ in BoundedJSON.supportsSettingsSchema(data) } ?? .factory }
    public func saveSettings(_ settings: UserSettings) throws { try BoundedJSON.write(settings, to: settingsURL) }

    private func loadOrQuarantine<T: Decodable>(_ type: T.Type, from url: URL, maxBytes: Int, validate: (Data, T) -> Bool) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try BoundedJSON.read(at: url, maxBytes: maxBytes)
            if let value = try? JSONDecoder().decode(type, from: data), validate(data, value) { return value }
        } catch BoundedJSON.ReadError.unreadable { return nil }
        catch {}
        _ = try? FileQuarantine.quarantine(at: url)
        return nil
    }
}

private enum BoundedJSON {
    enum ReadError: Error { case unreadable, tooLarge(actual: Int, limit: Int) }
    private struct SchemaProbe: Decodable { let schemaVersion: Int? }
    private struct BackupSchemaEnvelope: Decodable { let settings: SchemaProbe }

    static func supportsSettingsSchema(_ data: Data, nested: Bool = false) -> Bool {
        let probe = nested ? (try? JSONDecoder().decode(BackupSchemaEnvelope.self, from: data))?.settings
                           : (try? JSONDecoder().decode(SchemaProbe.self, from: data))
        return probe.map { $0.schemaVersion == nil || $0.schemaVersion == 1 } == true
    }
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }
    static func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(value).write(to: url, options: .atomic)
    }
    static func read(at url: URL, maxBytes: Int) throws -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw ReadError.unreadable }
        defer { try? handle.close() }
        var status = stat(), data = Data()
        guard fstat(handle.fileDescriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw ReadError.unreadable }
        while data.count <= maxBytes {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: maxBytes + 1 - data.count) } catch { throw ReadError.unreadable }
            guard let chunk, !chunk.isEmpty else { return data }
            data.append(chunk)
        }
        throw ReadError.tooLarge(actual: data.count, limit: maxBytes)
    }
}

public struct DeclarationRejection: Hashable, Sendable {
    public let file: String, issues: [DeclarationIssue]
    public init(file: String, issues: [DeclarationIssue]) { (self.file, self.issues) = (file, issues) }
}

public struct DeclarationLoad: Hashable, Sendable {
    public var declarations: [SourceDeclaration], rejected: [DeclarationRejection]
    public static let empty = DeclarationLoad()
    public init(declarations: [SourceDeclaration] = [], rejected: [DeclarationRejection] = []) { (self.declarations, self.rejected) = (declarations, rejected) }
}

/// Owns the app's persisted layout, preferences, and once-installed declaration files across launches.
@MainActor
final class ConfigurationSession {
    let files: ConfigurationStore
    private(set) var configuration: Configuration, settings: UserSettings, declarationLoad: DeclarationLoad

    init(files: ConfigurationStore = ConfigurationStore()) {
        self.files = files
        let loadedConfiguration = files.loadConfiguration(), load = files.loadDeclarations()
        (self.settings, self.declarationLoad) = (files.loadSettings(), load)
        // A declaration is installed once; card origin prevents overwriting later user edits/removals.
        self.configuration = DeclaredChartInstaller.install(load.declarations, into: loadedConfiguration).configuration
        if configuration != loadedConfiguration { try? files.saveConfiguration(configuration) }
    }

    var directory: URL { files.directory }
    var declarationsDirectory: URL { files.declarationsDirectory }
    var declarations: [SourceDeclaration] { declarationLoad.declarations }
    var declarationRejected: [DeclarationRejection] { declarationLoad.rejected }
    var historyDatabasePath: String { files.directory.appendingPathComponent("history.sqlite").path }
    var historyDatabaseSize: Int64? { MetricStore.fileSize(atPath: historyDatabasePath) }

    /// Installs the built-in Local AI preset on request, then reloads declarations so UI reflects it immediately.
    @discardableResult
    func installLocalAIPreset() -> LocalAIPresetInstall? {
        guard let outcome = try? LocalAIPreset.install(in: declarationsDirectory) else { return nil }
        declarationLoad = files.loadDeclarations()
        let installed = DeclaredChartInstaller.install(declarationLoad.declarations, into: configuration)
        configuration = installed.configuration
        if !installed.installed.isEmpty { try? files.saveConfiguration(configuration) }
        return outcome
    }

    func updateConfiguration(_ mutate: (inout Configuration) -> Void) {
        mutate(&configuration)
        try? files.saveConfiguration(configuration)
    }
    func setConfiguration(_ configuration: Configuration) { updateConfiguration { $0 = configuration } }
    func setLayout(_ layout: SurfaceLayout) { updateConfiguration { $0.setLayout(layout) } }
    func updateSettings(_ mutate: (inout UserSettings) -> Void) {
        mutate(&settings)
        try? files.saveSettings(settings)
    }
    func setSettings(_ settings: UserSettings) { updateSettings { $0 = settings } }
}

/// Result reported by the diagnostics page after a Local AI preset install attempt.
enum LocalAIPresetStatus: Equatable, Sendable { case installed, alreadyInstalled, failed }
