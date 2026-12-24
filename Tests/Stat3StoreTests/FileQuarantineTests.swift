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
}
