import XCTest
@testable import Stat3Store

final class FileQuarantineTests: XCTestCase {
    func testQuarantinesSingleFileAndSidecarsWithTimestamp() throws {
        let dir = try StoreTestSupport.tempDirectory("stat3-quarantine", in: self)
        let file = dir.appendingPathComponent("metrics.sqlite")
        let wal = URL(fileURLWithPath: file.path + "-wal")
        try Data("main".utf8).write(to: file)
        try Data("wal".utf8).write(to: wal)

        let quarantined = try FileQuarantine.quarantine(
            at: file, sidecarSuffixes: ["-wal", "-shm"], now: StoreTestSupport.date(1_700_000_123)
        )

        XCTAssertEqual(quarantined.path, "\(file.path).corrupt-1700000123")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wal.path))
        XCTAssertEqual(try Data(contentsOf: quarantined), Data("main".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: quarantined.path + "-wal")), Data("wal".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantined.path + "-shm"))
    }

    func testCollisionAtSameTimestampDisambiguatesWithUUIDSuffix() throws {
        let dir = try StoreTestSupport.tempDirectory("stat3-quarantine", in: self)
        let file = dir.appendingPathComponent("settings.json")
        let fixedDate = StoreTestSupport.date(1_700_000_500)

        try Data("first".utf8).write(to: file)
        let first = try FileQuarantine.quarantine(at: file, now: fixedDate)
        XCTAssertEqual(first.path, "\(file.path).corrupt-1700000500")

        try Data("second".utf8).write(to: file)
        let second = try FileQuarantine.quarantine(at: file, now: fixedDate)
        XCTAssertNotEqual(second, first)
        XCTAssertTrue(second.path.hasPrefix("\(file.path).corrupt-1700000500-"))
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))
    }

    func testQuarantineClampsNonFiniteAndOutOfRangeDatesSafely() throws {
        let dir = try StoreTestSupport.tempDirectory("stat3-quarantine-edge", in: self)
        let cases: [(String, Double, String)] = [
            ("nan.sqlite", .nan, "0"),
            ("inf.sqlite", .infinity, "\(Int.max)"),
            ("ninf.sqlite", -.infinity, "\(Int.min)"),
            ("huge.sqlite", 1e30, "\(Int.max)"),
            ("nhuge.sqlite", -1e30, "\(Int.min)"),
        ]
        for (name, epoch, expectedStamp) in cases {
            let file = dir.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            let quarantined = try FileQuarantine.quarantine(at: file, now: Date(timeIntervalSince1970: epoch))
            XCTAssertEqual(quarantined.path, "\(file.path).corrupt-\(expectedStamp)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try Data(contentsOf: quarantined), Data(name.utf8))
        }
    }

    func testQuarantinePrunesOlderBackupsAndSidecarsToAtMostTwoAndRejectsSymlinks() throws {
        let dir = try StoreTestSupport.tempDirectory("stat3-quarantine-cap", in: self)
        let file = dir.appendingPathComponent("metrics.sqlite")
        let sidecars = ["-wal", "-shm"]

        var quarantined: [URL] = []
        for index in 0..<4 {
            try Data("main-\(index)".utf8).write(to: file)
            try Data("wal-\(index)".utf8).write(to: URL(fileURLWithPath: file.path + "-wal"))
            try Data("shm-\(index)".utf8).write(to: URL(fileURLWithPath: file.path + "-shm"))
            let moved = try FileQuarantine.quarantine(
                at: file, sidecarSuffixes: sidecars, now: StoreTestSupport.date(1_700_000_100 + Double(index * 10))
            )
            quarantined.append(moved)
        }

        // Only the latest 2 backups (index 2 and 3) and their sidecars remain on disk.
        for index in 0..<2 {
            for suffix in ["", "-wal", "-shm"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: quarantined[index].path + suffix),
                               "backup \(index)\(suffix) should have been pruned")
            }
        }
        for index in 2..<4 {
            for suffix in ["", "-wal", "-shm"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: quarantined[index].path + suffix),
                              "backup \(index)\(suffix) should be retained")
            }
        }

        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("metrics.sqlite.corrupt-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        XCTAssertEqual(remaining.count, FileQuarantine.maxRetainedBackups)

        // Symlink paths must be rejected before quarantining.
        let target = dir.appendingPathComponent("real.sqlite")
        try Data("keep".utf8).write(to: target)
        let link = dir.appendingPathComponent("symlink.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try FileQuarantine.quarantine(at: link, sidecarSuffixes: sidecars)) { error in
            guard case StoreError.invalidData? = error as? StoreError else { return XCTFail("expected invalidData, got \(error)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }
}
