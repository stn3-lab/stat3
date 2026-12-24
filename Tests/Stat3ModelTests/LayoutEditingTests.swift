import XCTest
@testable import Stat3Model

final class LayoutEditingTests: XCTestCase {
    private typealias M = ModelTestSupport

    private func layout(_ names: [String]) -> SurfaceLayout {
        SurfaceLayout(
            surface: .popup,
            cards: names.map { M.chartCard(.value, [.local(MetricName(rawValue: $0))]) }
        )
    }

    private func preset(_ id: String, file: StaticString = #filePath, line: UInt = #line) throws -> CardPreset {
        try XCTUnwrap(CardLibrary.presets.first { $0.id == id }, file: file, line: line)
    }

    private func names(_ layout: SurfaceLayout) -> [String] {
        layout.cards.compactMap { $0.primaryChart?.metrics.first?.name.rawValue }
    }

    func testMovingReorderingRemovingAndAddingSlotsKeepsLayoutValid() {
        XCTAssertEqual(names(layout(["a", "b", "c", "d"]).movingCard(from: 0, to: 3)), ["b", "c", "a", "d"])
        XCTAssertEqual(names(layout(["a", "b", "c", "d"]).movingCard(from: 3, to: 1)), ["a", "d", "b", "c"])
        let three = layout(["a", "b", "c"]), appended = three.movingCard(from: 0, to: 3)
        XCTAssertTrue(names(appended) == ["b", "c", "a"] && Set(appended.cards.map(\.id)) == Set(three.cards.map(\.id)) && appended.isValid)
        let two = layout(["a", "b"])
        for (from, to) in [(-1, 0), (2, 0), (0, 3)] { XCTAssertEqual(two.movingCard(from: from, to: to), two) }

        let four = layout(["a", "b", "c", "d"]), reorderedIDs = [2, 0, 3, 1].map { four.cards[$0].id }
        let reordered = four.reordered(by: reorderedIDs)
        XCTAssertTrue(reordered.map(names) == ["c", "a", "d", "b"] && Set(reordered?.cards.map(\.id) ?? []) == Set(four.cards.map(\.id)) && reordered?.isValid == true)
        let ids = three.cards.map(\.id)
        for bad in [[ids[0], ids[1]], ids + [ids[0]], [ids[0], ids[1], UUID()], [ids[0], ids[0], ids[1]]] { XCTAssertNil(three.reordered(by: bad)) }
        XCTAssertEqual(three.reordered(by: ids)?.cards, three.cards)

        let duplicateID = UUID()
        let corrupted = SurfaceLayout(surface: .popup, cards: [
            Card(id: duplicateID, title: .literal("First"), layout: .chart(M.binding(.value, [BuiltinMetrics.cpuUtilization.ref()]))),
            Card(id: duplicateID, title: .literal("Second"), layout: .chart(M.binding(.value, [BuiltinMetrics.memoryUtilization.ref()]))),
        ])
        XCTAssertTrue(corrupted.reordered(by: [duplicateID, duplicateID]) == nil && corrupted.reordered(by: [duplicateID]) == nil)

        let removed = three.removingCard(at: 1), added = removed.addingCard(M.singleCard(BuiltinMetrics.cpuUtilization, chart: .ring))
        XCTAssertTrue(names(removed) == ["a", "c"] && removed.isValid && added.cards.count == 3 && added.isValid && added.removingCard(at: 9) == added)
    }

    func testThePopupLibraryOffersEveryMigratedBuiltInCard() {
        let ids = Set(CardLibrary.presets(for: .popup).map(\.id))
        XCTAssertEqual(ids, [
            "cpu.card", "gpu.card", "power.card", "memory.card", "disk.card",
            "network.card", "temperature.card",
        ])

        for preset in CardLibrary.presets {
            let card = preset.card()
            XCTAssertEqual(card.layout, preset.layout)
            XCTAssertEqual(card.placements, [.popup, .panel])
            XCTAssertTrue(card.issues(on: .popup).isEmpty, "\(preset.id): \(card.issues(on: .popup))")
        }
    }

    func testAddingACardPresetPersistsTheLayoutTree() throws {
        let preset = try preset("cpu.card")
        let card = preset.card()
        let layout = SurfaceLayout(surface: .popup).addingCard(card)
        XCTAssertEqual(layout.cards.map(\.layout), [preset.layout])

        let decoded = try M.roundTrip(Configuration(layouts: [layout]))
        let restored = try XCTUnwrap(decoded.layout(for: .popup)?.cards.first)
        XCTAssertEqual(restored.id, card.id)
        XCTAssertEqual(try M.canonicalJSON(restored.layout), try M.canonicalJSON(preset.layout))

        XCTAssertNotEqual(preset.card().id, card.id, "each add needs its own position id")
    }

    func testInsertingACardLandsAtTheDropRow() throws {
        let preset = try preset("disk.card")
        let original = layout(["a", "b", "c"]).addingCard(CardLibrary.presets[0].card())
        let inserted = original.insertingCard(preset.card(), at: 1)
        XCTAssertEqual(inserted.cards.count, original.cards.count + 1)
        XCTAssertEqual(inserted.cards[1].layout, preset.layout)
        XCTAssertEqual(inserted.cards[0].layout, original.cards[0].layout)
        XCTAssertEqual(inserted.cards[2].layout, original.cards[1].layout)

        XCTAssertEqual(original.insertingCard(preset.card(), at: -5).cards.count, original.cards.count + 1)
        XCTAssertEqual(original.insertingCard(preset.card(), at: 99).cards.last?.layout, preset.layout)
    }

    func testMenuBarEditsPreserveModesAndOptionsAndPruneRemovedCards() throws {
        let first = M.singleCard(BuiltinMetrics.cpuUtilization)
        let second = M.singleCard(BuiltinMetrics.memoryUtilization)
        let third = M.singleCard(BuiltinMetrics.gpuUtilization)
        let firstOptions = MenuBarOptions(sensor: "Tp01")
        let secondOptions = MenuBarOptions(volume: "/")

        var original = SurfaceLayout(surface: .menuBar, cards: [first, second])
        original.setMenuBarMode(.cores, for: first.id)
        original.setMenuBarOptions(firstOptions, for: first.id)
        original.setMenuBarMode(.pie, for: second.id)
        original.setMenuBarOptions(secondOptions, for: second.id)

        for edited in [
            try XCTUnwrap(original.reordered(by: [second.id, first.id])),
            original.movingCard(from: 0, to: 2),
            original.addingCard(third),
            original.insertingCard(third, at: 1),
        ] {
            XCTAssertEqual(edited.menuBarModes, original.menuBarModes)
            XCTAssertEqual(edited.menuBarOptions, original.menuBarOptions)
        }

        let removed = original.removingCard(at: 0)
        XCTAssertNil(removed.menuBarMode(for: first.id))
        XCTAssertNil(removed.menuBarOptions(for: first.id))
        XCTAssertEqual(removed.menuBarMode(for: second.id), .pie)
        XCTAssertEqual(removed.menuBarOptions(for: second.id), secondOptions)
    }
}

final class SurfaceTransferTests: XCTestCase {
    private func card(chart: ChartKind) -> Card {
        ModelTestSupport.singleCard(BuiltinMetrics.cpuUtilization, chart: chart)
    }

    func testMovingBetweenSurfacesPreservesBindingAndAppends() throws {
        let ring = card(chart: .ring), other = card(chart: .value)
        let moved = try XCTUnwrap(SurfaceTransfer.moving(
            slot: ring.id,
            from: SurfaceLayout(surface: .popup, cards: [other, ring]),
            to: SurfaceLayout(surface: .menuBar, cards: [])
        ))
        XCTAssertEqual(moved.source.cards.map(\.id), [other.id])
        XCTAssertEqual(moved.destination.cards.map(\.id), [ring.id])
        XCTAssertEqual(moved.destination.cards.first?.primaryChart, ring.primaryChart, "the binding — chart and data — survives the move")

        let existing = card(chart: .sparkline)
        let appended = try XCTUnwrap(SurfaceTransfer.moving(
            slot: ring.id,
            from: SurfaceLayout(surface: .popup, cards: [ring]),
            to: SurfaceLayout(surface: .menuBar, cards: [existing])
        ))
        XCTAssertEqual(appended.destination.cards.map(\.id), [existing.id, ring.id])
    }

    func testDestinationsComeFromCapabilitiesAndInvalidMovesAreRefused() {
        let ring = card(chart: .ring), line = card(chart: .line)
        XCTAssertEqual(SurfaceTransfer.destinations(for: ring), [.menuBar, .edgeStrip])
        XCTAssertEqual(SurfaceTransfer.destinations(for: card(chart: .sparkline)), [.menuBar])
        XCTAssertEqual(SurfaceTransfer.destinations(for: line), [])

        let popupLine = SurfaceLayout(surface: .popup, cards: [line])
        XCTAssertNil(SurfaceTransfer.moving(slot: line.id, from: popupLine, to: SurfaceLayout(surface: .menuBar, cards: [])))

        let popupRing = SurfaceLayout(surface: .popup, cards: [ring])
        XCTAssertNil(SurfaceTransfer.moving(slot: UUID(), from: popupRing, to: SurfaceLayout(surface: .menuBar)))
        XCTAssertNil(SurfaceTransfer.moving(slot: ring.id, from: popupRing, to: popupRing))
        XCTAssertNil(SurfaceTransfer.moving(slot: ring.id, from: popupRing, to: SurfaceLayout(surface: .menuBar, cards: [ring])))
    }
}
