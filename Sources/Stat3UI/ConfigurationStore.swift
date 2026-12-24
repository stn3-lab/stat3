import Foundation
import Stat3Model
import Stat3Store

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
        return probe.map { $0.schemaVersion == nil || $0.schemaVersion == UserSettings.currentSchemaVersion } == true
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
