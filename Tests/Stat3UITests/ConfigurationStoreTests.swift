import Foundation
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model

final class ConfigurationStoreTests: XCTestCase {
    private var directory: URL!
    private var store: ConfigurationStore!

    override func setUpWithError() throws {
        directory = try UITestSupport.tempDirectory(prefix: "stat3-tests", in: self)
        store = ConfigurationStore(directory: directory)
    }

    private func writeSettings(_ json: String) throws { try Data(json.utf8).write(to: store.settingsURL) }
    private func quarantinedFiles(prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }.sorted()
    }
    private func assertQuarantinedConfig(raw: Data? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> (Configuration, String) {
        if let raw { try raw.write(to: store.configurationURL) }
        let loaded = store.loadConfiguration()
        XCTAssertEqual([loaded.schemaVersion, loaded.layouts.count], [Configuration.currentSchemaVersion, SurfaceKind.allCases.count], file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.configurationURL.path), file: file, line: line)
        let quarantined = try quarantinedFiles(prefix: "configuration.json.corrupt-")
        XCTAssertEqual(quarantined.count, 1, file: file, line: line)
        if let raw { XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(quarantined[0])), raw, file: file, line: line) }
        return (loaded, quarantined[0])
    }
    private func assertQuarantinedSettings(payload: Data? = nil, expectedCount: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws {
        if let payload { try payload.write(to: store.settingsURL) }
        XCTAssertEqual(store.loadSettings(), .factory, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.settingsURL.path), file: file, line: line)
        XCTAssertEqual(try quarantinedFiles(prefix: "settings.json.corrupt-").count, expectedCount, file: file, line: line)
    }
    private func assertBackupInvalid(_ decode: () throws -> ConfigurationBackup, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try decode(), file: file, line: line) { XCTAssertEqual($0 as? ConfigurationBackupError, .invalid, file: file, line: line) }
    }
    private func sampleDeclaration(schemaVersion: Int = SourceDeclaration.currentSchemaVersion, title: String = "Valid") -> SourceDeclaration {
        let metric = DeclaredMetric(name: "ai.tokens.rate", title: "Tokens/s", unit: .one, shape: .scalar)
        let chart = DeclaredChart(id: "tokens", title: "Tokens/s", chart: .value, surface: .popup, metrics: [DeclaredRef(name: "ai.tokens.rate")])
        return SourceDeclaration(schemaVersion: schemaVersion, source: "otlp", title: title, metrics: [metric], charts: [chart])
    }
    private func writeDeclaration(_ declaration: SourceDeclaration, named file: String) throws {
        try FileManager.default.createDirectory(at: store.declarationsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(declaration).write(to: store.declarationsDirectory.appendingPathComponent(file))
    }
    private func writeSparseFile(at url: URL, bytes: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(bytes))
    }
    private func mutatingFactoryBackup(_ mutate: (inout [String: Any]) throws -> Void) throws -> Data {
        let baseData = try ConfigurationBackup(settings: .factory, configuration: .factory).encoded()
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        try mutate(&root)
        return try JSONSerialization.data(withJSONObject: root)
    }

    func testConfigurationDefaultsRoundTripV1AndDualDock() throws {
        let missing = store.loadConfiguration()
        XCTAssertEqual([missing.schemaVersion, missing.layouts.count], [Configuration.currentSchemaVersion, SurfaceKind.allCases.count])
        XCTAssertEqual(store.loadSettings(), .factory)

        var configuration = Configuration.factory
        configuration.setLayout(SurfaceLayout(surface: .dock, cards: []))
        try store.saveConfiguration(configuration)
        let loaded = store.loadConfiguration()
        XCTAssertEqual(loaded.layout(for: .dock)?.cards.count, 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(loaded), try encoder.encode(configuration))
        XCTAssertEqual(loaded.layouts.flatMap { $0.cards.map(\.id) }, configuration.layouts.flatMap { $0.cards.map(\.id) })

        let slotID = UUID(), bindingJSON = String(decoding: try JSONEncoder().encode(ChartBinding(chart: .value, metrics: [.local(BuiltinMetrics.cpuUtilization.name)])), as: UTF8.self)
        try Data(#"{"schemaVersion":1,"layouts":[{"surface":"dock","slots":[{"id":"\#(slotID.uuidString)","binding":\#(bindingJSON)}]}]}"#.utf8).write(to: store.configurationURL)
        let v1Loaded = store.loadConfiguration()
        XCTAssertTrue(v1Loaded.schemaVersion == Configuration.currentSchemaVersion && v1Loaded.layout(for: .dock)?.cards.map(\.id) == [slotID])

        let dualCard = Card.singleChart(ChartBinding(chart: .value, metrics: [.local(BuiltinMetrics.cpuUtilization.name), .local(BuiltinMetrics.memoryUtilization.name)]))
        var dualConfig = Configuration.factory
        dualConfig.setLayout(SurfaceLayout(surface: .dock, cards: [dualCard]))
        XCTAssertTrue(dualConfig.isValid)
        try store.saveConfiguration(dualConfig)
        let dualLoaded = store.loadConfiguration()
        XCTAssertTrue(try quarantinedFiles(prefix: "configuration.json.corrupt-").isEmpty)
        XCTAssertEqual(dualLoaded.layout(for: .dock)?.cards.first?.primaryChart?.metrics.map(\.name),
                       [BuiltinMetrics.cpuUtilization.name, BuiltinMetrics.memoryUtilization.name])

        let backupURL = directory.appendingPathComponent("dual-dock-backup.json")
        try ConfigurationBackup(settings: UserSettings(dockIconStyle: .dual), configuration: dualConfig).encoded().write(to: backupURL)
        let decoded = try ConfigurationBackup.decoded(contentsOf: backupURL)
        XCTAssertEqual(decoded.settings.dockIconStyle, .dual)
        XCTAssertEqual(decoded.configuration.layout(for: .dock)?.cards.first?.primaryChart?.metrics.count, 2)
    }

    func testModulePanelSettingsRoundTripAndFallBackToTheirDefaults() throws {
        let custom = ModulePanelSettings(
            processCount: 20, hiddenRows: ["cpu.load", "cpu.uptime"], historyWindow: .week, diskSort: .read,
            networkGraph: .separate, diskActivityGraph: .stacked, diskActivityPlacement: .separate,
            bandwidthMode: .separate, sensorsDisplayMode: .all, temperatureRows: 10,
            hiddenVolumes: ["/Volumes/Archive"], volumeOrder: ["/", "/Volumes/Archive"],
            hiddenInterfaces: ["en5"], interfaceOrder: ["en1", "en0"],
            hiddenSensors: ["Tp01"], sensorOrder: ["Ta0p", "Tp01"], hiddenFans: [1]
        )
        var settings = UserSettings()
        settings.setPanelSettings(custom, for: .cpu)
        try store.saveSettings(settings)

        let loaded = store.loadSettings()
        XCTAssertEqual(loaded.panelSettings(for: .cpu), custom)
        XCTAssertEqual(loaded.panelSettings(for: .memory), .default(for: .memory), "a module without stored settings uses its factory panel")

        settings.setPanelSettings(ModulePanelSettings(processCount: 20), for: .cpu)
        XCTAssertEqual(settings.modulePanels["cpu"]?.processCount, 20)
        settings.setPanelSettings(.default(for: .cpu), for: .cpu)
        XCTAssertNil(settings.modulePanels["cpu"], "the factory value is the absence of an override, not a stored copy")
    }

    func testSettingsRoundTripMigrationAndClamping() throws {
        let settings = UserSettings(
            language: .simplifiedChinese, theme: .orchid, appearance: .dark, edgeStripEnabled: true,
            dockTileEnabled: true, collectionPaused: true, monitorFrequency: false, sampleInterval: .fast
        )
        try store.saveSettings(settings)
        XCTAssertEqual(store.loadSettings(), settings)

        try writeSettings(#"{"language":"english","theme":"reef","appearance":"dark","edgeStripEnabled":true,"dockTileEnabled":false}"#)
        let legacy = store.loadSettings()
        XCTAssertTrue(legacy.language == .english && legacy.theme == .reef && legacy.appearance == .dark && legacy.otlpPort == 4_318)
        XCTAssertEqual([legacy.edgeStripEnabled, legacy.otlpEnabled, legacy.monitorFrequency], [true, false, true])

        try writeSettings(#"{"language":"english","theme":"reef"}"#)
        let noToolbar = store.loadSettings()
        XCTAssertTrue(noToolbar.toolRowOrder == ToolSlot.allCases && noToolbar.hiddenTools.isEmpty)

        for (json, expected) in [(#"{"edgeStripOffset":-5}"#, 0.0), (#"{"edgeStripOffset":1e308}"#, 1.0),
                                 (#"{"edgeStripOffset":0.25}"#, 0.25), (#"{"edgeStripOffset":"NaN"}"#, 0.5)] {
            try writeSettings(json)
            XCTAssertEqual(store.loadSettings().edgeStripOffset, expected, accuracy: 1e-9)
        }
        for (raw, expected) in [(Double.nan, 0.5), (.infinity, 0.5), (-.infinity, 0.5), (-1, 0), (2, 1)] {
            XCTAssertEqual(UserSettings(edgeStripOffset: raw).edgeStripOffset, expected)
        }
    }

    func testOTLPPortDefaultsPersistsAndClampsInvalidValues() throws {
        XCTAssertEqual(UserSettings.factory.otlpPort, 4_318)
        try store.saveSettings(UserSettings(otlpPort: 14_318))
        XCTAssertEqual(store.loadSettings().otlpPort, 14_318)
        for (json, expected) in [
            (#"{"otlpPort":80}"#, UInt16(1_024)), (#"{"otlpPort":70000}"#, 65_535), (#"{"otlpPort":"not-a-port"}"#, 4_318),
        ] {
            try writeSettings(json)
            XCTAssertEqual(store.loadSettings().otlpPort, expected)
        }
    }

    func testMenuBarSpacingKeepsTheReferencesTwoSteps() throws {
        XCTAssertEqual(MenuBarSpacing.allCases, [.compact, .regular])
        XCTAssertEqual(MenuBarSpacing.allCases.map(\.gap), [4, 8])
        try writeSettings(#"{"menuBarSpacing":"wide"}"#)
        XCTAssertEqual(store.loadSettings().menuBarSpacing, .regular)
    }

    func testToolbarOrderHidingAndNormalization() throws {
        var settings = UserSettings()
        (settings.toolRowOrder, settings.hiddenTools) = ([.quit, .settings, .pause, .activityMonitor], [.pause])
        try store.saveSettings(settings)

        let loaded = store.loadSettings()
        XCTAssertEqual(Array(loaded.toolRow.visible.prefix(3)), [.quit, .settings, .activityMonitor])
        XCTAssertTrue(loaded.toolRow.visible.contains(.terminal), "tools missing from an older file stay visible")
        XCTAssertEqual(loaded.hiddenTools, [.pause])
        XCTAssertEqual(loaded.toolRowOrder.filter { !loaded.hiddenTools.contains($0) }, loaded.toolRow.visible)
        let file = try String(contentsOf: store.settingsURL, encoding: .utf8)
        for token in ["\"toolRowOrder\"", "\"hiddenToolRowItems\"", "tool.pause"] { XCTAssertTrue(file.contains(token)) }

        var row = ToolRow(order: [.activityMonitor, .terminal, .pause, .quit], hidden: [.terminal])
        for slot: ToolSlot in [.quit, .pause, .activityMonitor] { row.hide(slot) }
        XCTAssertEqual(row.visible, [.activityMonitor], "the last tool cannot be hidden")

        let normalized = ToolRow(order: [.quit, .pause], hidden: Set(ToolSlot.allCases)).normalized()
        XCTAssertEqual(normalized.visible, [.quit])
        XCTAssertEqual(normalized.hidden.count, ToolSlot.allCases.count - 1)

        let allHidden = ToolSlot.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        try writeSettings(#"{"hiddenToolRowItems":[\#(allHidden)]}"#)
        let decodedDefault = store.loadSettings(), initDefault = UserSettings(hiddenTools: Set(ToolSlot.allCases))
        XCTAssertEqual(decodedDefault, initDefault)
        XCTAssertEqual(decodedDefault.hashValue, initDefault.hashValue)

        try writeSettings(#"{"toolRowOrder":["tool.quit","tool.pause"],"hiddenToolRowItems":[\#(allHidden)]}"#)
        let decodedCustom = store.loadSettings()
        let initCustom = UserSettings(toolRowOrder: [.quit, .pause], hiddenTools: Set(ToolSlot.allCases))
        XCTAssertEqual(initCustom.toolRowOrder.count, ToolSlot.allCases.count)
        XCTAssertEqual(decodedCustom, initCustom)
        XCTAssertEqual(decodedCustom.hashValue, initCustom.hashValue)
        XCTAssertEqual(decodedCustom.toolRow.visible, [.quit])
        XCTAssertEqual(decodedCustom.hiddenTools.count, ToolSlot.allCases.count - 1)

        try store.saveSettings(decodedCustom)
        let savedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.settingsURL)) as? [String: Any])
        let savedHidden = try XCTUnwrap(savedJSON["hiddenToolRowItems"] as? [String])
        XCTAssertEqual(savedHidden.count, ToolSlot.allCases.count - 1)
        XCTAssertFalse(savedHidden.contains(ToolSlot.quit.rawValue))
    }

    func testCorruptUnsupportedAndOversizedFilesAreQuarantinedOrRejected() throws {
        _ = try assertQuarantinedConfig(raw: Data("not json".utf8))
        for file in try quarantinedFiles(prefix: "configuration.json.corrupt-") { try FileManager.default.removeItem(at: directory.appendingPathComponent(file)) }

        var future = Configuration.factory
        future.schemaVersion = 999
        let futureData = try JSONEncoder().encode(future)
        let (loaded, quarantined) = try assertQuarantinedConfig(raw: futureData)
        try store.saveConfiguration(loaded)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(quarantined)), futureData)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(quarantined))

        let badSettings = [Data("{bad json".utf8), Data(#"{"schemaVersion":99,"theme":"reef"}"#.utf8)]
        for (index, payload) in badSettings.enumerated() { try assertQuarantinedSettings(payload: payload, expectedCount: index + 1) }
        let all = try quarantinedFiles(prefix: "settings.json.corrupt-")
        XCTAssertEqual(try Set(all.map { try Data(contentsOf: directory.appendingPathComponent($0)) }), Set(badSettings))

        try writeSparseFile(at: store.configurationURL, bytes: ConfigurationStore.maxConfigurationBytes + 1)
        _ = try assertQuarantinedConfig()
        try writeSparseFile(at: store.settingsURL, bytes: ConfigurationStore.maxSettingsBytes + 1)
        try assertQuarantinedSettings(expectedCount: 2) // FileQuarantine.maxRetainedBackups prunes the oldest backup

        try FileManager.default.createDirectory(at: store.declarationsDirectory, withIntermediateDirectories: true)
        try writeSparseFile(at: store.declarationsDirectory.appendingPathComponent("a-oversized.json"), bytes: ConfigurationStore.maxDeclarationBytes + 1)
        try writeDeclaration(sampleDeclaration(), named: "b-valid.json")
        let loadedDecls = store.loadDeclarations()
        XCTAssertEqual(loadedDecls.rejected.map(\.file), ["a-oversized.json"])
        XCTAssertEqual(loadedDecls.declarations.map(\.title), ["Valid"])

        let backupURL = directory.appendingPathComponent("oversized-backup.json")
        try writeSparseFile(at: backupURL, bytes: ConfigurationBackup.maxFileBytes + 1)
        assertBackupInvalid { try ConfigurationBackup.decoded(contentsOf: backupURL) }
    }

    func testInvalidDeclarationFileDoesNotPoisonSubsequentValidFile() throws {
        try writeDeclaration(sampleDeclaration(schemaVersion: 99, title: "Broken"), named: "a-invalid.json")
        try writeDeclaration(sampleDeclaration(), named: "b-valid.json")
        let firstLoad = store.loadDeclarations()
        XCTAssertEqual([firstLoad.rejected.map(\.file), firstLoad.declarations.map(\.title)], [["a-invalid.json"], ["Valid"]])
        XCTAssertEqual(firstLoad.declarations.first?.charts.map(\.id), ["tokens"])

        try writeDeclaration(sampleDeclaration(), named: "c-duplicate.json")
        let secondLoad = store.loadDeclarations()
        XCTAssertEqual(secondLoad.declarations.map(\.title), ["Valid"])
        XCTAssertEqual(secondLoad.rejected.map(\.file), ["a-invalid.json", "c-duplicate.json"])
    }

    func testBackupValidationAndUnknownFutureEnumFallback() throws {
        for url in [directory.appendingPathComponent("does-not-exist.json"), directory!] {
            assertBackupInvalid { try ConfigurationBackup.decoded(contentsOf: url) }
        }
        func backupData(_ version: Any) throws -> Data {
            try mutatingFactoryBackup { root in
                var settings = try XCTUnwrap(root["settings"] as? [String: Any])
                settings["schemaVersion"] = version
                root["settings"] = settings
            }
        }
        XCTAssertEqual(try ConfigurationBackup.decoded(from: backupData(1)).version, 1)
        for unsupported in [0, 2, 99, "2"] as [Any] { assertBackupInvalid { try ConfigurationBackup.decoded(from: backupData(unsupported)) } }

        var settingsJSON: [String: Any] = ["edgeStripEnabled": true, "otlpPort": 14_318]
        for enumField in [
            "language", "theme", "appearance", "chartStyle", "popupNavigationMode", "edgeStripEdge", "edgeStripDisplay",
            "dockSecondaryMetric", "dockIconStyle", "dockClickAction", "sampleInterval", "menuBarSpacing",
            "temperatureUnit", "spaceUnit", "bandwidthFormat",
        ] { settingsJSON[enumField] = "future_unknown_case" }
        try JSONSerialization.data(withJSONObject: settingsJSON).write(to: store.settingsURL)
        let loaded = store.loadSettings()
        XCTAssertTrue(try quarantinedFiles(prefix: "settings.json.corrupt-").isEmpty)
        let restored = try ConfigurationBackup.decoded(from: try mutatingFactoryBackup { $0["settings"] = settingsJSON }).settings
        let expected = UserSettings(edgeStripEnabled: true, otlpPort: 14_318)
        XCTAssertEqual([loaded, restored], [expected, expected])
    }

    func testSettingsJSONWritesExplicitSchemaVersionOneAndDecodesLegacyFiles() throws {
        try store.saveSettings(UserSettings(theme: .reef, otlpPort: 14_318))
        let settingsData = try Data(contentsOf: store.settingsURL)
        let settingsObject = try XCTUnwrap(JSONSerialization.jsonObject(with: settingsData) as? [String: Any])
        XCTAssertEqual(settingsObject["schemaVersion"] as? Int, UserSettings.currentSchemaVersion)
        XCTAssertEqual(store.loadSettings(), UserSettings(theme: .reef, otlpPort: 14_318))

        let backupData = try ConfigurationBackup(settings: UserSettings(theme: .orchid), configuration: .factory).encoded()
        let backupRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: backupData) as? [String: Any])
        let backupSettings = try XCTUnwrap(backupRoot["settings"] as? [String: Any])
        XCTAssertEqual(backupSettings["schemaVersion"] as? Int, UserSettings.currentSchemaVersion)

        // Legacy file without schemaVersion still decodes cleanly as v1.
        try writeSettings(#"{"theme":"orchid","otlpPort":14318}"#)
        let legacy = store.loadSettings()
        XCTAssertEqual(legacy.theme, .orchid)
        XCTAssertEqual(legacy.otlpPort, 14_318)
    }

    func testSymlinkFilesAreRejectedAndCreatedPathsUseRestrictivePermissions() throws {
        func mode(of url: URL) throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        }

        // 1. Created directories get 0700 and written JSON files (settings, configuration, backups) get 0600.
        let privateDir = directory.appendingPathComponent("private-stat3", isDirectory: true)
        let privateStore = ConfigurationStore(directory: privateDir)
        try privateStore.saveSettings(UserSettings(theme: .reef))
        try privateStore.saveConfiguration(.factory)
        let declDir = try privateStore.ensureDeclarationsDirectory()
        let backupURL = directory.appendingPathComponent("private-backup.json")
        try ConfigurationBackup(settings: UserSettings(theme: .reef), configuration: .factory).write(to: backupURL)

        XCTAssertEqual(try mode(of: privateDir), 0o700)
        XCTAssertEqual(try mode(of: declDir), 0o700)
        XCTAssertEqual(try mode(of: privateStore.settingsURL), 0o600)
        XCTAssertEqual(try mode(of: privateStore.configurationURL), 0o600)
        XCTAssertEqual(try mode(of: backupURL), 0o600)

        // 2. Symlinks are rejected cleanly (O_NOFOLLOW) without following or quarantining targets.
        let externalDir = try UITestSupport.tempDirectory(prefix: "stat3-symlink-targets", in: self)
        let targetSettings = externalDir.appendingPathComponent("settings.json")
        let targetConfig = externalDir.appendingPathComponent("configuration.json")
        let targetDecl = externalDir.appendingPathComponent("decl.json")
        let targetBackup = externalDir.appendingPathComponent("backup.json")

        let externalStore = ConfigurationStore(directory: externalDir)
        try externalStore.saveSettings(UserSettings(theme: .orchid))
        var customConfig = Configuration.factory
        customConfig.setLayout(SurfaceLayout(surface: .dock, cards: []))
        try externalStore.saveConfiguration(customConfig)
        try JSONEncoder().encode(sampleDeclaration()).write(to: targetDecl)
        try ConfigurationBackup(settings: UserSettings(theme: .orchid), configuration: customConfig).write(to: targetBackup)

        let symlinkStore = ConfigurationStore(directory: try UITestSupport.tempDirectory(prefix: "stat3-symlinks", in: self))
        try FileManager.default.createDirectory(at: symlinkStore.declarationsDirectory, withIntermediateDirectories: true)
        let linkedDecl = symlinkStore.declarationsDirectory.appendingPathComponent("linked.json")
        let linkedBackup = symlinkStore.directory.appendingPathComponent("linked-backup.json")
        for (link, target) in [
            (symlinkStore.settingsURL, targetSettings),
            (symlinkStore.configurationURL, targetConfig),
            (linkedDecl, targetDecl),
            (linkedBackup, targetBackup),
        ] {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        }

        XCTAssertEqual(symlinkStore.loadSettings(), .factory, "symlinked settings.json must be rejected")
        XCTAssertEqual(symlinkStore.loadConfiguration().layout(for: .dock)?.cards.count, Configuration.factory.layout(for: .dock)?.cards.count,
                       "symlinked configuration.json must be rejected")
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetSettings.path) && FileManager.default.fileExists(atPath: targetConfig.path))
        let declLoad = symlinkStore.loadDeclarations()
        XCTAssertTrue(declLoad.declarations.isEmpty && declLoad.rejected.map(\.file) == ["linked.json"])
        assertBackupInvalid { try ConfigurationBackup.decoded(contentsOf: linkedBackup) }
    }
}

@MainActor
final class ConfigurationSessionTests: XCTestCase {
    func testConfigurationSessionRecordsAndClearsLastSaveErrorOnWriteFailureAndRecovery() throws {
        let directory = try UITestSupport.tempDirectory(prefix: "stat3-session-save-error", in: self)
        let store = ConfigurationStore(directory: directory)
        let session = ConfigurationSession(files: store)
        XCTAssertNil(session.lastSaveError)

        // Block atomic write to settings.json by placing a non-empty directory at settingsURL.
        try FileManager.default.createDirectory(at: store.settingsURL, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: store.settingsURL.appendingPathComponent("sentinel"))
        session.updateSettings { $0.theme = .orchid }
        XCTAssertNotNil(session.lastSaveError, "failed settings save must surface lastSaveError instead of swallowing it")

        // Removing the obstruction allows subsequent saves to succeed and clear lastSaveError.
        try FileManager.default.removeItem(at: store.settingsURL)
        session.updateSettings { $0.theme = .reef }
        XCTAssertNil(session.lastSaveError)
        XCTAssertEqual(store.loadSettings().theme, .reef)

        // Same behavior for configuration.json save failures and recovery.
        try FileManager.default.createDirectory(at: store.configurationURL, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: store.configurationURL.appendingPathComponent("sentinel"))
        session.setLayout(SurfaceLayout(surface: .dock, cards: []))
        XCTAssertNotNil(session.lastSaveError)

        try FileManager.default.removeItem(at: store.configurationURL)
        session.setLayout(SurfaceLayout(surface: .dock, cards: []))
        XCTAssertNil(session.lastSaveError)
    }
    func testHistoryDatabaseSizeIncludesWALAndSHMSidecars() throws {
        let directory = try UITestSupport.tempDirectory(prefix: "stat3-session-size", in: self)
        let session = ConfigurationSession(files: ConfigurationStore(directory: directory))
        XCTAssertNil(session.historyDatabaseSize, "missing database reports nil")
        try Data(repeating: 0xAA, count: 120).write(to: URL(fileURLWithPath: session.historyDatabasePath))
        XCTAssertEqual(session.historyDatabaseSize, 120)
        for (suffix, byte, count) in [("-wal", UInt8(0xBB), 250), ("-shm", 0xCC, 64)] {
            try Data(repeating: byte, count: count).write(to: URL(fileURLWithPath: session.historyDatabasePath + suffix))
        }
        XCTAssertEqual(session.historyDatabaseSize, 434, "historyDatabaseSize sums main sqlite file plus -wal and -shm sidecars")
    }
}
