import AppKit
import XCTest
@testable import Stat3Model
@testable import Stat3UI

/// Keyboard focus moves through popup cards in layout order and draws one ring at a time.
@MainActor
final class PopupKeyboardTests: XCTestCase {
    private typealias U = UITestSupport
    private func twoCardPopup() -> SurfaceLayout { U.popupLayout(modules: [.cpu, .memory]) }
    private func withEditingPopup(removeSecond: Bool = true, _ body: (PopupController) throws -> Void) throws {
        let controller = PopupController()
        controller.beginEditing(layout: twoCardPopup(), snapshot: .empty, button: nil)
        defer { controller.close() }
        if removeSecond {
            controller.applyEdit { $0.removingCard(at: 1) }
            XCTAssertEqual(controller.currentLayout?.cards.count, 1)
        }
        try body(controller)
    }
    private func withShownPopup(mode: PopupNavigationMode = .singleWindow, _ body: (PopupController) throws -> Void) throws {
        let controller = PopupController()
        controller.setNavigationMode(mode)
        controller.show(layout: twoCardPopup(), snapshot: .empty, button: nil)
        defer { controller.close() }
        try body(controller)
    }

    func testKeyboardMovesThroughCardsAndWraps() {
        let entries = CardLibrary.presets.prefix(3).enumerated().map { PopupCardEntry(view: CardView(card: $0.element.card()), cardIndex: $0.offset) }
        let content = PopupContentView(rows: entries, isEditing: false)
        XCTAssertNil(content.keyboardCard)
        XCTAssertEqual([1, 1, -1, -1].map(content.moveKeyboardCard(by:)), [0, 1, 0, 2], "down from the first card wraps to the last")
        XCTAssertTrue(entries[2].view.keyboardFocusRing && !entries[0].view.keyboardFocusRing)
        content.setKeyboardCard(nil)
        XCTAssertFalse(entries[2].view.keyboardFocusRing)
    }

    func testArrowKeyDeviceFlagsAreNotTreatedAsUserModifiers() {
        // Posted arrow events on macOS carry these device flags (0xA00000); rejecting them made
        // every arrow key fall through to AppKit instead of moving the popup focus.
        for (flags, expected): (NSEvent.ModifierFlags, Bool) in [([.numericPad, .function], true), ([.shift, .numericPad], true), ([], true), ([.command], false), ([.option, .function], false), ([.control], false)] {
            XCTAssertEqual(PopupController.isPlainNavigation(flags), expected)
        }
    }

    func testAFocusLossKeepsThePanelWhileThePointerIsOnTheStatusItem() {
        // Clicking the item deactivates the app before its action runs; closing on that
        // notification would make the item's second click re-open instead of close.
        for (library, anchor, near, expected) in [(false, true, false, false), (false, false, false, true), (true, false, false, false), (false, false, true, false)] {
            XCTAssertEqual(PopupController.closesOnFocusLoss(libraryVisible: library, pointerOverAnchor: anchor, pointerNearPopup: near), expected)
        }
    }

    func testUndoRedoLayoutsWindowIsolationAndControlLibraryFocus() throws {
        try withEditingPopup { controller in
            let otherWindow = ControlLibraryWindow()
            WindowPresentation.present(otherWindow)
            defer { otherWindow.close() }
            for event in [try U.key("z", code: 6, modifiers: .command, in: otherWindow), try U.key("\r", code: 36, in: otherWindow), try U.key("\u{1B}", code: 53, in: otherWindow)] {
                XCTAssertFalse(controller.handleKey(event))
            }
            XCTAssertTrue(controller.currentLayout?.cards.count == 1 && controller.isVisible, "events for another window must not trigger undo")

            // AZERTY places "z" on ANSI keyCode 13 (W on US QWERTY), and Cmd+W on keyCode 6 must not undo/redo.
            for event in [try U.key("w", code: 6, modifiers: .command, in: controller.panel), try U.key("W", code: 6, modifiers: [.command, .shift], in: controller.panel)] {
                XCTAssertFalse(controller.handleKey(event))
            }
            XCTAssertTrue(controller.currentLayout?.cards.count == 1 && controller.redoStack.isEmpty)

            let undo = try U.key("z", code: 13, modifiers: .command, in: controller.panel)
            let redo = try U.key("Z", code: 13, modifiers: [.command, .shift], in: controller.panel)
            XCTAssertTrue(controller.handleKey(undo) && controller.currentLayout?.cards.count == 2 && controller.redoStack.count == 1)
            XCTAssertTrue(controller.handleKey(redo) && controller.currentLayout?.cards.count == 1 && controller.redoStack.isEmpty)

            // Cyrillic Cmd+я / Shift+Cmd+Я and Greek Cmd+ζ / Shift+Cmd+Ζ sit on physical keyCode 6.
            for (lower, upper) in [("я", "Я"), ("ζ", "Ζ")] {
                XCTAssertTrue(controller.handleKey(try U.key(lower, code: 6, modifiers: .command, in: controller.panel)) && controller.currentLayout?.cards.count == 2, "non-Latin \(lower)")
                XCTAssertTrue(controller.handleKey(try U.key(upper, code: 6, modifiers: [.command, .shift], in: controller.panel)) && controller.currentLayout?.cards.count == 1, "non-Latin \(upper)")
            }

            // Control library search field keeps native text undo, while non-text focus forwards Cmd+Z/Shift+Cmd+Z.
            let library = try XCTUnwrap(controller.library)
            let undoInLibrary = try U.key("z", code: 6, modifiers: .command, in: library), redoInLibrary = try U.key("Z", code: 6, modifiers: [.command, .shift], in: library)
            XCTAssertTrue(library.library.focusSearchField() && !controller.handleKey(undoInLibrary) && !controller.handleKey(redoInLibrary) && controller.currentLayout?.cards.count == 1)
            XCTAssertTrue(library.makeFirstResponder(library) && controller.handleKey(undoInLibrary) && controller.currentLayout?.cards.count == 2)
            XCTAssertTrue(controller.handleKey(redoInLibrary) && controller.currentLayout?.cards.count == 1)
            XCTAssertFalse(controller.handleKey(try U.key("\u{1B}", code: 53, in: library)), "non-undo keys in ControlLibrary must stay handled by the library")

            // A new forward edit clears the redo stack so Shift+Cmd+Z becomes a no-op.
            XCTAssertTrue(controller.handleKey(undo) && controller.redoStack.count == 1)
            controller.applyEdit { $0.removingCard(at: 0) }
            let cardIDsAfterNewEdit = controller.currentLayout?.cards.map(\.id)
            XCTAssertTrue(controller.redoStack.isEmpty && controller.handleKey(redo) && controller.currentLayout?.cards.map(\.id) == cardIDsAfterNewEdit)
        }
    }

    func testSingleWindowActivationAccessibilityAndTabFocusTraversal() throws {
        try withShownPopup { controller in
            let panel = controller.panel, tab = try U.tabEvent(in: panel), shiftTab = try U.tabEvent(in: panel, shift: true)
            for (chars, code) in [("\r", UInt16(36)), (" ", UInt16(49)), ("", UInt16(124))] {
                controller.content?.moveKeyboardCard(by: 1)
                let event = try U.key(chars, code: code, modifiers: code == 124 ? [.numericPad, .function] : [], in: panel)
                XCTAssertTrue(controller.handleKey(event) && controller.drilledModule == .cpu && controller.drilldown != nil)
                controller.returnToOverview()
                XCTAssertNil(controller.drilldown)
            }
            XCTAssertTrue(controller.handleKey(tab))
            let firstButton = try XCTUnwrap(panel.firstResponder as? NSButton)
            XCTAssertTrue(controller.handleKey(tab))
            let secondButton = try XCTUnwrap(panel.firstResponder as? NSButton)
            XCTAssertTrue(firstButton !== secondButton && controller.handleKey(shiftTab) && panel.firstResponder === firstButton)
            XCTAssertFalse(controller.handleKey(try U.key(" ", code: 49, in: panel)), "Space on a focused toolbar button must pass through to AppKit")
            XCTAssertTrue(try XCTUnwrap(controller.rows.first?.view).accessibilityPerformPress() && controller.drilldown != nil && controller.drilledModule == .cpu)
            XCTAssertTrue(controller.handleKey(tab) && (panel.firstResponder as? NSButton)?.accessibilityLabel() == L10n.shared.text("popup.nav.back"))
        }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let buttons = ["A", "B", "C", "D"].map { NSButton(title: $0, target: nil, action: nil) }
        (buttons[1].isHidden, buttons[2].isEnabled) = (true, false)
        buttons.forEach(root.addSubview)
        let window = U.hostWindow(for: root)
        window.installKeyViewLoop(buttons)
        window.makeFirstResponder(nil)
        for (backwards, expected) in [(false, buttons[0]), (false, buttons[3]), (false, buttons[0]), (true, buttons[3]), (true, buttons[0])] {
            XCTAssertTrue(window.stepTabFocus(backwards: backwards) && window.firstResponder === expected)
        }
    }

    func testCloseTeardownAndRTLArrowNavigation() throws {
        for trigger: (PopupController) -> Void in [{ $0.panel.cancelOperation(nil) }, { $0.panel.close() }] {
            let controller = PopupController()
            controller.dataSource.processes = { [] }
            controller.show(layout: twoCardPopup(), snapshot: .empty, button: nil)
            controller.hoverCard(0)
            XCTAssertTrue(controller.keyMonitor != nil && controller.panels.hasSecondary && controller.panels.hasActiveProcessTimer)
            trigger(controller)
            XCTAssertTrue(!controller.isVisible && controller.keyMonitor == nil && !controller.panels.hasSecondary && !controller.panels.hasActiveProcessTimer)
        }

        try withShownPopup { controller in
            let leftArrow = try U.key("", code: 123, modifiers: [.numericPad, .function], in: controller.panel)
            let rightArrow = try U.key("", code: 124, modifiers: [.numericPad, .function], in: controller.panel)
            controller.content?.userInterfaceLayoutDirection = .rightToLeft
            controller.content?.moveKeyboardCard(by: 1)
            XCTAssertTrue(controller.handleKey(leftArrow) && controller.drilledModule == .cpu && controller.drilldown != nil)
            controller.drilldown?.userInterfaceLayoutDirection = .rightToLeft
            XCTAssertTrue(!controller.handleKey(leftArrow) && controller.drilldown != nil && controller.handleKey(rightArrow) && controller.drilldown == nil)

            controller.setNavigationMode(.dualColumn)
            controller.content?.userInterfaceLayoutDirection = .rightToLeft
            controller.content?.moveKeyboardCard(by: 1)
            XCTAssertTrue(controller.handleKey(leftArrow) && controller.panels.hasSecondary && controller.handleKey(rightArrow) && !controller.panels.hasSecondary && controller.isVisible)
        }
    }

    func testVisualEffectReduceTransparencySwitchesToOpaqueBacking() {
        let effect = PopupPanels.makeMaterial(size: NSSize(width: 120, height: 80))
        for (reduced, state, hasBg): (Bool, NSVisualEffectView.State, Bool) in [(true, .inactive, true), (false, .active, false)] {
            effect.applyAccessibilityTransparency(reduceTransparency: reduced)
            XCTAssertTrue(effect.state == state && (effect.layer?.backgroundColor != nil) == hasBg)
        }
    }

    func testCloseActiveWindowAndHeadlessWindowPresentation() throws {
        U.ensureApplication()
        XCTAssertTrue(WindowPresentation.isTestHost)
        let (app, _) = try U.appController(prefix: "stat3-close-key-window", in: self)
        defer { app.stop() }

        app.showSettings()
        let settingsWindow = try XCTUnwrap(app.surfaces.settingsWindow?.window)
        app.togglePopup()
        XCTAssertTrue(settingsWindow.isVisible && app.surfaces.popup.isVisible)
        app.surfaces.closeActiveWindow(keyWindow: app.surfaces.popup.panel)
        XCTAssertTrue(!app.surfaces.popup.isVisible && settingsWindow.isVisible)

        app.editPopupLayout()
        let libraryWindow = try XCTUnwrap(app.surfaces.popup.library)
        XCTAssertTrue(libraryWindow.isVisible)
        for window in [app.surfaces.popup.panel as NSWindow, libraryWindow, settingsWindow] {
            XCTAssertEqual(window.alphaValue, 0, accuracy: 0.0001)
            XCTAssertTrue(!window.hasShadow && window.ignoresMouseEvents && window.animationBehavior == .none && window.collectionBehavior.contains(.ignoresCycle))
        }
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
        app.surfaces.closeActiveWindow(keyWindow: libraryWindow)
        XCTAssertTrue(!libraryWindow.isVisible && settingsWindow.isVisible)
        app.surfaces.closeActiveWindow(keyWindow: settingsWindow)
        XCTAssertFalse(settingsWindow.isVisible)
    }
}
