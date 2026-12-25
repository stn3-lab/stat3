import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

enum SettingsAction {
    case applyBackup(ConfigurationBackup)
    case resetConfiguration
    case clearHistory
    case installLocalAIPreset
    case selectPage(SettingsWindowController.Page)
    case editPopup
    case updateLayout(SurfaceLayout)
    case previewSettings(UserSettings)
    case willShow
    case visibilityDidChange
}

/// Confirmation copy for an explicit destructive action triggered by the user.
struct DestructiveConfirmation: Equatable {
    let title: String, message: String, confirmTitle: String, cancelTitle: String
}

/// The settings window: a full-height 208pt sidebar, a 640pt reading column inside a scroll view,
/// and grouped plates with 44pt rows.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    enum Page: String, CaseIterable, PrefixedTitleKey {
        case overview, menuBar, popup, edgeStrip, dock, modules, diagnostics, general

        static let titleKeyPrefix = "settings.page"
        var symbol: String { meta.symbol }
        var meta: (symbol: String, group: LocalizationKey) {
            switch self {
            case .overview: ("square.grid.2x2", "settings.group.surfaces")
            case .menuBar: ("menubar.rectangle", "settings.group.surfaces")
            case .popup: ("macwindow", "settings.group.surfaces")
            case .edgeStrip: ("rectangle.portrait.and.arrow.right", "settings.group.surfaces")
            case .dock: ("dock.rectangle", "settings.group.surfaces")
            case .modules: ("square.stack.3d.up", "settings.group.data")
            case .diagnostics: ("stethoscope", "settings.group.data")
            case .general: ("gearshape", "settings.group.app")
            }
        }
    }

    private static let navWidth: CGFloat = 208, windowMinWidth: CGFloat = navWidth + 560
    private(set) var settings: UserSettings
    var historyPolicy = RetentionPolicy(), snapshot: AppSnapshot = .empty, currentConfiguration = Configuration(layouts: [])
    var declarationRejected: [DeclarationRejection] = [], menuBarAvailableWidth: CGFloat?, menuBarAreaEstimated = false
    var loginItemService: LoginItemService = NoopLoginItemService(), declarationsDirectory: URL?
    var historyDatabasePath: String?, historyDatabaseSize: Int64?, historyClearFailed = false
    var backupStatus: LocalizationKey?, localAIPresetStatus: LocalAIPresetStatus?
    var pasteboard: NSPasteboard = .general, copyText: ((String, NSPasteboard) -> Bool)?
    var onAction: ((SettingsAction) -> Void)?
    /// Test hook for destructive action confirmation; `nil` presents a modal sheet in production.
    var confirmDestructiveAction: ((DestructiveConfirmation, NSWindow?, @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Injectable hook for macOS Reduce Transparency; defaults to the live workspace setting.
    var isReduceTransparencyEnabled: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    private let onChange: (UserSettings) -> Void
    private var isClosing = false, needsRebuild = false, sidebarHost: AccessibleMaterialView?, sidebar: SettingsSidebar?, lastScrollOrigin: NSPoint = .zero
    private(set) var selectedPage: Page = .overview, openModule: PopupModule?, pageView: SettingsPageView?, scroll: NSScrollView?
    private(set) var pageBuildCount = 0
    var isWindowVisible: Bool { !isClosing && window?.isVisible == true }

    init(settings: UserSettings, initialPage: Page = .overview, onChange: @escaping (UserSettings) -> Void) {
        (self.settings, self.selectedPage, self.onChange) = (settings, initialPage, onChange)
        let window = TabLoopWindow(
            contentRect: NSRect(x: 0, y: 0, width: 848, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        (window.isReleasedWhenClosed, window.titleVisibility, window.titlebarAppearsTransparent) = (false, .hidden, true)
        (window.backgroundColor, window.minSize) = (DS.Color.settingsWindowBackground, NSSize(width: Self.windowMinWidth, height: 520))
        [NSWindow.ButtonType.miniaturizeButton, .zoomButton].forEach { window.standardWindowButton($0)?.isEnabled = false }
        window.center()
        WindowPresentation.configure(window)
        super.init(window: window)
        window.delegate = self
        buildShell()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("SettingsWindowController is created in code") }

    override func showWindow(_ sender: Any?) { showWindow(page: nil, module: nil, activateApp: false) }

    func showWindow(page: Page?, module: PopupModule? = nil, activateApp: Bool = false) {
        isClosing = false
        var targetChanged = false
        if let targetPage = module != nil ? .modules : page {
            let targetModule = targetPage == .modules ? module : openModule
            targetChanged = commitSelectedPage(targetPage) || targetModule != openModule
            openModule = targetModule
            if targetChanged { lastScrollOrigin = .zero }
        }
        onAction?(.willShow)
        let rebuiltShell = ensureShell()
        if !rebuiltShell, targetChanged { show(page: selectedPage, scrollOrigin: nil) }
        if let window { WindowPresentation.present(window, makeKey: true, activateApp: activateApp) }
        if !rebuiltShell, !targetChanged { refreshPageIfPossible() }
        onAction?(.visibilityDidChange)
    }

    @discardableResult
    private func commitSelectedPage(_ page: Page) -> Bool {
        let changed = page != selectedPage
        if changed, window?.firstResponder is NSTextView { window?.makeFirstResponder(nil) }
        selectedPage = page
        if settings.settingsPage != page.rawValue { settings.settingsPage = page.rawValue }
        if changed { onAction?(.selectPage(page)) }
        return changed
    }

    func windowWillClose(_ notification: Notification) {
        (isClosing, needsRebuild) = (true, false)
        pageView?.closeMetricPickerPopover()
        window?.initialFirstResponder = nil
        window?.makeFirstResponder(nil)
        [pageView as NSView?, sidebar, sidebar?.superview, window?.contentView].compactMap { $0 }.forEach { $0.subviews.forEach { $0.removeFromSuperview() } }
        scroll?.documentView = nil
        (scroll, sidebarHost, sidebar, pageView, lastScrollOrigin) = (nil, nil, nil, nil, .zero)
        window?.contentView = NSView(frame: .zero)
        onAction?(.visibilityDidChange)
    }

    func windowDidBecomeKey(_ notification: Notification) { refreshPageIfPossible() }
    func windowDidChangeOcclusionState(_ notification: Notification) { refreshPageIfPossible() }
    func windowDidChangeBackingProperties(_ notification: Notification) { refreshDisplayEnvironment() }
    func windowDidResize(_ notification: Notification) { if window?.inLiveResize != true { reflowForWidthChange() } }
    func windowDidEndLiveResize(_ notification: Notification) { reflowForWidthChange() }

    /// A hidden, miniaturized, or occluded window does not paint; headless XCTest windows always
    /// repaint while visible so live-update tests can verify offscreen state.
    static func shouldRepaint(_ window: NSWindow?) -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return WindowPresentation.isTestHost || window.occlusionState.contains(.visible)
    }

    private var currentScrollOrigin: NSPoint { scroll?.contentView.bounds.origin ?? lastScrollOrigin }
    private var contentWidth: CGFloat { max(Self.windowMinWidth - Self.navWidth, scroll?.contentView.bounds.width ?? DS.Metrics.settingsContentMaxWidth) }

    @discardableResult
    private func ensureShell() -> Bool {
        guard pageView == nil || needsRebuild else { return false }
        buildShell()
        return true
    }
    private func reflowForWidthChange() { if let pageView, abs(pageView.bounds.width - contentWidth) > 0.5 { show(page: selectedPage, scrollOrigin: currentScrollOrigin) } }
    func markNeedsRebuild() { needsRebuild = true }
    func rebuild() {
        lastScrollOrigin = currentScrollOrigin
        buildShell()
    }

    func refreshDisplayEnvironment(refreshPage: Bool = true) {
        (sidebarHost ?? sidebar?.superview as? AccessibleMaterialView)?.applyAccessibilityTransparency()
        window?.contentView?.forEachDescendant { view in
            if view.superview !== sidebar { (view as? LibraryChromeButton)?.refreshAppearance() }
            view.needsDisplay = true
        }
        if refreshPage { refreshPageIfPossible() }
    }

    func update(snapshot: AppSnapshot, layout: SurfaceLayout?) {
        self.snapshot = snapshot
        if let layout { currentConfiguration.setLayout(layout) }
        refreshPageIfPossible()
    }

    private func refreshPageIfPossible() {
        guard Self.shouldRepaint(window), pageView?.isDraggingChecklist != true, pageView != nil else { return }
        onAction?(.willShow)
        if needsRebuild { rebuild() } else { refreshInPlace() }
    }

    func refreshInPlace() {
        guard let pageView else { return }
        let saved = captureFocus(), rebuilt = pageView.refresh()
        finishPageLayout(scrollOrigin: currentScrollOrigin, rebuildsKeyViewLoop: rebuilt)
        if rebuilt { restoreFocus(saved) }
    }

    private func buildShell() {
        guard let window else { return }
        needsRebuild = false
        pageView?.closeMetricPickerPopover()
        let saved = captureFocus(), sidebar = SettingsSidebar(selected: selectedPage)
        sidebar.onSelect = { [weak self] in self?.select($0) }
        let sidebarHost = AccessibleMaterialView(
            frame: NSRect(x: 0, y: 0, width: Self.navWidth, height: 640), material: .sidebar, blendingMode: .withinWindow,
            activeState: .followsWindowActiveState, delegatesReduceTransparencyBacking: true,
            reduceTransparency: { [weak self] in self?.isReduceTransparencyEnabled() ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
            onReduceTransparencyChange: { [weak sidebar] reduced in
                guard let sidebar else { return }
                sidebar.withAppearance { sidebar.layer?.backgroundColor = (reduced ? DS.Color.settingsSidebarReducedBackground : DS.Color.settingsSidebarScrim).cgColor }
                sidebar.refreshAppearance()
            },
            hosting: sidebar
        )
        sidebarHost.autoresizingMask = [.height]
        let page = SettingsPageView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.settingsContentMaxWidth, height: 640))
        page.controller = self
        let scroll = makeOverlayScrollView(frame: NSRect(x: Self.navWidth, y: 0, width: page.frame.width, height: 640), document: page)
        scroll.automaticallyAdjustsContentInsets = false
        (self.sidebarHost, self.sidebar, self.scroll, self.pageView) = (sidebarHost, sidebar, scroll, page)
        window.contentView = SettingsShellView(frame: NSRect(x: 0, y: 0, width: 848, height: 640),
                                               sidebarHost: sidebarHost, sidebar: sidebar, scroll: scroll, navWidth: Self.navWidth)
        show(page: selectedPage, scrollOrigin: lastScrollOrigin)
        restoreFocus(saved)
    }

    func select(_ page: Page) {
        ensureShell()
        let changesModule = page == .modules && openModule != nil
        if page == .modules { openModule = nil }
        if page == selectedPage, !changesModule { refreshInPlace() } else { show(page: page, scrollOrigin: nil) }
    }

    func selectModule(_ module: PopupModule?) {
        ensureShell()
        openModule = module
        show(page: .modules, scrollOrigin: nil)
    }

    func setBackupStatus(_ status: LocalizationKey?) {
        backupStatus = status
        select(.general)
    }

    /// Applies `UserSettings` mutated outside Settings (e.g. popup pause, edge-strip drag) without re-firing `onChange`.
    func syncSettings(_ updated: UserSettings, deferLanguageRebuild: Bool = false) {
        if updated != settings { applySettings(updated, notify: false, deferLanguageRebuild: deferLanguageRebuild) }
    }

    /// Updates live UI surfaces for a continuous control (e.g. slider drag) without committing to disk until mouse-up.
    func previewSettings(_ updated: UserSettings) {
        settings = updated
        onAction?(.previewSettings(updated))
        if Self.shouldRepaint(window), pageView != nil { refreshInPlace() }
    }

    func applySettings(_ updated: UserSettings, notify: Bool = true, deferLanguageRebuild: Bool = false) {
        let previous = settings
        settings = updated
        if notify { onChange(updated) }
        if DS.chartStyle != updated.chartStyle { DS.chartStyle = updated.chartStyle }
        let appearanceChanged = previous.appearance != updated.appearance, languageChanged = previous.language != updated.language
        let needsStructuralRebuild = selectedPage == .modules || previous.theme != updated.theme || languageChanged
        guard notify || (Self.shouldRepaint(window) && pageView != nil) else {
            if needsStructuralRebuild || appearanceChanged { needsRebuild = true }
            return
        }
        if appearanceChanged { refreshDisplayEnvironment(refreshPage: false) }
        // `AppController` queues `rebuildLocalized` asynchronously on language change; skip a duplicate sync rebuild.
        if languageChanged, notify || deferLanguageRebuild { return }
        if needsStructuralRebuild { show(page: selectedPage, scrollOrigin: currentScrollOrigin) } else { refreshInPlace() }
    }

    func applyLayout(_ updated: SurfaceLayout) {
        currentConfiguration.setLayout(updated)
        onAction?(.updateLayout(updated))
        refreshInPlace()
    }

    private func show(page: Page, scrollOrigin: NSPoint?) {
        let saved = captureFocus()
        commitSelectedPage(page)
        sidebar?.selected = page
        sidebar?.refreshLanguage()
        window?.title = L10n.shared.text("settings.title")
        pageBuildCount += 1
        pageView?.frame.size.width = contentWidth
        pageView?.show()
        finishPageLayout(scrollOrigin: scrollOrigin)
        restoreFocus(saved)
    }

    private func finishPageLayout(scrollOrigin: NSPoint?, rebuildsKeyViewLoop: Bool = true) {
        let target = NSRect(x: 0, y: 0, width: contentWidth, height: max(640, pageView?.contentHeight ?? 640))
        let resized = pageView.map { $0.frame != target } ?? false
        if resized { pageView?.frame = target }
        lastScrollOrigin = NSPoint(x: 0, y: clamp(scrollOrigin?.y ?? 0, 0, max(0, target.height - (scroll?.contentView.bounds.height ?? 640))))
        if let scroll, scroll.contentView.bounds.origin != lastScrollOrigin {
            scroll.contentView.scroll(to: lastScrollOrigin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if rebuildsKeyViewLoop { window?.installFocusableKeyViewLoop(in: [sidebar as NSView?, pageView as NSView?].compactMap { $0 }) }
        if resized { pageView?.layoutSubtreeIfNeeded() }
    }

    // MARK: - Focus & key-view loop (structural rebuilds only)

    private struct FocusAnchor { let action: Selector, tag: Int, kind: ObjectIdentifier, selectedRange: NSRange?, ordinal: Int }

    private func matchingControls(action: Selector, tag: Int, kind: ObjectIdentifier, in content: NSView) -> [NSControl] {
        var matches: [NSControl] = []
        content.forEachDescendant(skippingHidden: true) {
            if let c = $0 as? NSControl, c.action == action, c.tag == tag, ObjectIdentifier(type(of: c)) == kind { matches.append(c) }
        }
        return matches
    }
    private func captureFocus() -> FocusAnchor? {
        guard let content = window?.contentView else { return nil }
        let editor = window?.firstResponder as? NSTextView
        guard let control = (window?.firstResponder as? NSControl) ?? (editor?.delegate as? NSControl), let action = control.action else { return nil }
        let kind = ObjectIdentifier(type(of: control))
        return matchingControls(action: action, tag: control.tag, kind: kind, in: content).firstIndex { $0 === control }.map {
            FocusAnchor(action: action, tag: control.tag, kind: kind, selectedRange: editor?.selectedRange(), ordinal: $0)
        }
    }
    private func restoreFocus(_ anchor: FocusAnchor?) {
        guard let anchor, let content = window?.contentView else { return }
        let matches = matchingControls(action: anchor.action, tag: anchor.tag, kind: anchor.kind, in: content)
        guard matches.indices.contains(anchor.ordinal) else { return }
        let target = matches[anchor.ordinal]
        window?.makeFirstResponder(target)
        guard let range = anchor.selectedRange, let editor = (target.currentEditor() as? NSTextView) ?? (window?.firstResponder as? NSTextView) else { return }
        let length = (editor.string as NSString).length, location = clamp(range.location, 0, length)
        editor.selectedRange = NSRange(location: location, length: min(range.length, max(0, length - location)))
    }
}

@MainActor
private final class SettingsShellView: FlippedLeafView {
    private let sidebarHost: NSView, sidebar: SettingsSidebar, scroll: NSScrollView, navWidth: CGFloat

    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { if userInterfaceLayoutDirection != oldValue { needsLayout = true } } }
    init(frame: NSRect, sidebarHost: NSView, sidebar: SettingsSidebar, scroll: NSScrollView, navWidth: CGFloat) {
        (self.sidebarHost, self.sidebar, self.scroll, self.navWidth) = (sidebarHost, sidebar, scroll, navWidth)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        [sidebarHost, scroll].forEach(addSubview)
    }
    override func layout() {
        super.layout()
        sidebarHost.frame = mirror(NSRect(x: 0, y: 0, width: navWidth, height: bounds.height))
        scroll.frame = mirror(NSRect(x: navWidth, y: 0, width: max(0, bounds.width - navWidth), height: bounds.height))
        [sidebarHost, sidebar].forEach(syncDirection(to:))
        sidebar.needsLayout = true
    }
    override func draw(_ dirtyRect: NSRect) { Schematic.fillRect(bounds, color: DS.Color.settingsWindowBackground) }
}

// MARK: - Sidebar

@MainActor
private final class SettingsSidebar: FlippedLeafView {
    private static let brandIconImage = AppIcon.image(size: 27)
    private typealias Section = (key: LocalizationKey, label: NSTextField, items: [(page: SettingsWindowController.Page, button: SelectableRowButton)])

    var selected: SettingsWindowController.Page { didSet { if selected != oldValue { sections.forEach { $0.items.forEach { $0.button.isSelected = $0.page == selected } } } } }
    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { if userInterfaceLayoutDirection != oldValue { needsLayout = true } } }
    var onSelect: ((SettingsWindowController.Page) -> Void)?
    private let brandIcon = NSImageView(), brandLabel = makeSettingsLabel("Stat3", font: DS.Font.cardTitle)
    private var sections: [Section] = [], renderedLanguage = L10n.shared.resolved
    private var allButtons: [SelectableRowButton] { sections.flatMap { $0.items.map(\.button) } }

    init(selected: SettingsWindowController.Page) {
        self.selected = selected
        super.init(frame: .zero)
        (wantsLayer, brandIcon.image) = (true, Self.brandIconImage)
        brandLabel.sizeToFit()
        [brandIcon, brandLabel].forEach(addSubview)
        for page in SettingsWindowController.Page.allCases {
            if sections.last?.key != page.meta.group {
                let label = makeSettingsLabel(L10n.shared.text(page.meta.group), font: DS.Font.sectionHeader, color: DS.Color.secondaryLabel)
                addSubview(label)
                sections.append((page.meta.group, label, []))
            }
            let button = SelectableRowButton(
                id: page.rawValue, title: .localized(page.titleKey), icon: .symbol(page.symbol), cornerRadius: 7,
                selectedFill: { DS.Color.settingsSidebarSelectedFill }, selectedRim: { DS.Color.settingsSidebarSelectedRim },
                stepsFocusOnArrows: true, isSelected: page == selected, onPress: { [weak self] in self?.onSelect?(page) }
            )
            addSubview(button)
            sections[sections.count - 1].items.append((page, button))
        }
    }
    func refreshAppearance() {
        allButtons.forEach { $0.refreshAppearance() }
        markForDisplayRecursively()
    }
    func refreshLanguage() {
        let current = L10n.shared.resolved
        guard current != renderedLanguage else { return }
        renderedLanguage = current
        sections.forEach { $0.label.stringValue = L10n.shared.text($0.key) }
        allButtons.forEach { $0.refreshAppearance() }
    }
    override func layout() {
        super.layout()
        let lead = TextDraw.leadingAlignment(isRTL: isRTL), brandSize = brandLabel.fittingSize
        (brandIcon.frame, brandLabel.alignment) = (mirror(NSRect(x: 13.5, y: 37.5, width: 27, height: 27)), lead)
        brandLabel.frame = mirror(NSRect(x: 46, y: 43, width: brandSize.width, height: brandSize.height))
        var y: CGFloat = 76
        let inset: CGFloat = 10, width = max(0, bounds.width - 2 * inset), rowHeight: CGFloat = 30
        for (offset, section) in sections.enumerated() {
            if offset > 0 { y += 17 }
            (section.label.alignment, section.label.frame) = (lead, mirror(NSRect(x: inset + 8, y: y, width: max(0, width - 8), height: 13)))
            y += 14
            for item in section.items {
                syncDirection(to: item.button)
                item.button.frame = NSRect(x: inset, y: y, width: width, height: rowHeight)
                y += rowHeight + 1
            }
        }
    }
}
