import XCTest
import Stat3Model
import Stat3Store

/// A history window may only be offered when the store can really hold it:
/// drawing a shorter series under a longer label would be a
/// fake reading. The default policy covers all five windows; a smaller one greys out the ones it
/// cannot cover.
final class HistoryWindowAvailabilityTests: XCTestCase {
    func testTheDefaultPolicyCoversEveryWindow() {
        let policy = RetentionPolicy()
        for window in HistoryWindow.allCases {
            XCTAssertTrue(window.isAvailable(policy), "\(window.rawValue) should be offered")
        }
    }

    /// The one-hour view reads raw samples, so shrinking the raw window is what makes it
    /// unavailable; the day and week views read the minute and hour tables and stay available.
    func testAShorterRawWindowHidesOnlyTheRawWindows() {
        let policy = RetentionPolicy(rawWindow: 1_800)
        XCTAssertEqual(HistoryWindow.allCases.map { $0.isAvailable(policy) }, [true, true, false, true, true])
    }

    func testTheDayAndWeekWindowsFollowTheirOwnTables() {
        let noDay = RetentionPolicy(minuteWindow: 3_600), noWeek = RetentionPolicy(hourWindow: 86_400)
        XCTAssertEqual([HistoryWindow.day.isAvailable(noDay), HistoryWindow.week.isAvailable(noDay)], [false, true])
        XCTAssertEqual([HistoryWindow.day.isAvailable(noWeek), HistoryWindow.week.isAvailable(noWeek)], [true, false])
    }

    func testEachWindowReadsTheResolutionItsChartReads() {
        XCTAssertEqual(HistoryWindow.allCases.map(\.resolution), [.raw, .raw, .raw, .minute, .hour])
    }
}
