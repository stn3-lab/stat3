import AppKit
import XCTest
@testable import Stat3UI
import Stat3Model

/// The main menu and the status item's recovery menu. Without a main menu the settings window
/// cannot be closed with ⌘W and text fields cannot cut / copy / paste; without the recovery menu a
/// user who empties the popup toolbar has no way back.
@MainActor
final class ApplicationMenuTests: XCTestCase {
    private var previousMainMenu: NSMenu?, previousWindowsMenu: NSMenu?, existingWindows: Set<ObjectIdentifier> = []

    override func setUp() async throws {
        try await super.setUp()
        UITestSupport.ensureApplication()
        (previousMainMenu, previousWindowsMenu) = (NSApp.mainMenu, NSApp.windowsMenu)
        existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        (NSApp.mainMenu, NSApp.windowsMenu) = (nil, nil)
    }

    override func tearDown() async throws {
        for window in NSApp.windows where !existingWindows.contains(ObjectIdentifier(window)) { window.close() }
        (NSApp.mainMenu, NSApp.windowsMenu) = (previousMainMenu, previousWindowsMenu)
        try await super.tearDown()
    }

    func testMainMenuKeysAndHandlers() throws {
        try UITestSupport.withLanguage(.english) {
            let menu = MainMenu()
            var hits: [String] = []
            (menu.onSettings, menu.onEditMenuBar, menu.onCloseWindow, menu.onMinimize) =
                ({ hits.append("settings") }, { hits.append("menuBar") }, { hits.append("close") }, { hits.append("minimize") })
            menu.install()
            let main = try XCTUnwrap(NSApplication.shared.mainMenu)
            XCTAssertEqual(main.items.count, 4)
            let app = try XCTUnwrap(main.items[0].submenu), file = try XCTUnwrap(main.items[1].submenu)
            let edit = try XCTUnwrap(main.items[2].submenu), window = try XCTUnwrap(main.items[3].submenu)
            XCTAssertEqual(app.items.map(\.title), ["Settings…", "Edit Menu Bar…", "", "Hide Stat3", "Quit Stat3"])
            XCTAssertEqual([app.items[0].keyEquivalent, app.items[1].keyEquivalent, app.items[3].keyEquivalent, app.items[4].keyEquivalent], [",", "e", "h", "q"])
            XCTAssertTrue(file.items.map(\.title) == ["Close Window"] && file.items[0].keyEquivalent == "w"
                          && edit.items.map(\.title) == ["Cut", "Copy", "Paste", "Select All"] && edit.items.map(\.keyEquivalent) == ["x", "c", "v", "a"] && edit.items[1].action == #selector(NSText.copy(_:))
                          && window.items.map(\.title) == ["Minimize"] && window.items[0].keyEquivalent == "m" && NSApplication.shared.windowsMenu === window)
            for (item, expected) in [(app.items[0], "settings"), (app.items[1], "menuBar"), (file.items[0], "close"), (window.items[0], "minimize")] {
                XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), "\(expected) did not fire")
            }
            XCTAssertEqual(hits, ["settings", "menuBar", "close", "minimize"])
        }
    }

    func testStatusItemRecoveryMenuCallbacksAndRepeatedTriggers() throws {
        try UITestSupport.withLanguage(.english) {
            var hits: [String] = [], presentedMenus = 0
            let controller = StatusItemController(onToggle: { hits.append("toggle") }, onSettings: { hits.append("settings") },
                                                  onEditPopup: { hits.append("popup") }, onEditMenuBar: { hits.append("menuBar") }, onWillShowMenu: { hits.append("willShow") })
            let menu = controller.contextMenu()
            XCTAssertTrue(menu.items.map(\.title) == ["Edit Popup…", "Edit Menu Bar…", "Settings…", "", "Quit Stat3"]
                          && [menu.items[1].keyEquivalent, menu.items[2].keyEquivalent, menu.items[4].keyEquivalent] == ["e", ",", "q"] && menu.items[1].keyEquivalentModifierMask == .command)
            for (index, expected) in [(0, "popup"), (1, "menuBar"), (2, "settings")] {
                let item = menu.items[index]
                XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), "\(expected) did not fire")
            }
            XCTAssertEqual(hits, ["popup", "menuBar", "settings"])

            hits.removeAll()
            controller.menuPresenter = { menu, _ in
                presentedMenus += 1
                XCTAssertNil(controller.attachedMenu, "popUp presentation must never attach statusItem.menu")
                if presentedMenus == 1, let action = menu.items[2].action { _ = NSApplication.shared.sendAction(action, to: menu.items[2].target, from: menu.items[2]) }
            }
            for _ in 0..<2 {
                controller.showContextMenu()
                XCTAssertNil(controller.attachedMenu)
            }
            let button = try XCTUnwrap(controller.button)
            XCTAssertTrue(try presentedMenus == 2 && NSApplication.shared.sendAction(XCTUnwrap(button.action), to: button.target, from: button))
            XCTAssertEqual(hits, ["willShow", "settings", "willShow", "toggle"])
        }
    }

    func testAStatusItemClickOpensSettingsWhenThePopupIsOff() throws {
        let controller = try makeController(popupEnabled: false)
        defer { controller.stop() }
        controller.togglePopup()
        XCTAssertEqual(controller.surfaces.settingsWindow?.selectedPage, .overview)
        controller.editPopupLayout()
        XCTAssertEqual(controller.surfaces.settingsWindow?.selectedPage, .popup)
    }

    func testSettingsReopenOnThePageTheUserLeftItOn() throws {
        let (first, files) = try UITestSupport.appController(prefix: "stat3-settings-page", in: self)
        defer { first.stop() }
        first.showSettings(page: .general)
        XCTAssertEqual(first.surfaces.settingsWindow?.selectedPage, .general)

        let second = AppController(files: files, machine: .appleSilicon)
        defer { second.stop() }
        second.showSettings()
        XCTAssertEqual(second.surfaces.settingsWindow?.selectedPage, .general)
    }

    private func makeController(popupEnabled: Bool) throws -> AppController {
        try UITestSupport.appController(prefix: "stat3-menu-tests", configure: { $0.popupEnabled = popupEnabled }, in: self).controller
    }
}

/// System Settings toolbar menu: thirteen deep links and language-tracked title.
@MainActor
final class SystemSettingsMenuTests: XCTestCase {
    func testEveryPaneKeepsTheVerifiedDeepLink() {
        XCTAssertEqual(SystemSettingsPane.allCases.count, 13)
        for pane in SystemSettingsPane.allCases {
            let url = try? XCTUnwrap(pane.url)
            XCTAssertTrue(url?.scheme == "x-apple.systempreferences" && url?.absoluteString == "x-apple.systempreferences:" + pane.rawValue)
        }
    }

    func testTheMenuListsEveryPaneWhenSystemSettingsExists() throws {
        guard SystemSettingsMenu.appIsInstalled else { throw XCTSkip("this machine has no System Settings app") }
        let menu = SystemSettingsMenu().makeMenu()
        XCTAssertEqual(menu.items.count, SystemSettingsPane.allCases.count)
        XCTAssertEqual(menu.items.map(\.title), SystemSettingsPane.allCases.map(\.title))
        for item in menu.items { XCTAssertTrue(item.isEnabled && item.representedObject is URL) }
    }

    func testMenuTitleFollowsActiveLanguage() {
        for language in [AppLanguage.english, .simplifiedChinese] {
            UITestSupport.withLanguage(language) { XCTAssertEqual(SystemSettingsMenu().makeMenu().title, L10n.shared.text("tool.systemSettings")) }
        }
    }
}
