import AppKit
import XCTest
@testable import Stat3UI
import Stat3Model
import Stat3Charts

@MainActor
final class PopupEditingTests: XCTestCase {
    private typealias U = UITestSupport
    private func removeBadges(in content: PopupContentView) -> [NSButton] {
        content.subviews.compactMap { $0 as? NSButton }.filter { $0.accessibilityIdentifier() == PopupContentView.removeBadgeIdentifier }
    }

    func testEditingLayoutHoverWashAndOpenPanelHighlight() {
        let normal = PopupContentView(rows: U.popupEntries(2), isEditing: false), editing = PopupContentView(rows: U.popupEntries(2), isEditing: true)
        XCTAssertTrue(normal.contentSize.width == DS.Metrics.popupWidth && U.popups(in: editing).isEmpty && !U.views(of: DonePillButton.self, in: editing).isEmpty && U.buttonWithToolTip("popup.edit.reset", in: editing) != nil)
        XCTAssertEqual(editing.contentSize.height, normal.contentSize.height + DS.Metrics.toolbarHeight + (DS.Metrics.popupEditCardSpacing - DS.Metrics.cardSpacing) * 2)

        let content = U.popupContent(3), cards = content.subviews.compactMap { $0 as? CardView }
        content.setHoveredCard(1)
        XCTAssertTrue(cards.count == 3 && content.hoveredCard == 1 && cards.map(\.isHovered) == [false, true, false])
        content.setHoveredCard(nil)
        XCTAssertEqual(cards.map(\.isHovered), [false, false, false])
        content.openPanelCardIndex = 1
        XCTAssertEqual(cards.map(\.isHovered), [false, true, false])
        content.openPanelCardIndex = nil
        XCTAssertEqual(cards.map(\.isHovered), [false, false, false])
    }

    func testTheSeamlessSheetSeparatesSectionsByAHairlineNotABox() throws {
        let content = U.popupContent(2), frames = content.cardFrames.sorted { $0.key < $1.key }.map(\.value)
        XCTAssertEqual(frames[0].maxY, frames[1].minY, accuracy: 0.01)
        XCTAssertEqual(DS.Metrics.cardSpacing, 0)
        let (rep, factor) = try U.renderScaledBitmap(content, appearance: nil), seamY = frames[0].maxY - 0.5
        let centre = try U.srgbPixel(rep, scale: factor, content.bounds.midX, seamY), edge = try U.srgbPixel(rep, scale: factor, 2, seamY)
        XCTAssertTrue(centre.alphaComponent > 0.02 && edge.alphaComponent < centre.alphaComponent)
    }

    func testEveryEditingCardGetsARemoveBadgeAndAnEmptyLayoutExplainsItself() throws {
        let content = U.popupContent(3, isEditing: true), badges = U.buttonsWithToolTip("popup.edit.remove", in: content)
        var removed: Int?
        content.onRemove = { removed = $0 }
        badges.first { $0.tag == 1 }?.performClick(nil)
        XCTAssertTrue(badges.count == 3 && Set(badges.map(\.tag)) == [0, 1, 2] && removed == 1)

        let empty = U.popupContent(rows: [], isEditing: true)
        let label = try XCTUnwrap(U.views(of: NSTextField.self, in: empty).first { $0.stringValue == L10n.shared.text("popup.edit.empty") })
        XCTAssertTrue(label.frame.minY >= 0 && label.frame.height > 0 && label.frame.maxY <= empty.bounds.maxY)

        // Empty popup also displays an explanation outside edit mode, and toolbar buttons use 22pt targets inset 12pt from the trailing edge.
        let emptyNormal = U.popupContent(rows: [], isEditing: false)
        let normalLabel = try XCTUnwrap(U.views(of: NSTextField.self, in: emptyNormal).first { $0.stringValue == L10n.shared.text("popup.empty") })
        XCTAssertTrue(normalLabel.frame.minY >= 0 && normalLabel.frame.height > 0 && normalLabel.frame.maxY <= emptyNormal.bounds.maxY)
        let quitButton = try XCTUnwrap(U.buttonWithToolTip(ToolSlot.quit.titleKey, in: emptyNormal))
        let quitInContent = emptyNormal.convert(quitButton.bounds, from: quitButton)
        XCTAssertEqual(quitButton.frame.width, 22, accuracy: 0.5)
        XCTAssertEqual(quitButton.frame.height, 22, accuracy: 0.5)
        XCTAssertEqual(emptyNormal.bounds.maxX - quitInContent.maxX, DS.Metrics.popupInset, accuracy: 1.0)
    }

    func testMidDragTeardownClearsDropHighlightAndProxyOnRebuildAndClose() throws {
        let controller = PopupController(), layout = U.popupLayout(modules: [.cpu, .memory])
        var dropTargets: [SurfaceKind?] = []
        controller.dataSource.surfaceAtPoint = { _ in .menuBar }
        controller.onAction = { if case .changeDropTarget(let target) = $0 { dropTargets.append(target) } }
        controller.beginEditing(layout: layout, snapshot: .empty, button: nil)
        defer { controller.close() }

        func startDrag() throws {
            let content = try XCTUnwrap(controller.content), frame = try XCTUnwrap(content.cardFrames[0])
            let start = content.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            try U.dragInWindow(content, from: start, to: NSPoint(x: start.x + 12, y: start.y + 12), windowNumber: controller.panel.windowNumber, release: false)
        }
        try startDrag()
        controller.rebuild(layout: layout, snapshot: .empty)
        try startDrag()
        controller.close()
        XCTAssertEqual(dropTargets, [.menuBar, nil, .menuBar, nil])
    }

    func testClickingACardWhileEditingOpensItsSecondLevel() throws {
        let (content, window) = U.hostedPopupContent(2, isEditing: true)
        var selected: [Int] = [], moved: [(Int, Int)] = []
        (content.onSelectCard, content.onMove) = ({ selected.append($0) }, { moved.append(($0, $1)) })
        let frame = try XCTUnwrap(content.cardFrames[1])
        U.click(content, at: NSPoint(x: frame.midX, y: frame.midY), window: window)
        XCTAssertTrue(selected == [1] && moved.isEmpty)
    }

    func testTheToolbarNeverGetsARemoveBadge() {
        let content = U.popupContent(1, isEditing: true, toolRow: ToolRow(order: ToolSlot.allCases, hidden: []))
        let toolBadges = U.buttonsWithToolTip("popup.edit.removeTool", in: content).filter { $0.accessibilityIdentifier() == PopupContentView.removeBadgeIdentifier }
        XCTAssertTrue(toolBadges.isEmpty && U.buttonsWithToolTip(ToolSlot.editMenu.titleKey, in: content).count == 1)
    }

    func testTheSourceStatusWordFitsWithoutTruncation() throws {
        let content = U.popupContent(1), label = try XCTUnwrap(U.views(of: NSTextField.self, in: content).first { $0.stringValue == L10n.shared.text("popup.source.local") })
        XCTAssertTrue(label.frame.width >= label.intrinsicContentSize.width && label.lineBreakMode == .byClipping)
    }

    func testEditingBringsTheBadgeClearanceToEveryCardItHosts() throws {
        let composed = CardView(card: BuiltinCards.cpu()), whole = CardView(binding: U.binding(BuiltinMetrics.cpuUtilization, chart: .value))
        let content = U.popupContent(rows: [PopupCardEntry(view: composed, cardIndex: 0), PopupCardEntry(view: whole, cardIndex: 1)], isEditing: true)
        content.update(U.snapshot([U.series(BuiltinMetrics.cpuFrequency, 3_150_000_000), U.series(BuiltinMetrics.cpuTemperature, 49)]))
        content.layout()
        let header = try XCTUnwrap(U.views(of: HeaderLeafView.self, in: composed).first)
        XCTAssertTrue(header.reservesTrailingClearance && HeaderLeafView.readingRect(width: header.bounds.width, reservesTrailingClearance: true).maxX <= header.bounds.width - DS.Metrics.popupInset - DS.Metrics.popupRemoveBadgeSize - 6)
        let resting = U.popupContent(rows: [PopupCardEntry(view: CardView(card: BuiltinCards.cpu()), cardIndex: 0)], isEditing: false)
        XCTAssertFalse(try XCTUnwrap(U.views(of: HeaderLeafView.self, in: resting).first).reservesTrailingClearance)
    }

    func testDraggingABarToolDoesNotMoveItOrAskForAReorder() throws {
        let (content, window) = U.hostedPopupContent(1, isEditing: true), edit = try XCTUnwrap(U.buttonWithToolTip(ToolSlot.editMenu.titleKey, in: content))
        let original = edit.frame.origin, start = U.windowCenter(of: edit)
        try U.dragInWindow(content, from: start, to: NSPoint(x: start.x + 40, y: start.y), windowNumber: window.windowNumber)
        XCTAssertEqual(edit.frame.origin, original)
    }

    func testTheDrilldownHeightClampsToTheVisibleScreen() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 700)
        for (height, screen, expected) in [(5_000, visible, 620), (300, visible, 300), (5_000, nil, 820)] as [(CGFloat, NSRect?, CGFloat)] {
            XCTAssertEqual(PopupController.clampedContentSize(NSSize(width: 272, height: height), visibleFrame: screen).height, expected)
        }
    }

    func testTheBarAlwaysCarriesItsOwnControlsAndOnlyEditCanBeHidden() {
        let titles = Set(PopupContentView.barControls.map { L10n.shared.text($0.titleKey) }), launchers = Set(PopupContentView.menuTools.map { L10n.shared.text($0.titleKey) })
        func buttons(_ row: ToolRow) -> [NSButton] { U.buttons(in: U.popupContent(1, toolRow: row)).filter { $0.toolTip.map(titles.contains) ?? false } }
        XCTAssertEqual(Set(buttons(.factory).compactMap(\.toolTip)), titles)
        XCTAssertEqual(Set(buttons(ToolRow(order: ToolSlot.allCases, hidden: [.editMenu])).compactMap(\.toolTip)), Set([ToolSlot.pause, .settings, .quit].map { L10n.shared.text($0.titleKey) }))
        XCTAssertTrue(buttons(.factory).allSatisfy { !($0.toolTip.map(launchers.contains) ?? false) }
                      && U.buttonsWithToolTip("popup.tools", in: PopupContentView(rows: U.popupEntries(1), isEditing: false)).count == 1)
    }

    func testAMissingToolbarAppSaysWhyItIsDisabled() {
        let title = L10n.shared.text(ToolSlot.terminal.titleKey)
        XCTAssertEqual([PopupContentView.toolHint(.terminal, isInstalled: true), PopupContentView.toolHint(.terminal, isInstalled: false), PopupContentView.toolHint(.pause, isInstalled: true)],
                       [title, L10n.shared.text("tool.unavailable", title), L10n.shared.text(ToolSlot.pause.titleKey)])
        XCTAssertNotEqual(PopupContentView.toolHint(.terminal, isInstalled: false), title)
    }

    func testRemoveBadgesSitFullyInsideTheirCards() throws {
        let content = U.popupContent(3, isEditing: true), allBadges = removeBadges(in: content)
        let cardBadges = allBadges.filter { $0.toolTip == L10n.shared.text("popup.edit.remove") }
        XCTAssertTrue(cardBadges.count == 3 && allBadges.count == 3 && allBadges.allSatisfy { $0.toolTip != L10n.shared.text("popup.edit.removeTool") })
        for badge in cardBadges {
            let card = try XCTUnwrap(content.cardFrames[badge.tag])
            U.assertApprox([(badge.frame.maxX, card.maxX - DS.Metrics.popupRemoveBadgeInset), (badge.frame.minY, card.minY + DS.Metrics.popupRemoveBadgeInset)], accuracy: 0.01)
            XCTAssertTrue(badge.frame.size == NSSize(width: DS.Metrics.popupRemoveBadgeSize, height: DS.Metrics.popupRemoveBadgeSize) && badge.frame.minY >= card.minY && badge.frame.maxY <= card.maxY
                          && content.cardFrames.allSatisfy { $0.key == badge.tag || !badge.frame.intersects($0.value) })
        }
        let ordered = content.cardFrames.sorted { $0.key < $1.key }.map(\.value)
        for (prev, next) in zip(ordered, ordered.dropFirst()) { XCTAssertEqual(next.minY - prev.maxY, DS.Metrics.popupEditCardSpacing, accuracy: 0.01) }
    }

    func testTheEditorAddsThroughTheControlLibraryAndNotAnAddMenu() throws {
        let content = PopupContentView(rows: U.popupEntries(1), isEditing: true)
        XCTAssertTrue(U.popups(in: content).isEmpty)
        var done = false
        content.onDone = { done = true }
        U.views(of: DonePillButton.self, in: content).first?.onPress?()
        XCTAssertTrue(done)

        let controller = PopupController(), factory = try XCTUnwrap(Configuration.factory.layout(for: .popup))
        var saved: [SurfaceLayout] = []
        controller.onAction = { if case .updateLayout(let layout) = $0 { saved.append(layout) } }
        controller.beginEditing(layout: factory, snapshot: .empty, button: nil)
        controller.close()
        XCTAssertTrue(saved.isEmpty && !controller.isVisible)

        controller.beginEditing(layout: factory, snapshot: .empty, button: nil)
        defer { controller.close() }
        XCTAssertTrue(controller.undoStack.isEmpty)
        controller.applyEdit { $0.removingCard(at: 0) }
        XCTAssertTrue(controller.currentLayout?.cards.count == factory.cards.count - 1 && controller.undoStack.count == 1)
        controller.undoEdit()
        XCTAssertTrue(controller.currentLayout?.cards.map(\.id) == factory.cards.map(\.id) && controller.undoStack.isEmpty && saved.count == 2)

        let edited = factory.removingCard(at: 0)
        controller.beginEditing(layout: edited, snapshot: .empty, button: nil)
        controller.resetLayout()
        XCTAssertTrue(controller.currentLayout?.cards.map(\.title) == factory.cards.map(\.title) && saved.last?.cards.map(\.title) == factory.cards.map(\.title))
        controller.undoEdit()
        XCTAssertEqual(controller.currentLayout?.cards.map(\.title), edited.cards.map(\.title))
    }

    func testEditModeDisablesToolbarChromeAndPreventsToolsHoverOrHit() throws {
        let (editing, editWindow) = U.hostedPopupContent(1, isEditing: true), tools = try XCTUnwrap(U.buttonWithToolTip("popup.tools", in: editing))
        let barTitles = Set(PopupContentView.barControls.map { L10n.shared.text($0.titleKey) })
        let chromeButtons = [tools] + U.buttons(in: editing).filter { $0.toolTip.map(barTitles.contains) ?? false }
        XCTAssertEqual(chromeButtons.count, 1 + PopupContentView.barControls.count)
        for button in chromeButtons {
            let pt = U.windowCenter(of: button)
            try U.sendWindowMouse(.mouseMoved, to: editing, at: pt, windowNumber: editWindow.windowNumber)
            XCTAssertTrue(!button.isEnabled && editing.hitTest(pt) === editing && button.layer?.backgroundColor == nil)
        }
        for control in [try XCTUnwrap(U.buttonWithToolTip("popup.edit.undo", in: editing)), try XCTUnwrap(U.buttonWithToolTip("popup.edit.reset", in: editing)), try XCTUnwrap(U.views(of: DonePillButton.self, in: editing).first)] as [NSView] {
            XCTAssertTrue(editing.hitTest(U.windowCenter(of: control)) === control)
        }
        let (normal, normalWindow) = U.hostedPopupContent(1, isEditing: false), normalTools = try XCTUnwrap(U.buttonWithToolTip("popup.tools", in: normal))
        try U.sendWindowMouse(.mouseMoved, to: normal, at: U.windowCenter(of: normalTools), windowNumber: normalWindow.windowNumber)
        XCTAssertTrue(normalTools.isEnabled && normalTools.layer?.backgroundColor != nil)
    }

    func testEditingScopeSecondaryPanelAndControlLibraryRows() throws {
        let controller = PopupController()
        controller.beginEditing(layout: U.popupLayout(modules: [.cpu, .memory]), snapshot: .empty, button: nil)
        defer { controller.close() }
        controller.content?.onSelectCard?(0)
        XCTAssertTrue(controller.panels.hasSecondary && controller.panels.isArranging && controller.libraryScopeModule == .cpu)
        controller.applyEdit { $0.removingCard(at: 0) }
        XCTAssertTrue(!controller.panels.hasSecondary && !controller.panels.isArranging && controller.libraryScopeModule == nil)
        controller.content?.onSelectCard?(0)
        XCTAssertTrue(controller.panels.hasSecondary && controller.libraryScopeModule == .memory)
        controller.undoEdit()
        XCTAssertTrue(!controller.panels.hasSecondary && !controller.panels.isArranging && controller.libraryScopeModule == nil)

        controller.content?.onSelectCard?(0)
        XCTAssertTrue(controller.panels.toggleLock(module: .memory, anchor: controller.panel.frame, snapshot: .empty)
                      && controller.panels.hasSecondary && !controller.panels.isArranging && controller.libraryScopeModule == nil
                      && (controller.library?.library.items.contains { $0.group == .cards } == true))

        controller.dataSource.moduleSettings = { $0 == .cpu ? ModulePanelSettings(processCount: 0) : .default(for: $0) }
        controller.beginEditing(layout: U.popupLayout(modules: [.cpu, .sensors]), snapshot: .empty, button: nil)
        controller.content?.onSelectCard?(0)
        XCTAssertEqual(try XCTUnwrap(controller.library?.library.items).map(\.id), ["row:cpu.cores", "row:cpu.load", "row:cpu.uptime"])
        controller.content?.onSelectCard?(1)
        XCTAssertEqual(try XCTUnwrap(controller.library?.library.items).map(\.id), ["row:sensors.temperature", "row:sensors.frequency"])
        controller.update(U.snapshot([U.series(BuiltinMetrics.fanSpeed, 1_200, attributes: ["fan": "0"])]))
        XCTAssertTrue(try XCTUnwrap(controller.library?.library.items).map(\.id).contains("row:sensors.fans"))
    }
}

/// Dropping a card on another surface. The model owns the rules (`SurfaceTransferTests`); these
/// drive the real view with mouse events, so the gesture itself is what is asserted.
@MainActor
final class SurfaceDragTests: XCTestCase {
    private typealias U = UITestSupport

    private func runCardDrag(target: SurfaceKind?) throws -> (moved: (Int, SurfaceKind)?, highlighted: [SurfaceKind?], reordered: Bool) {
        let (content, window) = U.hostedPopupContent(1, isEditing: true, defer: false)
        defer { withExtendedLifetime(window) {} }
        let frame = try XCTUnwrap(content.cardFrames[0]), start = NSPoint(x: frame.midX, y: frame.midY)
        var highlighted: [SurfaceKind?] = [], moved: (Int, SurfaceKind)?, reordered = false
        (content.dropTargetAt, content.onDropTargetChanged, content.onMoveToSurface, content.onMove) = ({ _, _ in target }, { highlighted.append($0) }, { moved = ($0, $1) }, { _, _ in reordered = true })
        U.drag(content, from: start, to: NSPoint(x: start.x + 40, y: start.y - 40), window: window)
        return (moved, highlighted, reordered)
    }

    func testDraggingACardOntoASurfaceHandsItOverInsteadOfReordering() throws {
        let result = try runCardDrag(target: .menuBar)
        XCTAssertTrue(result.moved?.0 == 0 && result.moved?.1 == .menuBar && !result.reordered && result.highlighted == [.menuBar, nil])
    }

    func testWithoutASurfaceTheDragStillReorders() throws { XCTAssertNil(try runCardDrag(target: nil).moved) }

    func testPausedApplyLayoutAndMoveSyncVisibleSettingsImmediately() throws {
        let files = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-paused-sync", in: self))
        try files.saveSettings(U.settings { $0.collectionPaused = true })
        let menuCard = U.card(BuiltinMetrics.cpuUtilization), moveCard = U.card(BuiltinMetrics.gpuUtilization), keepCard = U.card(BuiltinMetrics.memoryUtilization)
        try files.saveConfiguration(U.config(with: [SurfaceLayout(surface: .menuBar, cards: [menuCard]), SurfaceLayout(surface: .popup, cards: [moveCard, keepCard])]))

        let app = AppController(files: files, machine: .appleSilicon)
        app.start()
        defer { app.stop() }
        XCTAssertTrue(app.effectivePaused)
        app.showSettings(page: .menuBar)
        app.editPopupLayout()
        let settingsPage = try XCTUnwrap(app.settingsPageView)
        XCTAssertEqual(settingsPage.currentConfiguration.layout(for: .menuBar)?.cards.map(\.id), [menuCard.id])

        func popupContent() throws -> PopupContentView { try XCTUnwrap(U.views(of: PopupContentView.self, in: try XCTUnwrap(app.surfaces.popup.panel.contentView)).first) }
        try popupContent().onMoveToSurface?(0, .menuBar)
        settingsPage.layoutSubtreeIfNeeded()
        XCTAssertEqual([settingsPage.currentConfiguration.layout(for: .menuBar)?.cards.count, U.views(of: SurfaceSlotRow.self, in: settingsPage).count, settingsPage.currentConfiguration.layout(for: .popup)?.cards.count], [2, 2, 1])

        try popupContent().onRemove?(0)
        settingsPage.layoutSubtreeIfNeeded()
        XCTAssertEqual(settingsPage.currentConfiguration.layout(for: .popup)?.cards.count, 0, "applyLayout(_:) must sync visible Settings immediately while sampling is paused")
    }
}
