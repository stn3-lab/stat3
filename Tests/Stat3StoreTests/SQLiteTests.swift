import Darwin
import XCTest
@testable import Stat3Store

final class SQLiteTests: XCTestCase {
    private typealias S = StoreTestSupport
    private enum Boom: Error { case boom }

    private func memoryDB(_ schema: String? = nil) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(path: ":memory:")
        if let schema { try database.execute(schema) }
        return database
    }
    private func tempDB(_ prefix: String, schema: String? = nil) throws -> (SQLiteDatabase, URL) {
        let url = S.tempStoreURL(prefix, in: self), database = try SQLiteDatabase(path: url.path)
        if let schema { try database.execute(schema) }
        return (database, url)
    }
    private func pragmaInt(_ database: SQLiteDatabase, _ name: String) throws -> Int64 {
        try XCTUnwrap(database.queryOne("PRAGMA \(name);") { $0.int64(at: 0) })
    }

    func testStatementsBindAndReadValues() throws {
        let database = try memoryDB("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, value REAL)")
        let insert = try database.prepare("INSERT INTO t(name, value) VALUES(?, ?)")
        try insert.bind("cpu", at: 1)
        try insert.bind(1.5, at: 2)
        try insert.step()

        let select = try database.prepare("SELECT id, name, value FROM t")
        XCTAssertTrue(try select.step() && select.int64(at: 0) == 1 && select.text(at: 1) == "cpu" && select.double(at: 2) == 1.5 && !select.step())
    }

    func testNullsRoundTrip() throws {
        let database = try memoryDB("CREATE TABLE t(value TEXT)")
        let insert = try database.prepare("INSERT INTO t(value) VALUES(?)")
        try insert.bindNull(at: 1)
        try insert.step()

        let select = try database.prepare("SELECT value FROM t")
        XCTAssertTrue(try select.step() && select.isNull(at: 0) && select.text(at: 0) == nil)
    }

    func testTransactionRollsBackOnError() throws {
        let database = try memoryDB("CREATE TABLE t(value INTEGER)")
        XCTAssertThrowsError(try database.transaction {
            try database.prepare("INSERT INTO t(value) VALUES(1)").step()
            throw Boom.boom
        })
        XCTAssertEqual(try database.queryOne("SELECT COUNT(*) FROM t") { $0.int64(at: 0) }, 0)
    }

    func testClosedDatabaseRejectsWork() throws {
        let database = try memoryDB()
        database.close()
        XCTAssertThrowsError(try database.prepare("SELECT 1"))
    }

    func testInvalidSQLIsReported() throws { XCTAssertThrowsError(try memoryDB().execute("NOT SQL")) }

    func testCachedStatementsAreReusedAndFinalizedOnClose() throws {
        let database = try memoryDB("CREATE TABLE t(name TEXT, value REAL)")
        let insertSQL = "INSERT INTO t(name, value) VALUES(?, ?)", selectSQL = "SELECT COUNT(*) FROM t", preparesBefore = database.prepareCount
        for index in 0..<5 {
            try database.withCachedStatement(insertSQL) {
                try $0.bind("s-\(index)", at: 1)
                try $0.bind(Double(index), at: 2)
                try $0.step()
            }
        }
        XCTAssertEqual([database.prepareCount, database.cachedStatementCount], [preparesBefore + 1, 1])
        let count = try database.withCachedStatement(selectSQL) { s -> Int64 in
            XCTAssertTrue(try s.step())
            return s.int64(at: 0)
        }
        XCTAssertEqual([Int(count), database.cachedStatementCount], [5, 2])
        database.close()
        XCTAssertEqual(database.cachedStatementCount, 0)
        XCTAssertThrowsError(try database.withCachedStatement(selectSQL) { _ in })
    }

    func testWALBoundsPragmasAreConfiguredOnOpen() throws {
        let (database, _) = try tempDB("sqlite-wal-bounds")
        defer { database.close() }
        XCTAssertEqual(SQLiteDatabase.defaultMaxPageCount, 65_536)
        XCTAssertEqual(try database.queryOne("PRAGMA journal_mode;") { $0.string(at: 0).lowercased() }, "wal")
        for (pragma, expected) in [
            ("synchronous", Int64(1)),
            ("auto_vacuum", SQLiteDatabase.incrementalAutoVacuumMode),
            ("cache_size", SQLiteDatabase.defaultCacheSizeKiB),
            ("wal_autocheckpoint", SQLiteDatabase.defaultWALAutoCheckpointPages),
            ("journal_size_limit", SQLiteDatabase.defaultJournalSizeLimitBytes),
            ("max_page_count", SQLiteDatabase.defaultMaxPageCount),
        ] {
            XCTAssertEqual(try pragmaInt(database, pragma), expected, pragma)
        }
    }

    func testIncrementalVacuumAndOptimizeReclaimFreelistPagesAndTransitionLegacyDB() throws {
        let (database, _) = try tempDB("sqlite-inc-vacuum", schema: "CREATE TABLE t(id INTEGER PRIMARY KEY, payload TEXT)")
        defer { database.close() }
        XCTAssertTrue(try database.optimize(mask: SQLiteDatabase.openOptimizeMask))
        let payload = String(repeating: "a", count: 2_000)
        try database.transaction { for _ in 0..<250 { try database.executeCached("INSERT INTO t(payload) VALUES(?)", payload) } }
        let pagesBeforeDelete = try pragmaInt(database, "page_count")
        try database.execute("DELETE FROM t")
        let freelistBefore = try pragmaInt(database, "freelist_count")
        XCTAssertGreaterThan(freelistBefore, 0)

        XCTAssertTrue(try database.incrementalVacuum(pages: 256))
        XCTAssertLessThan(try pragmaInt(database, "freelist_count"), freelistBefore)
        XCTAssertLessThan(try pragmaInt(database, "page_count"), pagesBeforeDelete)
        XCTAssertTrue(try database.optimize())
        XCTAssertEqual(database.optimizeCount, 2)

        try database.execute("PRAGMA auto_vacuum=NONE; VACUUM;")
        XCTAssertEqual(try pragmaInt(database, "auto_vacuum"), 0)
        XCTAssertTrue(try database.vacuumIfUncontended())
        XCTAssertEqual(try pragmaInt(database, "auto_vacuum"), 2)
    }

    func testCheckpointTruncateHandlesConcurrentReaderSnapshotAndTruncatesAfterRelease() throws {
        let (writer, url) = try tempDB("sqlite-wal-reader", schema: "CREATE TABLE t(id INTEGER PRIMARY KEY, payload TEXT); INSERT INTO t(payload) VALUES('seed');")
        defer { writer.close() }
        writer.setBusyTimeout(milliseconds: 50)
        let (reader, initialCount) = try S.openReaderSnapshot(at: url, query: "SELECT COUNT(*) FROM t")
        defer { reader.close() }
        XCTAssertEqual(initialCount, 1)

        let payload = String(repeating: "x", count: 256)
        try writer.transaction { for _ in 0..<100 { try writer.executeCached("INSERT INTO t(payload) VALUES(?)", payload) } }
        XCTAssertGreaterThan(S.walBytes(for: url), 0)

        let blocked = writer.checkpointTruncate()
        XCTAssertTrue(blocked.busy && !blocked.isTruncated && blocked.logFrames > 0)
        XCTAssertGreaterThan(S.walBytes(for: url), 0)

        try S.closeReader(reader)
        let truncated = writer.checkpointTruncate()
        XCTAssertTrue(!truncated.busy && truncated.isComplete && truncated.isTruncated)
        XCTAssertEqual([Int64(truncated.logFrames), Int64(truncated.checkpointedFrames), S.walBytes(for: url)], [0, 0, 0])
    }

    func testEnsureIncrementalAutoVacuumUpgradesOnceAndDefersWhenContended() throws {
        let (writer, url) = try tempDB(
            "sqlite-auto-vacuum-upgrade",
            schema: "CREATE TABLE t(id INTEGER PRIMARY KEY, payload TEXT); INSERT INTO t(payload) VALUES('seed'); PRAGMA auto_vacuum=NONE; VACUUM;"
        )
        defer { writer.close() }
        XCTAssertEqual(writer.autoVacuumMode, 0)

        let blocker = try SQLiteDatabase(path: url.path)
        defer { blocker.close() }
        try blocker.execute("BEGIN IMMEDIATE; INSERT INTO t(payload) VALUES('in-flight');")

        let start = Date()
        XCTAssertFalse(try writer.ensureIncrementalAutoVacuum(), "contended writer must defer VACUUM without throwing")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "bounded busy_timeout must not stall for 5s")
        XCTAssertEqual(writer.autoVacuumMode, 0)

        try S.closeReader(blocker)
        XCTAssertTrue(try writer.ensureIncrementalAutoVacuum())
        XCTAssertEqual(writer.autoVacuumMode, SQLiteDatabase.incrementalAutoVacuumMode)
        XCTAssertTrue(try writer.ensureIncrementalAutoVacuum(), "subsequent call is an immediate no-op")
    }

    func testWithStatementFinalizesStatementOnReturnAndError() throws {
        let database = try memoryDB("CREATE TABLE t(value INTEGER)")
        var returnedStatement: SQLiteStatement?, failedStatement: SQLiteStatement?
        let count = try database.withStatement("SELECT COUNT(*) FROM t") { statement -> Int64 in
            returnedStatement = statement
            XCTAssertTrue(try statement.step())
            return statement.int64(at: 0)
        }
        XCTAssertEqual(count, 0)
        XCTAssertThrowsError(try database.withStatement("SELECT COUNT(*) FROM t") {
            failedStatement = $0
            throw Boom.boom
        })
        for stmt in [returnedStatement, failedStatement] {
            XCTAssertThrowsError(try stmt?.step()) { XCTAssertEqual($0 as? StoreError, .closed) }
        }
    }

    func testCloseWithOutstandingPreparedStatementDefersTeardownSafely() throws {
        let (database, url) = try tempDB("sqlite-close-v2", schema: "CREATE TABLE t(value INTEGER); INSERT INTO t(value) VALUES(42);")
        var statement: SQLiteStatement? = try database.prepare("SELECT value FROM t")
        XCTAssertTrue(try XCTUnwrap(statement).step())
        XCTAssertEqual(statement?.int64(at: 0), 42)
        database.close()
        XCTAssertFalse(database.isOpen)
        statement?.finalize()
        statement = nil
        let reopened = try SQLiteDatabase(path: url.path)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.queryOne("SELECT value FROM t") { $0.int64(at: 0) }, 42)
    }

    func testSymlinkDatabaseAndSidecarPathsAreRejectedAndPermissionsAreRestricted() throws {
        func posixMode(_ path: String) throws -> mode_t {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0, "lstat failed for \(path)")
            return info.st_mode & 0o777
        }

        let dir = try S.tempDirectory("sqlite-security", in: self)

        // 1. Symlink DB path (pointing to existing file and dangling) and symlink -wal sidecar are rejected.
        let targetDB = dir.appendingPathComponent("real.sqlite")
        try Data("not-opened".utf8).write(to: targetDB)
        let dbLink = dir.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: dbLink, withDestinationURL: targetDB)
        XCTAssertThrowsError(try SQLiteDatabase(path: dbLink.path)) { error in
            guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData, got \(error)") }
        }
        XCTAssertThrowsError(try MetricStore(url: dbLink)) { error in
            guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData, got \(error)") }
        }

        let danglingLink = dir.appendingPathComponent("dangling.sqlite")
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: dir.appendingPathComponent("missing.sqlite").path)
        XCTAssertThrowsError(try MetricStore(url: danglingLink)) { error in
            guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData, got \(error)") }
        }

        let sidecarTarget = dir.appendingPathComponent("sidecar-target")
        try Data("x".utf8).write(to: sidecarTarget)
        for suffix in ["-wal", "-journal"] {
            let dbWithLink = dir.appendingPathComponent("sidecar\(suffix)-link.sqlite")
            try FileManager.default.createSymbolicLink(atPath: dbWithLink.path + suffix, withDestinationPath: sidecarTarget.path)
            XCTAssertThrowsError(try SQLiteDatabase(path: dbWithLink.path)) { error in
                guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData for \(suffix), got \(error)") }
            }
            XCTAssertThrowsError(try MetricStore(url: dbWithLink)) { error in
                guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData for \(suffix), got \(error)") }
            }
        }

        // 2. Newly created parent directory gets 0700 and DB + sidecar files get 0600.
        let nestedParent = dir.appendingPathComponent("private-store-dir", isDirectory: true)
        let dbURL = nestedParent.appendingPathComponent("metrics.sqlite")
        let store = try S.openStore(at: dbURL)
        defer { store.close() }
        let cpu = try S.cpuDescriptor()
        try S.writeOne(store, cpu, 0.5, at: 1_700_000_000)

        XCTAssertEqual(try posixMode(nestedParent.path), 0o700)
        XCTAssertEqual(try posixMode(dbURL.path), 0o600)
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: dbURL.path + suffix) {
            XCTAssertEqual(try posixMode(dbURL.path + suffix), 0o600, "sidecar \(suffix) must be 0600")
        }
    }
}
