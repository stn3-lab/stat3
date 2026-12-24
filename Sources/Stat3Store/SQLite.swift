import Foundation
import SQLite3
import Stat3Model

public enum StoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case closed, sqlite(String), corrupt(String), unsupportedSchema(Int)
    case unknownSource(SourceID), unknownResource(SourceID, ResourceID), missingDescriptor(MetricName)
    case unsupportedInstrument(Instrument), unsupportedShape(MetricShape), invalidData(String)

    public var description: String {
        switch self {
        case .closed: "the store is closed"
        case .sqlite(let message): "sqlite: \(message)"
        case .corrupt(let message): "corrupt sqlite database: \(message)"
        case .unsupportedSchema(let version): "unsupported store schema version \(version)"
        case .unknownSource(let source): "unknown source \(source.rawValue)"
        case .unknownResource(let source, let resource): "unknown resource \(resource.rawValue) in source \(source.rawValue)"
        case .missingDescriptor(let name): "no descriptor for metric \(name.rawValue)"
        case .unsupportedInstrument(let instrument): "the store cannot persist \(instrument.rawValue) metrics"
        case .unsupportedShape(let shape): "the v1 store cannot persist \(shape.rawValue) samples"
        case .invalidData(let message): "invalid stored data: \(message)"
        }
    }
}

struct CheckpointResult: Equatable, Sendable {
    let busy: Bool
    let logFrames, checkpointedFrames: Int

    var isComplete: Bool { !busy && logFrames >= 0 && checkpointedFrames == logFrames }
    var isTruncated: Bool { !busy && logFrames == 0 && checkpointedFrames == 0 }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Small wrapper around the system SQLite C API. Opened with `SQLITE_OPEN_NOMUTEX`;
/// callers must confine all access to a single serial queue.
final class SQLiteDatabase {
    static let defaultBusyTimeoutMs: Int32 = 5_000, nonBlockingBusyTimeoutMs: Int32 = 50
    static let defaultIncrementalVacuumPages = 256, incrementalAutoVacuumMode: Int64 = 2, openOptimizeMask = 0x10002
    static let defaultCacheSizeKiB: Int64 = -4_096, defaultWALAutoCheckpointPages: Int64 = 2_000
    static let defaultJournalSizeLimitBytes: Int64 = 8_388_608, defaultMaxPageCount: Int64 = 65_536

    private var handle: OpaquePointer?
    private var busyTimeoutMs: Int32 = SQLiteDatabase.defaultBusyTimeoutMs
    private var cachedStatements: [String: SQLiteStatement] = [:]
    private(set) var prepareCount = 0, optimizeCount = 0
    var vacuumOverride: (() throws -> Bool)?

    static func rejectSymlinkPath(_ path: String, sidecarSuffixes: [String] = ["-wal", "-shm", "-journal"]) throws {
        guard path != ":memory:" else { return }
        for candidate in [path] + sidecarSuffixes.map({ path + $0 }) {
            var info = stat()
            if lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
                throw StoreError.invalidData("refusing to open symlink database path: \(candidate)")
            }
        }
    }

    static func restrictFilePermissions(atPath path: String, sidecarSuffixes: [String] = ["-wal", "-shm", "-journal"]) {
        guard path != ":memory:" else { return }
        for candidate in [path] + sidecarSuffixes.map({ path + $0 }) {
            var info = stat()
            guard lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            _ = chmod(candidate, 0o600)
        }
    }

    init(path: String, readOnly: Bool = false) throws {
        try Self.rejectSymlinkPath(path)
        var database: OpaquePointer?
        let flags: Int32 = (readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)) | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &database, flags, nil)
        guard code == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "could not open \(path)"
            sqlite3_close_v2(database)
            throw Self.makeError(code: code, message: message)
        }
        handle = database
        sqlite3_busy_timeout(database, Self.defaultBusyTimeoutMs)
        do {
            if readOnly {
                try execute("""
                    PRAGMA query_only=ON; PRAGMA busy_timeout=\(Self.defaultBusyTimeoutMs);
                    PRAGMA temp_store=MEMORY; PRAGMA cache_size=\(Self.defaultCacheSizeKiB);
                    """)
            } else {
                try execute("""
                    PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
                    PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA cache_size=\(Self.defaultCacheSizeKiB);
                    PRAGMA wal_autocheckpoint=\(Self.defaultWALAutoCheckpointPages);
                    PRAGMA journal_size_limit=\(Self.defaultJournalSizeLimitBytes);
                    PRAGMA max_page_count=\(Self.defaultMaxPageCount);
                    """)
                Self.restrictFilePermissions(atPath: path)
            }
        } catch {
            close()
            throw error
        }
    }
    deinit { close() }
    func close() {
        clearStatementCache()
        guard let handle else { return }
        sqlite3_close_v2(handle)
        self.handle = nil
    }
    func clearStatementCache() {
        cachedStatements.values.forEach { $0.finalize() }
        cachedStatements.removeAll()
    }
    var isOpen: Bool { handle != nil }
    var cachedStatementCount: Int { cachedStatements.count }
    var changes: Int { handle.map { Int(sqlite3_changes($0)) } ?? 0 }
    var autoVacuumMode: Int64 { probeInt64("PRAGMA auto_vacuum;", default: -1) }

    /// Reads one integer column via an uncached statement without affecting `prepareCount`.
    func probeInt64(_ sql: String, default fallback: Int64 = 0) -> Int64 {
        guard let handle, let statement = try? SQLiteStatement(database: handle, sql: sql) else { return fallback }
        defer { statement.finalize() }
        return (try? statement.step() ? statement.int64(at: 0) : nil) ?? fallback
    }
    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw StoreError.closed }
        return handle
    }
    @discardableResult
    private func exec(_ sql: String, allowBusy: Bool) throws -> Bool {
        let handle = try requireHandle()
        var error: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &error)
        if code == SQLITE_OK { return true }
        let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
        sqlite3_free(error)
        if allowBusy, (code & 0xFF) == SQLITE_BUSY { return false }
        throw Self.makeError(code: code, message: message)
    }
    func execute(_ sql: String) throws { try exec(sql, allowBusy: false) }
    func vacuumIfUncontended() throws -> Bool { try vacuumOverride?() ?? exec("PRAGMA auto_vacuum=INCREMENTAL; VACUUM;", allowBusy: true) }
    func withBoundedBusyTimeout<T>(_ milliseconds: Int32 = SQLiteDatabase.nonBlockingBusyTimeoutMs, _ body: () throws -> T) rethrows -> T {
        let previous = busyTimeoutMs, bounded = min(previous, milliseconds)
        if bounded != previous { setBusyTimeout(milliseconds: bounded) }
        defer { if bounded != previous { setBusyTimeout(milliseconds: previous) } }
        return try body()
    }
    @discardableResult
    func ensureIncrementalAutoVacuum() throws -> Bool {
        guard autoVacuumMode != Self.incrementalAutoVacuumMode else { return true }
        clearStatementCache()
        return try withBoundedBusyTimeout { try vacuumIfUncontended() } && autoVacuumMode == Self.incrementalAutoVacuumMode
    }
    @discardableResult
    func incrementalVacuum(pages: Int = defaultIncrementalVacuumPages) throws -> Bool { try exec("PRAGMA incremental_vacuum(\(max(pages, 1)));", allowBusy: true) }
    @discardableResult
    func optimize(mask: Int? = nil) throws -> Bool {
        let ran = try exec(mask.map { "PRAGMA optimize=0x\(String($0, radix: 16));" } ?? "PRAGMA optimize;", allowBusy: true)
        if ran { optimizeCount += 1 }
        return ran
    }
    func prepare(_ sql: String) throws -> SQLiteStatement {
        let handle = try requireHandle()
        prepareCount += 1
        return try SQLiteStatement(database: handle, sql: sql)
    }
    func withCachedStatement<T>(_ sql: String, bindings: [any SQLiteBindable] = [], _ body: (SQLiteStatement) throws -> T) throws -> T {
        let statement = try cachedStatements[sql] ?? {
            let prepared = try prepare(sql)
            cachedStatements[sql] = prepared
            return prepared
        }()
        statement.reset()
        defer { statement.reset() }
        if !bindings.isEmpty { try statement.bind(bindings) }
        return try body(statement)
    }
    func queryOne<T>(_ sql: String, bindings: [any SQLiteBindable] = [], _ map: (SQLiteStatement) throws -> T) throws -> T? { try withCachedStatement(sql, bindings: bindings) { try $0.step() ? try map($0) : nil } }
    func exists(_ sql: String, _ bindings: any SQLiteBindable...) throws -> Bool { try withCachedStatement(sql, bindings: bindings) { try $0.step() } }
    func queryAll<T>(_ sql: String, bindings: [any SQLiteBindable] = [], _ map: (SQLiteStatement) throws -> T) throws -> [T] { try withCachedStatement(sql, bindings: bindings) { try $0.readAll(map) } }
    @discardableResult
    func executeCached(_ sql: String, _ bindings: any SQLiteBindable...) throws -> Int {
        try withCachedStatement(sql, bindings: bindings) {
            try $0.step()
            return changes
        }
    }
    func withStatement<T>(_ sql: String, _ body: (SQLiteStatement) throws -> T) throws -> T {
        let statement = try prepare(sql)
        defer { statement.finalize() }
        return try body(statement)
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }
    func setBusyTimeout(milliseconds: Int32) {
        busyTimeoutMs = milliseconds
        if let handle { sqlite3_busy_timeout(handle, milliseconds) }
    }
    @discardableResult func checkpointTruncate() -> CheckpointResult { checkpoint(truncate: true) }
    @discardableResult func checkpoint(truncate: Bool) -> CheckpointResult {
        guard let handle else { return CheckpointResult(busy: false, logFrames: -1, checkpointedFrames: -1) }
        var logFrames: Int32 = -1, checkpointedFrames: Int32 = -1
        let code = sqlite3_wal_checkpoint_v2(handle, nil, truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE, &logFrames, &checkpointedFrames)
        let ok = code == SQLITE_OK || (code & 0xFF) == SQLITE_BUSY
        return CheckpointResult(busy: ok && code != SQLITE_OK, logFrames: ok ? Int(logFrames) : -1, checkpointedFrames: ok ? Int(checkpointedFrames) : -1)
    }
    static func makeError(code: Int32, message: String) -> StoreError {
        let primary = code & 0xFF
        return (primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB) ? .corrupt(message) : .sqlite(message)
    }
    static func error(for database: OpaquePointer, code: Int32) -> StoreError { makeError(code: code, message: String(cString: sqlite3_errmsg(database))) }
}

protocol SQLiteBindable { func bind(handle: OpaquePointer, at index: Int32) -> Int32 }
extension String: SQLiteBindable { func bind(handle: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_text(handle, index, self, -1, sqliteTransient) } }
extension Int64: SQLiteBindable { func bind(handle: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_int64(handle, index, self) } }
extension Double: SQLiteBindable { func bind(handle: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_double(handle, index, self) } }
extension Optional: SQLiteBindable where Wrapped: SQLiteBindable {
    func bind(handle: OpaquePointer, at index: Int32) -> Int32 { map { $0.bind(handle: handle, at: index) } ?? sqlite3_bind_null(handle, index) }
}

final class SQLiteStatement {
    private let database: OpaquePointer
    private var handle: OpaquePointer?

    init(database: OpaquePointer, sql: String) throws {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw SQLiteDatabase.error(for: database, code: code)
        }
        (self.database, self.handle) = (database, statement)
    }

    deinit { finalize() }
    func finalize() {
        guard let handle else { return }
        sqlite3_finalize(handle)
        self.handle = nil
    }
    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw StoreError.closed }
        return handle
    }
    private func check(_ code: Int32) throws { guard code == SQLITE_OK else { throw SQLiteDatabase.error(for: database, code: code) } }
    func bind(_ value: any SQLiteBindable, at index: Int32) throws { try check(value.bind(handle: try requireHandle(), at: index)) }
    func bindNull(at index: Int32) throws { try check(sqlite3_bind_null(try requireHandle(), index)) }
    func bind(_ values: [any SQLiteBindable]) throws {
        let handle = try requireHandle()
        for (offset, value) in values.enumerated() { try check(value.bind(handle: handle, at: Int32(offset + 1))) }
    }
    @discardableResult
    func step() throws -> Bool {
        switch sqlite3_step(try requireHandle()) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let code: throw SQLiteDatabase.error(for: database, code: code)
        }
    }
    func readAll<T>(_ map: (SQLiteStatement) throws -> T) throws -> [T] {
        var rows: [T] = []
        while try step() { rows.append(try map(self)) }
        return rows
    }
    func reset() {
        guard let handle else { return }
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }
    func text(at index: Int32) -> String? {
        guard let handle, sqlite3_column_type(handle, index) != SQLITE_NULL,
              let text = sqlite3_column_text(handle, index) else { return nil }
        return String(cString: text)
    }
    func string(at index: Int32) -> String { text(at: index) ?? "" }
    func int64(at index: Int32) -> Int64 { handle.map { sqlite3_column_int64($0, index) } ?? 0 }
    func double(at index: Int32) -> Double { handle.map { sqlite3_column_double($0, index) } ?? 0 }
    func isNull(at index: Int32) -> Bool { handle.map { sqlite3_column_type($0, index) == SQLITE_NULL } ?? true }
    func optionalDouble(at index: Int32) -> Double? { isNull(at: index) ? nil : double(at: index) }
}
