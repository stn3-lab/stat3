import Foundation
import Stat3Model
import Stat3Store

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

/// Owns the app's persisted layout, preferences, and once-installed declaration files across launches.
@MainActor
final class ConfigurationSession {
    let files: ConfigurationStore
    private(set) var configuration: Configuration, settings: UserSettings, declarationLoad: DeclarationLoad
    private(set) var lastSaveError: String?
    private(set) var hasUnpersistedSettings = false

    init(files: ConfigurationStore = ConfigurationStore()) {
        self.files = files
        let loadedConfiguration = files.loadConfiguration(), load = files.loadDeclarations()
        (self.settings, self.declarationLoad) = (files.loadSettings(), load)
        // A declaration is installed once; card origin prevents overwriting later user edits/removals.
        self.configuration = DeclaredChartInstaller.install(load.declarations, into: loadedConfiguration).configuration
        if configuration != loadedConfiguration { persistConfiguration() }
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
        _ = try? files.ensureDeclarationsDirectory()
        guard let outcome = try? LocalAIPreset.install(in: declarationsDirectory) else { return nil }
        let presetURL = declarationsDirectory.appendingPathComponent(LocalAIPreset.fileName)
        var status = stat()
        let isRegular = presetURL.withUnsafeFileSystemRepresentation { ptr in ptr.map { lstat($0, &status) == 0 } ?? false }
            && (status.st_mode & S_IFMT) == S_IFREG
        if isRegular { _ = try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: presetURL.path) }
        declarationLoad = files.loadDeclarations()
        let installed = DeclaredChartInstaller.install(declarationLoad.declarations, into: configuration)
        configuration = installed.configuration
        if !installed.installed.isEmpty { persistConfiguration() }
        return outcome
    }

    func updateConfiguration(_ mutate: (inout Configuration) -> Void) {
        mutate(&configuration)
        persistConfiguration()
    }
    func setConfiguration(_ configuration: Configuration) { updateConfiguration { $0 = configuration } }
    func setLayout(_ layout: SurfaceLayout) { updateConfiguration { $0.setLayout(layout) } }
    func updateSettings(_ mutate: (inout UserSettings) -> Void) {
        mutate(&settings)
        persistSettings()
    }
    func setSettings(_ settings: UserSettings, persist: Bool = true) {
        self.settings = settings
        if persist { persistSettings() } else { hasUnpersistedSettings = true }
    }
    @discardableResult
    func flushPendingSettingsIfNeeded() -> Bool {
        guard hasUnpersistedSettings else { return true }
        return persistSettings()
    }

    @discardableResult
    private func persistConfiguration() -> Bool {
        do {
            try files.saveConfiguration(configuration)
            lastSaveError = nil
            return true
        } catch {
            lastSaveError = String(describing: error)
            return false
        }
    }

    @discardableResult
    private func persistSettings() -> Bool {
        do {
            try files.saveSettings(settings)
            lastSaveError = nil
            hasUnpersistedSettings = false
            return true
        } catch {
            lastSaveError = String(describing: error)
            return false
        }
    }
}

/// Result reported by the diagnostics page after a Local AI preset install attempt.
enum LocalAIPresetStatus: Equatable, Sendable { case installed, alreadyInstalled, failed }
