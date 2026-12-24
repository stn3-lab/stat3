import AppKit
import Stat3Charts
import Stat3Model

/// Centralizes window presentation so UI tests never flash windows or steal focus on live desktops.
@MainActor
enum WindowPresentation {
    static let isTestHost: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil

    static func configure(_ window: NSWindow) {
        guard isTestHost else { return }
        (window.alphaValue, window.hasShadow, window.ignoresMouseEvents, window.animationBehavior) = (0, false, true, .none)
        window.collectionBehavior.insert(.ignoresCycle)
    }

    private(set) static var presentCount = 0

    static func present(_ window: NSWindow, makeKey: Bool = false, regardless: Bool = false, activateApp: Bool = false) {
        presentCount += 1
        configure(window)
        if isTestHost {
            if let app = NSApp, app.activationPolicy() != .accessory { app.setActivationPolicy(.accessory) }
            window.orderBack(nil)
            if makeKey { window.makeKey() }
            return
        }
        if makeKey && !regardless { window.makeKeyAndOrderFront(nil) }
        else {
            regardless ? window.orderFrontRegardless() : window.orderFront(nil)
            if makeKey { window.makeKey() }
        }
        if activateApp { NSApp.activate(ignoringOtherApps: true) }
    }
}

/// Shared visual environment key for rendered surfaces (menu bar, Dock tile, edge strip).
@MainActor
struct SurfaceRenderKey: Equatable {
    let theme: ColorTheme, chartStyle: ChartStyle, language: ResolvedLanguage, units: DisplayUnits
    let viewAppearance: NSAppearance.Name, appEffectiveAppearance: NSAppearance.Name?, appAppearance: NSAppearance.Name?
    let increaseContrast: Bool, backingScaleFactor: CGFloat

    static func current(for view: NSView, backingScaleFactor: CGFloat? = nil) -> SurfaceRenderKey {
        SurfaceRenderKey(
            theme: DS.theme, chartStyle: DS.chartStyle, language: L10n.shared.resolved, units: MetricFormatter.currentUnits,
            viewAppearance: view.effectiveAppearance.name, appEffectiveAppearance: NSApp?.effectiveAppearance.name,
            appAppearance: NSApp?.appearance?.name, increaseContrast: DS.Color.isHighContrast(for: view.effectiveAppearance),
            backingScaleFactor: backingScaleFactor ?? view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        )
    }
}

/// Drives every surface (menu-bar item, popup, edge strip, Dock tile, settings window) from one snapshot.
@MainActor
final class SurfacePresenter {
    let session: ConfigurationSession, mainMenu = MainMenu()
    private let machineSupport: MachineSupport
    var onToggle, onSettings, onEditPopup, onEditMenuBar, onVisibilityChange: (() -> Void)?
    var onEdgeStripMove: ((EdgeStripEdge, Double) -> Void)?

    private(set) lazy var statusItem = StatusItemController(
        onToggle: { [weak self] in self?.onToggle?() }, onSettings: { [weak self] in self?.onSettings?() },
        onEditPopup: { [weak self] in self?.onEditPopup?() }, onEditMenuBar: { [weak self] in self?.onEditMenuBar?() },
        onWillShowMenu: { [weak self] in self?.popup.close() }
    )
    private(set) lazy var popup: PopupController = {
        let controller = PopupController()
        controller.onAction = { [weak self] action in
            if case .visibilityDidChange = action { self?.onVisibilityChange?() }
        }
        return controller
    }()
    private(set) var edgeStripStorage: EdgeStripController?
    var edgeStrip: EdgeStripController {
        if let existing = edgeStripStorage { return existing }
        let created = EdgeStripController()
        created.onMove = { [weak self] edge, offset in self?.onEdgeStripMove?(edge, offset) }
        edgeStripStorage = created
        return created
    }
    private(set) var settingsWindow: SettingsWindowController?
    private(set) var statusItemUpdateCount = 0, dockUpdateCount = 0, dockDisplayCount = 0, themeApplyCount = 0
    private(set) var historySizeQueryCount = 0, menuBarWidthQueryCount = 0
    private var dockTile: DockTileView?, lastSnapshot: AppSnapshot = .empty, settingsNeedsSync = false
    private var lastMainMenuLanguage: ResolvedLanguage?
    private weak var installedMainMenu: NSMenu?
    var isSafeMode: Bool { !machineSupport.isSupported }
    var dockTileView: DockTileView? { dockTile }
    var isSettingsVisible: Bool { settingsWindow?.isWindowVisible == true }

    init(session: ConfigurationSession, machine: MachineSupport) {
        (self.session, self.machineSupport) = (session, machine)
    }

    var safeModeReason: String? {
        guard let key = machineSupport.reasonKey else { return nil }
        let format = L10n.shared.text(key)
        if case .intel = machineSupport { return String(format: format, machineSupport.machineName) }
        return format
    }

    func adopt(_ controller: SettingsWindowController) {
        (settingsWindow, settingsNeedsSync) = (controller, true)
        let upstream = controller.onAction
        controller.onAction = { [weak self, weak controller] action in
            upstream?(action)
            guard let self else { return }
            switch action {
            case .willShow:
                if self.settingsNeedsSync { self.syncSettingsWindow(self.lastSnapshot) }
            case .selectPage(let page):
                if let controller { self.applySettingsMetadata(to: controller, page: page) }
            case .visibilityDidChange:
                if controller?.isWindowVisible == false { self.settingsNeedsSync = true }
                self.onVisibilityChange?()
            default:
                break
            }
        }
    }

    /// One render pass across every surface for a changed snapshot.
    func update(_ snapshot: AppSnapshot) {
        lastSnapshot = snapshot
        popup.setSourceStopped(snapshot.storeError != nil)
        updateStatusItem(snapshot)
        if popup.isVisible { popup.update(snapshot) }
        withVisibleSettingsWindow {
            applySettingsMetadata(to: $0)
            $0.update(snapshot: snapshot, layout: nil)
        }
        if !isSafeMode {
            edgeStripStorage?.update(snapshot)
            updateDock(snapshot)
        }
    }

    func applySettings(_ snapshot: AppSnapshot, themeChanged: Bool = false, appearanceChanged: Bool = false, unitsChanged: Bool = false) {
        lastSnapshot = snapshot
        if themeChanged { applyThemeToSurfaces() }
        installMainMenuIfNeeded()
        statusItem.setVisible(session.settings.menuBarItemVisible)
        if appearanceChanged { refreshDisplayEnvironmentSurfaces(snapshot, applyTheme: !themeChanged, syncPopup: true) }
        else if popup.isVisible {
            popup.update(snapshot)
            if unitsChanged { popup.applyTheme() }
        }
        syncAmbientSurfaces(snapshot)
    }

    private func syncAmbientSurfaces(_ snapshot: AppSnapshot) {
        updateStatusItem(snapshot)
        syncEdgeStrip(snapshot)
        applyDockSetting(snapshot)
    }
    private func installMainMenuIfNeeded() {
        let language = L10n.shared.resolved
        guard NSApp.mainMenu == nil || NSApp.mainMenu !== installedMainMenu || lastMainMenuLanguage != language else { return }
        mainMenu.install()
        (installedMainMenu, lastMainMenuLanguage) = (NSApp.mainMenu, language)
    }
    func closeAll() {
        popup.close()
        edgeStripStorage?.close()
        settingsWindow?.close()
    }
    func setPaused(_ paused: Bool) {
        popup.setPaused(paused)
        if !isSafeMode { edgeStripStorage?.setPaused(paused) }
    }
    func setSuspendedForPower(_ suspended: Bool) {
        popup.setSuspendedForPower(suspended)
    }
    func clampOpenWindowsToScreens() {
        guard let window = settingsWindow?.window, window.isVisible else { return }
        let screens = ([NSScreen.main].compactMap { $0 } + NSScreen.screens).map(\.visibleFrame)
        if let clamped = AppController.clampedWindowFrame(window.frame, screens: screens), clamped != window.frame { window.setFrame(clamped, display: true) }
    }

    func closeActiveWindow(keyWindow: NSWindow? = NSApp.keyWindow) {
        if let keyWindow, keyWindow.isVisible {
            if keyWindow === popup.panel { return popup.close() }
            if keyWindow === popup.library { return popup.isEditing ? popup.endEditing() : keyWindow.close() }
            return keyWindow === settingsWindow?.window ? keyWindow.close() : keyWindow.performClose(nil)
        }
        if popup.isVisible { popup.close() }
        else if let window = settingsWindow?.window, window.isVisible { window.close() }
    }

    func surface(at point: NSPoint) -> SurfaceKind? {
        if let button = statusItem.button, let window = button.window,
           window.convertToScreen(button.convert(button.bounds, to: nil)).insetBy(dx: -6, dy: -6).contains(point) { return .menuBar }
        if !isSafeMode, session.settings.edgeStripEnabled, let window = edgeStripStorage?.window,
           window.frame.insetBy(dx: -10, dy: -10).contains(point) { return .edgeStrip }
        return nil
    }

    func highlightDropTarget(_ surface: SurfaceKind?) {
        statusItem.setDropHighlighted(surface == .menuBar)
        if !isSafeMode { edgeStripStorage?.setDropHighlighted(surface == .edgeStrip) }
    }

    func presentSettingsWindow(_ controller: SettingsWindowController, snapshot: AppSnapshot, page: SettingsWindowController.Page?, module: PopupModule?) {
        popup.close()
        let wasVisible = controller.window?.isVisible == true, targetPage = module != nil ? .modules : page
        (lastSnapshot, settingsNeedsSync, controller.snapshot) = (snapshot, false, snapshot)
        if !(targetPage.map { $0 != controller.selectedPage } == true && controller === settingsWindow) {
            applySettingsMetadata(to: controller, page: targetPage)
        }
        if !wasVisible {
            controller.markNeedsRebuild()
            if let window = controller.window,
               let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
                let frame = screen.visibleFrame, centered = frame.centered(size: window.frame.size)
                window.setFrame(AppController.clampedWindowFrame(centered, screens: [frame]) ?? centered, display: false)
            }
        }
        controller.showWindow(page: page, module: module, activateApp: true)
        clampOpenWindowsToScreens()
    }

    func rebuildLocalized(_ snapshot: AppSnapshot) {
        installMainMenuIfNeeded()
        if let reason = safeModeReason { popup.setSafeMode(reason) }
        syncSettingsWindow(snapshot, rebuild: true)
        if popup.isVisible { popup.rebuild(layout: session.configuration.layout(for: .popup) ?? SurfaceLayout(surface: .popup), snapshot: snapshot) }
        syncAmbientSurfaces(snapshot)
    }
    func themeDidChange(_ snapshot: AppSnapshot) {
        applyThemeToSurfaces()
        updateStatusItem(snapshot)
        updateDock(snapshot)
    }
    func displayEnvironmentDidChange(_ snapshot: AppSnapshot, syncSnapshot: Bool = false) {
        lastSnapshot = snapshot
        if syncSnapshot { popup.setSourceStopped(snapshot.storeError != nil) }
        updateStatusItem(snapshot)
        refreshDisplayEnvironmentSurfaces(snapshot, applyTheme: true, syncPopup: syncSnapshot, syncSettingsSnapshot: syncSnapshot)
        if !isSafeMode {
            if let strip = edgeStripStorage, strip.isVisible { strip.update(snapshot) }
            updateDock(snapshot)
        }
    }
    private func refreshDisplayEnvironmentSurfaces(_ snapshot: AppSnapshot, applyTheme: Bool, syncPopup: Bool, syncSettingsSnapshot: Bool = false) {
        if popup.isVisible {
            if syncPopup { popup.update(snapshot) }
            if applyTheme { popup.applyTheme() }
        }
        withVisibleSettingsWindow(clearSyncFlag: syncSettingsSnapshot) { controller in
            if syncSettingsSnapshot {
                applySettingsMetadata(to: controller)
                controller.snapshot = snapshot
            }
            controller.refreshDisplayEnvironment()
        }
        if applyTheme, !isSafeMode, let strip = edgeStripStorage, strip.isVisible { strip.applyTheme() }
    }
    private func withVisibleSettingsWindow(clearSyncFlag: Bool = true, _ update: (SettingsWindowController) -> Void) {
        guard let settingsWindow else { return }
        guard settingsWindow.isWindowVisible else { return settingsNeedsSync = true }
        if clearSyncFlag { settingsNeedsSync = false }
        update(settingsWindow)
    }
    private func refreshVisibleOrMark(_ controller: SettingsWindowController, rebuild: Bool) {
        controller.isWindowVisible ? (rebuild ? controller.rebuild() : controller.refreshInPlace()) : controller.markNeedsRebuild()
    }
    func syncSettingsWindow(_ snapshot: AppSnapshot, rebuild: Bool = false, refresh: Bool = false) {
        (lastSnapshot, settingsNeedsSync) = (snapshot, false)
        guard let controller = settingsWindow else { return }
        controller.snapshot = snapshot
        applySettingsMetadata(to: controller)
        if rebuild { refreshVisibleOrMark(controller, rebuild: true) }
        else if refresh, controller.isWindowVisible { controller.refreshInPlace() }
    }
    func refreshHistoryInfo(clearFailed: Bool? = nil, rebuild: Bool = true) {
        guard let controller = settingsWindow else { return }
        (controller.historyDatabasePath, controller.historyDatabaseSize) = (session.historyDatabasePath, session.historyDatabaseSize)
        if let clearFailed { controller.historyClearFailed = clearFailed }
        if rebuild { refreshVisibleOrMark(controller, rebuild: false) }
    }

    func updateStatusItem(_ snapshot: AppSnapshot) {
        guard session.settings.menuBarItemVisible else { return }
        statusItemUpdateCount += 1
        if let reason = safeModeReason {
            return statusItem.setSafeMode(badge: "Stat3", tooltip: L10n.shared.text("state.unsupported") + " · " + reason)
        }
        statusItem.update(snapshot: snapshot, layout: session.configuration.layout(for: .menuBar),
                          gap: session.settings.menuBarSpacing.gap, monochrome: session.settings.menuBarMonochrome)
    }

    private func syncDockAppearance(_ view: DockTileView) {
        if view.appearance?.name != NSApp.effectiveAppearance.name { view.appearance = NSApp.effectiveAppearance }
    }

    func applyDockSetting(_ snapshot: AppSnapshot) {
        // Keep `.regular` when the menu-bar item is hidden so the app remains reachable.
        let settings = session.settings, dockEnabled = !isSafeMode && settings.dockTileEnabled
        let policy: NSApplication.ActivationPolicy = (!WindowPresentation.isTestHost && (dockEnabled || !settings.menuBarItemVisible)) ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
        let view = dockEnabled ? (dockTile ?? DockTileView(frame: DS.Metrics.dockTileBounds)) : nil
        dockTile = view
        if let view { syncDockAppearance(view) }
        if NSApp.dockTile.contentView !== view {
            NSApp.dockTile.contentView = view
            if let view { view.invalidateDisplayCache() } else { NSApp.dockTile.display() }
        }
        updateDock(snapshot)
    }

    private func applyThemeToSurfaces() {
        themeApplyCount += 1
        popup.applyTheme()
        edgeStripStorage?.applyTheme()
    }

    private func applySettingsMetadata(to controller: SettingsWindowController, page: SettingsWindowController.Page? = nil) {
        let activePage = page ?? controller.selectedPage
        (controller.currentConfiguration, controller.declarationsDirectory, controller.declarationRejected) =
            (session.configuration, session.declarationsDirectory, session.declarationRejected)
        if activePage == .diagnostics {
            historySizeQueryCount += 1
            (controller.historyDatabasePath, controller.historyDatabaseSize) = (session.historyDatabasePath, session.historyDatabaseSize)
        }
        if activePage == .menuBar || activePage == .diagnostics {
            menuBarWidthQueryCount += 1
            let measurement = statusItem.availableMenuBarWidth()
            controller.menuBarAvailableWidth = measurement?.width
            if let measurement { controller.menuBarAreaEstimated = measurement.estimated }
        }
    }

    private func syncEdgeStrip(_ snapshot: AppSnapshot) {
        let s = session.settings
        guard !isSafeMode, s.edgeStripEnabled else { return edgeStripStorage?.close() ?? () }
        edgeStrip.setPaused(s.collectionPaused)
        edgeStrip.setVisible(true, layout: session.configuration.layout(for: .edgeStrip), snapshot: snapshot,
                             edge: s.edgeStripEdge, offset: s.edgeStripOffset, display: s.edgeStripDisplay,
                             displayIdentifier: s.edgeStripDisplayID, autoHideInFullScreen: s.autoHideInFullScreen)
    }

    private func updateDock(_ snapshot: AppSnapshot) {
        guard !isSafeMode, session.settings.dockTileEnabled, let view = dockTile,
              let layout = session.configuration.layout(for: .dock), !layout.cards.isEmpty else { return }
        dockUpdateCount += 1
        syncDockAppearance(view)
        if view.updateDockTile(.resolve(layout: layout, settings: session.settings, snapshot: snapshot)) { dockDisplayCount += 1 }
    }
}

/// Application menu bar providing standard window/editing shortcuts (⌘W, ⌘X/C/V/A, ⌘M, ⌘,).
@MainActor
final class MainMenu: NSObject {
    var onSettings: () -> Void = {}, onEditMenuBar: () -> Void = {}, onCloseWindow: () -> Void = {}, onMinimize: () -> Void = {}

    func install() {
        let menu = make()
        (NSApplication.shared.mainMenu, NSApplication.shared.windowsMenu) = (menu, menu.items.last?.submenu)
    }

    func make() -> NSMenu {
        let main = NSMenu()
        func submenu(_ titleKey: LocalizationKey? = nil, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(), sub = titleKey.map { NSMenu(title: L10n.shared.text($0)) } ?? NSMenu()
            items.forEach(sub.addItem)
            holder.submenu = sub
            main.addItem(holder)
        }
        func item(_ key: LocalizationKey, _ keyEquivalent: String, tag: Int? = nil, action: Selector = #selector(trigger(_:))) -> NSMenuItem {
            let entry = NSMenuItem(title: L10n.shared.text(key), action: action, keyEquivalent: keyEquivalent)
            if let tag { (entry.target, entry.tag) = (self, tag) }
            return entry
        }
        submenu(nil, [item("menu.settings", ",", tag: 0), item("menu.editMenuBar", "e", tag: 1), .separator(),
                      item("menu.hide", "h", action: #selector(NSApplication.hide(_:))), item("menu.quit", "q", action: #selector(NSApplication.terminate(_:)))])
        // Explicit target: in a menu-bar app the key window may not be the active surface.
        submenu("menu.file", [item("menu.closeWindow", "w", tag: 2)])
        submenu("menu.edit", [item("menu.cut", "x", action: #selector(NSText.cut(_:))), item("menu.copy", "c", action: #selector(NSText.copy(_:))),
                              item("menu.paste", "v", action: #selector(NSText.paste(_:))), item("menu.selectAll", "a", action: #selector(NSText.selectAll(_:)))])
        submenu("menu.window", [item("menu.minimize", "m", tag: 3)])
        return main
    }

    @objc private func trigger(_ sender: NSMenuItem) {
        let handlers = [onSettings, onEditMenuBar, onCloseWindow, onMinimize]
        if handlers.indices.contains(sender.tag) { handlers[sender.tag]() }
    }
}
