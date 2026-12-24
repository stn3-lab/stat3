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
    public func write(to url: URL) throws { try BoundedJSON.writeJSON(self, to: url, createDirectory: true) }
    public static func decoded(contentsOf url: URL) throws -> ConfigurationBackup {
        do { return try decoded(from: try BoundedJSON.readJSON(at: url, maxBytes: maxFileBytes)) }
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

    public static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var status = stat()
        let isDir = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { lstat($0, &status) == 0 } ?? false }
            && (status.st_mode & S_IFMT) == S_IFDIR
        if isDir {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    @discardableResult
    public func ensureDeclarationsDirectory() throws -> URL {
        try Self.ensurePrivateDirectory(directory)
        try Self.ensurePrivateDirectory(declarationsDirectory)
        return declarationsDirectory
    }

    /// Reads every `*.json` in `declarations/`. Any file with issues is rejected whole.
    public func loadDeclarations() -> DeclarationLoad {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: declarationsDirectory.path) else { return .empty }
        var load = DeclarationLoad(), seen: Set<String> = []
        func reject(_ file: String, _ message: String) {
            load.rejected.append(DeclarationRejection(file: file, issues: [DeclarationIssue(path: file, message: message)]))
        }
        for name in names.filter({ $0.hasSuffix(".json") }).sorted() {
            do {
                let data = try BoundedJSON.readJSON(at: declarationsDirectory.appendingPathComponent(name), maxBytes: Self.maxDeclarationBytes)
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
    public func saveConfiguration(_ configuration: Configuration) throws {
        try Self.ensurePrivateDirectory(directory)
        try BoundedJSON.writeJSON(configuration, to: configurationURL)
    }
    public func loadSettings() -> UserSettings { loadOrQuarantine(UserSettings.self, from: settingsURL, maxBytes: Self.maxSettingsBytes) { data, _ in BoundedJSON.supportsSettingsSchema(data) } ?? .factory }
    public func saveSettings(_ settings: UserSettings) throws {
        try Self.ensurePrivateDirectory(directory)
        try BoundedJSON.writeJSON(settings, to: settingsURL)
    }

    private func loadOrQuarantine<T: Decodable>(_ type: T.Type, from url: URL, maxBytes: Int, validate: (Data, T) -> Bool) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try BoundedJSON.readJSON(at: url, maxBytes: maxBytes)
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
    static func writeJSON(_ value: some Encodable, to url: URL, createDirectory: Bool = false) throws {
        let parent = url.deletingLastPathComponent()
        if createDirectory {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let data = try encode(value)
        let tempURL = parent.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.withUnsafeFileSystemRepresentation { ptr in
            ptr.map { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) } ?? -1
        }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var closed = false, succeeded = false
        defer {
            if !closed { _ = close(fd) }
            if !succeeded { _ = tempURL.withUnsafeFileSystemRepresentation { ptr in ptr.map { unlink($0) } } }
        }
        try writeAll(data, to: fd)
        guard fchmod(fd, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        closed = true
        guard close(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let renamed = tempURL.withUnsafeFileSystemRepresentation { src in
            url.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return rename(src, dst)
            }
        }
        guard renamed == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        succeeded = true
    }
    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard n > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                written += n
            }
        }
    }
    static func readJSON(at url: URL, maxBytes: Int) throws -> Data {
        let fd = url.withUnsafeFileSystemRepresentation { ptr in
            ptr.map { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw ReadError.unreadable }
        defer { _ = close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw ReadError.unreadable }
        var data = Data()
        if status.st_size > 0 { data.reserveCapacity(Int(min(status.st_size, Int64(maxBytes + 1)))) }
        var chunk = [UInt8](repeating: 0, count: min(max(maxBytes + 1, 1), 65_536))
        var eagainRetries = 0
        while data.count <= maxBytes {
            let count = min(chunk.count, maxBytes + 1 - data.count)
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return read(fd, base, count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN, eagainRetries < 16 {
                    eagainRetries += 1
                    continue
                }
                throw ReadError.unreadable
            }
            if n == 0 { return data }
            eagainRetries = 0
            data.append(contentsOf: chunk[0..<n])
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
