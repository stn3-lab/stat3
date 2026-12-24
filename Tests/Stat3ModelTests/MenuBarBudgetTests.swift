import XCTest
@testable import Stat3Model

final class MenuBarBudgetTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()
    private let third = UUID()

    private func cell(
        _ id: UUID, priority: MenuBarPriority = .p2, full: Double,
        compact: Double? = nil, abbreviated: Double? = nil, iconOnly: Double? = nil
    ) -> MenuBarBudget.Cell {
        MenuBarBudget.Cell(id: id, priority: priority, widths: [
            .full: full, .compact: compact ?? full * 0.8,
            .abbreviated: abbreviated ?? full * 0.55, .iconOnly: iconOnly ?? full * 0.4, .hidden: 0,
        ])
    }

    private func cells(
        _ widths: Double..., compact: Double = 30, abbreviated: Double = 20, iconOnly: Double = 16
    ) -> [MenuBarBudget.Cell] {
        zip([first, second, third], widths).enumerated().map { index, pair in
            cell(pair.0, priority: MenuBarPriority.at(position: index), full: pair.1,
                 compact: compact, abbreviated: abbreviated, iconOnly: iconOnly)
        }
    }

    private func plan(_ cells: [MenuBarBudget.Cell], available: Double?) -> [UUID: MenuBarPresentation] {
        MenuBarBudget.plan(cells, gap: 6, available: available)
    }

    func testAnItemThatFitsKeepsEveryCellFull() {
        let plan = plan(cells(40, 40, 40), available: 132)
        XCTAssertEqual(Set(plan.values), [.full])
        XCTAssertEqual(plan.count, 3)
    }

    func testTheLowestPriorityCellWalksTheLadderBeforeItDisappears() {
        let plan = plan(cells(40, 40, 40), available: 100)
        XCTAssertEqual([plan[first], plan[second], plan[third]], [.full, .full, .hidden])
    }

    func testTheFirstCellStopsAtIconOnlyAndNeverDisappears() {
        XCTAssertEqual(plan([cell(first, priority: .p0, full: 120)], available: 10)[first], .iconOnly)
    }

    func testAnUnmeasuredWidthKeepsEveryCellFull() {
        XCTAssertEqual(Set(plan(cells(40, 40, 40), available: nil).values), [.full])
    }

    func testTheGapBetweenCellsIsPartOfTheBudget() {
        XCTAssertEqual(plan(cells(20, 20, 20, compact: 15, abbreviated: 12, iconOnly: 10), available: 71)[third], .compact)
    }

    /// `value` draws the same text at full and compact; degrading must skip straight to the
    /// abbreviated step instead of spending a round on a step that saves nothing.
    func testAStepThatDoesNotSaveWidthIsSkipped() {
        let equal = cell(third, full: 30, compact: 30, abbreviated: 20, iconOnly: 16)
        XCTAssertEqual(MenuBarBudget.nextStep(equal, from: .full), .abbreviated)
    }

    func testAnIconOnlyStepWiderThanTheTextDoesNotCountAsProgress() {
        let wider = cell(third, full: 30, compact: 30, abbreviated: 14, iconOnly: 16)
        XCTAssertEqual(MenuBarBudget.nextStep(wider, from: .abbreviated), .hidden)
    }

    func testACellClimbsBackOnlyWithFortyPointsOfRealRoom() {
        let cells = cells(40, 40)
        let degraded = plan(cells, available: 80)
        XCTAssertEqual(degraded[second], .compact)

        // The two full cells need 86pt including the gap. 95pt leaves 9pt spare — not enough.
        XCTAssertFalse(MenuBarBudget.canUpgrade(cells, current: degraded, available: 95))
        XCTAssertTrue(MenuBarBudget.canUpgrade(cells, current: degraded, available: 130))
    }

    func testTheStabilizerAdoptsTheFirstPlanImmediatelyAndDebouncesChanges() {
        let cells = cells(40, 40, 40)
        var stabilizer = MenuBarStabilizer()
        let full = plan(cells, available: 1_000), tight = plan(cells, available: 100)
        XCTAssertEqual(stabilizer.settle(wanted: full, cells: cells, available: 1_000, now: 0), full)
        for (now, expected) in [(1.0, full), (1.29, full), (1.31, tight)] {
            XCTAssertEqual(stabilizer.settle(wanted: tight, cells: cells, available: 100, now: now), expected)
        }
    }

    func testTheStabilizerHoldsADegradedPlanUntilTheRoomIsReal() {
        let cells = cells(40, 40)
        var stabilizer = MenuBarStabilizer()
        let tight = plan(cells, available: 80), full = plan(cells, available: 1_000)
        _ = stabilizer.settle(wanted: tight, cells: cells, available: 80, now: 0)
        XCTAssertEqual(stabilizer.presentation(second), .compact)
        for (available, now, expected) in [(95.0, 1.0, tight), (95.0, 5.0, tight), (130.0, 6.0, tight), (130.0, 6.31, full)] {
            XCTAssertEqual(stabilizer.settle(wanted: full, cells: cells, available: available, now: now), expected)
        }
    }

    func testPriorityFollowsPositionLikeTheOldApp() {
        for (position, expected) in [(0, MenuBarPriority.p0), (1, .p1), (2, .p2), (9, .p2)] {
            XCTAssertEqual(MenuBarPriority.at(position: position), expected)
        }
        XCTAssertFalse(MenuBarPriority.p0.canHide)
        XCTAssertTrue(MenuBarPriority.p3.canHide)
    }

    // MARK: - Width reserve

    func testTheReserveStartsAtTheMeasuredWidth() {
        var reserve = MenuBarWidthReserve()
        XCTAssertEqual(reserve.reserve(key: "cpu|value|0", measured: 22, now: 0), 22)
        XCTAssertEqual(reserve.width(for: "cpu|value|0"), 22)
        XCTAssertNil(reserve.width(for: "gpu|value|0"))
    }

    func testNarrowerReadingsKeepTheWiderWidthUntilTheHoldExpires() {
        var reserve = MenuBarWidthReserve()
        _ = reserve.reserve(key: "cpu|value|0", measured: 22, now: 0)
        // 9% -> 10% takes the slot at once; narrower readings hold until `1 + hold`.
        for (measured, now, expected) in [
            (29.0, 1.0, 29.0), (22.0, 2.0, 29.0), (22.0, 9.5, 29.0), (22.0, 1 + MenuBarWidthReserve.hold, 22.0),
        ] {
            XCTAssertEqual(reserve.reserve(key: "cpu|value|0", measured: measured, now: now), expected)
        }
    }

    func testATransientSpikeDoesNotWidenTheCellForever() {
        var reserve = MenuBarWidthReserve()
        _ = reserve.reserve(key: "network|bandwidth|0", measured: 40, now: 0)
        _ = reserve.reserve(key: "network|bandwidth|0", measured: 92, now: 1)
        XCTAssertEqual(reserve.reserve(key: "network|bandwidth|0", measured: 40, now: 5), 92)
        XCTAssertEqual(reserve.reserve(key: "network|bandwidth|0", measured: 40, now: 1 + MenuBarWidthReserve.hold), 40)
    }

    func testReserveKeysDoNotLeakIntoEachOther() {
        var reserve = MenuBarWidthReserve()
        _ = reserve.reserve(key: "network|value|0", measured: 92, now: 0)
        XCTAssertEqual(reserve.reserve(key: "network|bandwidth|0", measured: 40, now: 0), 40)
        XCTAssertEqual(reserve.reserve(key: "cpu|value|0", measured: 22, now: 0), 22)
    }

    func testReserveEvictsStaleAndOverflowKeysToStayBounded() {
        var reserve = MenuBarWidthReserve()
        let total = MenuBarWidthReserve.maximumEntries + 64
        for index in 0..<total {
            _ = reserve.reserve(key: "otlp|metric.\(index)|0", measured: 40, now: Double(index) * 0.01)
        }
        XCTAssertLessThanOrEqual(reserve.count, MenuBarWidthReserve.maximumEntries)
        XCTAssertNil(reserve.width(for: "otlp|metric.0|0"), "oldest abandoned keys must be evicted")
        XCTAssertEqual(reserve.width(for: "otlp|metric.\(total - 1)|0"), 40)
    }

    func testPlanHandlesDuplicateCellIDsWithoutCrashing() {
        let duplicated = [
            cell(first, priority: .p0, full: 40, compact: 30, abbreviated: 20, iconOnly: 16),
            cell(first, priority: .p2, full: 40, compact: 30, abbreviated: 20, iconOnly: 16),
        ]

        XCTAssertEqual(MenuBarBudget.plan(duplicated, gap: 6, available: nil), [first: .full])
        XCTAssertEqual(MenuBarBudget.plan(duplicated, gap: 6, available: 0), [first: .iconOnly])

        let tight = MenuBarBudget.plan(duplicated, gap: 6, available: 50)
        XCTAssertEqual(tight.count, 1)
        XCTAssertNotNil(tight[first])
    }
}
