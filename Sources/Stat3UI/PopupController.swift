import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

enum PopupAction {
    case updateLayout(SurfaceLayout)
    case requestEdit
    case requestSettings
    case requestPause
    case openProcessMonitor
    case openNetworkSettings
    case updateToolRow(ToolRow)
    case updateHistoryWindow(PopupModule, HistoryWindow)
    case updatePanelRows(module: PopupModule, order: [String], hidden: [String])
    case moveSlotToSurface(UUID, SurfaceKind)
    case changeDropTarget(SurfaceKind?)
    case visibilityDidChange
}

@MainActor
struct PopupDataSource {
    var moduleSettings: (PopupModule) -> ModulePanelSettings = { .default(for: $0) }
    var combineProcesses: () -> Bool = { false }
    var toolRow: () -> ToolRow = { .factory }
    var historyWindowAvailability: (HistoryWindow) -> Bool = { _ in true }
    var history: (([MetricRef], HistoryWindow) async -> ChartReading)?
    var processes: (() async -> [ProcessSample]?)?
    var surfaceAtPoint: (NSPoint) -> SurfaceKind? = { _ in nil }
}

@MainActor
final class PopupController {
    let panel: PopupPanel, panels = PopupPanels()
    private(set) var content: PopupContentView?, rows: [PopupCardEntry] = [], currentLayout: SurfaceLayout?
    private(set) var navigationMode: PopupNavigationMode = .dualColumn, drilledModule: PopupModule?, drilldown: PopupDrilldownView?
    private(set) var selectedCardIndex: Int?, safeModeReason: String?
    nonisolated(unsafe) private(set) var keyMonitor: Any?
    private(set) var undoStack: [SurfaceLayout] = [], redoStack: [SurfaceLayout] = []
    private(set) var lastSnapshot: AppSnapshot = .empty, isEditing = false, isPaused = false, isSuspendedForPower = false, libraryScopeModule: PopupModule?, library: ControlLibraryWindow?
    private var sourceStopped = false, libraryVisible = false, isClosing = false
    private var drilledMetricCard: Card?, drilldownHistoryWindow: HistoryWindow = .hour
    private weak var anchorButton: NSStatusBarButton?
    private let drilldownHistory = HistoryFetchScheduler(), observers = ObserverBag()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var processPrewarmTask: Task<Void, Never>? { panels.processPrewarmTask }

    var dataSource = PopupDataSource()
    var onAction: ((PopupAction) -> Void)?

    init() {
        panel = PopupPanel.makeFloating(size: NSSize(width: DS.Metrics.popupWidth, height: 200), allowsKey: true, hidesOnDeactivate: false, becomesKeyOnlyIfNeeded: false)
        (panel.acceptsMouseMovedEvents, panel.onCancel, panels.owner) = (true, { [weak self] in self?.close() }, self)
        observers.add(NSWindow.didResignKeyNotification, object: panel) { [weak self] in self?.dismissForFocusLoss() }
        observers.add(NSWindow.willCloseNotification, object: panel) { [weak self] in self?.didClose() }
        observers.add(NSApplication.didResignActiveNotification) { [weak self] in self?.dismissForFocusLoss() }
        observers.observeScreenParameters(workspaceCenter: NSWorkspace.shared.notificationCenter) { [weak self] in self?.screenOrSpaceDidChange() }
    }
    deinit {
        drilldownHistory.task?.cancel()
        panels.processPrewarmTask?.cancel()
        panels.processTask?.cancel()
        if let monitor = keyMonitor {
            nonisolated(unsafe) let target = monitor
            runOnMain { NSEvent.removeMonitor(target) }
        }
    }

    var isVisible: Bool { !isClosing && panel.isVisible }
    func toggle(layout: SurfaceLayout, snapshot: AppSnapshot, button: NSStatusBarButton?) {
        if panel.isVisible { return close() }
        isEditing = false
        show(layout: layout, snapshot: snapshot, button: button)
    }
    func setNavigationMode(_ mode: PopupNavigationMode) { updateState(\.navigationMode, to: mode) { clearNavigation() } }
    func present(layout: SurfaceLayout, snapshot: AppSnapshot) {
        (currentLayout, lastSnapshot) = (layout, snapshot)
        clearNavigation(closePanels: false)
        build()
    }
    func show(layout: SurfaceLayout, snapshot: AppSnapshot, button: NSStatusBarButton?) {
        (anchorButton, isClosing) = (button, false)
        present(layout: layout, snapshot: snapshot)
        position()
        WindowPresentation.present(panel, makeKey: true, activateApp: true)
        if keyMonitor == nil { keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.handleKey(e) == true ? nil : e } }
        panels.prewarmProcesses()
        onAction?(.visibilityDidChange)
    }
    func beginEditing(layout: SurfaceLayout, snapshot: AppSnapshot, button: NSStatusBarButton?) {
        guard safeModeReason == nil else { return }
        (isEditing, libraryScopeModule, undoStack, redoStack) = (true, nil, [], [])
        clearNavigation()
        panel.isVisible ? rebuildAndPosition(layout: layout, snapshot: snapshot, button: button) : show(layout: layout, snapshot: snapshot, button: button)
        showLibrary()
    }
    func endEditing() {
        guard isEditing else { return }
        teardownSession(keepKeyMonitor: true)
        rebuildAndPosition()
        WindowPresentation.present(panel, makeKey: true)
    }
    func setSourceStopped(_ stopped: Bool) {
        if sourceStopped != stopped {
            sourceStopped = stopped
            content?.sourceStopped = stopped
        }
    }
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        content?.setPaused(paused)
        if paused { panels.stopProcesses(prewarm: true, clearCache: true) }
        if drilldown == nil { rebuildAndPosition(ifVisible: true) }
        guard !paused, !isSuspendedForPower, safeModeReason == nil else { return }
        if panels.hasSecondary { panels.startProcessRefresh() }
        else if let modulePanel = drilldown?.panel, panel.isVisible { panels.refreshDrilldownProcesses(modulePanel, force: true) }
    }
    func setSuspendedForPower(_ suspended: Bool) {
        guard isSuspendedForPower != suspended else { return }
        isSuspendedForPower = suspended
        if suspended {
            panels.stopProcesses(prewarm: true)
            return
        }
        guard !isPaused, safeModeReason == nil else { return }
        if panels.hasSecondary { panels.startProcessRefresh() }
        else if let modulePanel = drilldown?.panel, panel.isVisible { panels.refreshDrilldownProcesses(modulePanel, force: true) }
    }
    func setSafeMode(_ reason: String?) { updateState(\.safeModeReason, to: reason) { if reason != nil { teardownSession(keepKeyMonitor: true) } } }
    private func updateState<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<PopupController, T>, to value: T, afterChange: () -> Void) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
        afterChange()
        rebuildAndPosition(ifVisible: true)
    }
    func update(_ snapshot: AppSnapshot) {
        let libraryChanged = libraryVisible && (
            (libraryScopeModule == nil && ControlLibraryItem.externalCardPresets(in: lastSnapshot) != ControlLibraryItem.externalCardPresets(in: snapshot))
            || (libraryScopeModule == .sensors && lastSnapshot.fanIndices != snapshot.fanIndices)
        )
        lastSnapshot = snapshot
        if let modulePanel = drilldown?.panel {
            modulePanel.update(snapshot)
            panels.refreshDrilldownProcesses(modulePanel)
        } else if let drill = drilldown, let historyView = drill.historyView, let metricCard = drilledMetricCard {
            let info = PopupDrilldownView.metricContext(for: metricCard, snapshot: snapshot)
            drill.setTitle(info.title)
            historyView.title = info.title
            if dataSource.history != nil {
                historyView.unavailableReasonText = info.unavailable
                refreshDrilldownHistory(for: info.refs, window: drilldownHistoryWindow)
            } else { drill.applyMetricReading(info.live, unavailable: info.unavailable) }
        } else if let content {
            let oldHeight = content.contentSize.height
            content.diskSettings = currentDiskSettings
            content.update(snapshot)
            if content.contentSize.height != oldHeight {
                content.needsLayout = true
                reclampForActiveScreen()
                content.layoutSubtreeIfNeeded()
                position()
            }
        }
        panels.update(snapshot)
        guard libraryVisible else { return }
        if libraryChanged { refreshLibraryItems() }
        syncLibrarySnapshot(snapshot)
    }
    func applyTheme() {
        content?.refreshTheme()
        drilldown?.applyTheme()
        panels.secondaryView?.markForDisplayRecursively()
        if libraryVisible { syncLibrarySnapshot(lastSnapshot) }
    }
    func close() {
        teardownSession()
        clearViews()
        (library, lastSnapshot, panel.contentView) = (nil, .empty, NSView(frame: .zero))
        panel.close()
    }
    func rebuild(layout: SurfaceLayout, snapshot: AppSnapshot) { rebuildAndPosition(layout: layout, snapshot: snapshot, ifVisible: true) }
    private func rebuildAndPosition(layout: SurfaceLayout? = nil, snapshot: AppSnapshot? = nil, button: NSStatusBarButton? = nil, ifVisible: Bool = false) {
        guard !ifVisible || panel.isVisible else { return }
        if let layout { currentLayout = layout }
        if let snapshot { lastSnapshot = snapshot }
        guard currentLayout != nil else { return }
        build()
        position(under: button)
    }
    private func teardownSession(keepKeyMonitor: Bool = false) {
        content?.finishDrag()
        (isEditing, libraryVisible, libraryScopeModule, undoStack, redoStack) = (false, false, nil, [], [])
        library?.orderOut(nil)
        if !keepKeyMonitor { removeKeyMonitor() }
        panels.stopProcesses(refresh: false, prewarm: true)
        clearNavigation()
    }
    private func cancelDrilldownTasks(keepSecondaryProcessRefresh: Bool = false) {
        if !keepSecondaryProcessRefresh { panels.stopProcesses() }
        drilldown?.panel?.cancelTrend()
        drilldownHistory.cancel()
    }
    private func clearNavigation(closePanels: Bool = true) {
        (drilledModule, drilledMetricCard, selectedCardIndex) = (nil, nil, nil)
        cancelDrilldownTasks()
        if closePanels { panels.close() }
    }
    private func clearViews() {
        content?.finishDrag()
        (rows.map(\.view) + [content, drilldown].compactMap { $0 }).forEach { $0.removeFromSuperview() }
        (rows, content, drilldown) = ([], nil, nil)
    }
    private var currentDiskSettings: ModulePanelSettings { dataSource.moduleSettings(.disk) }
    private func layoutCard(at index: Int) -> Card? { currentLayout?.cards.indices.contains(index) == true ? currentLayout?.cards[index] : nil }

    private func build() {
        guard let layout = currentLayout else { return }
        if isEditing, panels.isArranging || panels.hasSecondary { panels.close() }
        else { panels.refreshLocalization() }
        cancelDrilldownTasks(keepSecondaryProcessRefresh: panels.hasSecondary)
        clearViews()
        if !isEditing, safeModeReason == nil, installActiveDrilldown() { return }
        rows = safeModeReason == nil ? layout.cards.enumerated().map { PopupCardEntry(view: CardView(card: $1), cardIndex: $0) } : []
        let view = PopupContentView(rows: rows, isEditing: isEditing, toolRow: dataSource.toolRow(), diskSettings: currentDiskSettings)
        view.update(lastSnapshot)
        view.setPaused(isPaused)
        view.sourceStopped = sourceStopped
        view.setSafeMode(safeModeReason)
        (view.onMove, view.onRemove) = ({ [weak self] f, t in self?.applyEdit { $0.movingCard(from: f, to: t) } }, { [weak self] i in self?.applyEdit { $0.removingCard(at: i) } })
        (view.onDropControl, view.onDropTargetChanged) = ({ [weak self] in self?.dropControl($0, at: $1) }, { [weak self] in self?.onAction?(.changeDropTarget($0)) })
        (view.onDone, view.onAction) = ({ [weak self] in self?.endEditing() }, { [weak self] action in
            switch action {
            case .pause: self?.onAction?(.requestPause)
            case .edit: self?.onAction?(.requestEdit)
            case .settings: self?.onAction?(.requestSettings)
            case .quit: NSApp.terminate(nil)
            case .undo: self?.undoEdit()
            case .reset: self?.resetLayout()
            }
        })
        (view.onClickCard, view.onHoverCard, view.selectedCard) = ({ [weak self] in self?.clickCard($0) }, { [weak self] in self?.hoverCard($0) }, selectedCardIndex)
        view.dropTargetAt = { [weak self] i, pt in self?.layoutCard(at: i).flatMap { card in self?.dataSource.surfaceAtPoint(pt).flatMap { SurfaceTransfer.destinations(for: card).contains($0) ? $0 : nil } } }
        view.onMoveToSurface = { [weak self] i, s in if let c = self?.layoutCard(at: i) { self?.onAction?(.moveSlotToSurface(c.id, s)) } }
        view.onSelectCard = { [weak self] i in if let self, self.isEditing, let t = self.cardTarget(at: i) { self.panels.openEditing(module: t.module, anchor: t.screenFrame, snapshot: self.lastSnapshot) } }
        content = view
        install(view, contentSize: view.contentSize, force: true)
        if libraryVisible { syncLibrarySnapshot(lastSnapshot) }
        refreshLibraryItems()
    }

    // MARK: - Single-window & generic metric drilldown
    private func installActiveDrilldown() -> Bool {
        let drill: PopupDrilldownView, metricRefs: [MetricRef]?
        if navigationMode == .singleWindow, let module = drilledModule {
            let modulePanel = panels.makeModulePanel(for: module, snapshot: lastSnapshot) { [weak self] in
                if let self, let d = self.drilldown { self.install(d, contentSize: d.contentSize, force: true, reposition: true) }
            }.view
            (drill, metricRefs) = (PopupDrilldownView(title: L10n.shared.text(module.titleKey), panel: modulePanel), nil)
        } else if let metricCard = drilledMetricCard {
            let built = PopupDrilldownView.makeMetric(card: metricCard, snapshot: lastSnapshot, window: drilldownHistoryWindow,
                                                      rangeAvailability: { [weak self] in self?.dataSource.historyWindowAvailability($0) ?? true }) { [weak self] refs, w in
                self?.drilldownHistoryWindow = w
                self?.refreshDrilldownHistory(for: refs, window: w, force: true)
            }
            (drill, metricRefs) = (built.view, built.refs)
        } else { return false }
        (drill.onBack, drilldown) = ({ [weak self] in self?.returnToOverview() }, drill)
        install(drill, contentSize: drill.contentSize, force: true)
        if let metricRefs { refreshDrilldownHistory(for: metricRefs, window: drilldownHistoryWindow, force: true) }
        else if let p = drill.panel { panels.refreshDrilldownProcesses(p, force: true) }
        return true
    }
    private func refreshDrilldownHistory(for refs: [MetricRef], window: HistoryWindow, force: Bool = false) {
        guard let historyView = drilldown?.historyView, let history = dataSource.history else { return }
        drilldownHistory.request(
            refs: refs, window: window, force: force, now: now(), provider: history,
            fallback: { [weak self] in self?.lastSnapshot ?? .empty },
            onThrottled: { [weak self] in
                guard let self, let drill = self.drilldown, drill.historyView === historyView else { return }
                let merged = HistoryFetchScheduler.mergingLiveTail(self.lastSnapshot.reading(for: refs), into: historyView.reading, window: window)
                drill.applyMetricReading(merged, unavailable: self.lastSnapshot.unavailableText(for: refs))
            }
        ) { [weak self] reading in
            if let self, let drill = self.drilldown, drill.historyView === historyView { drill.applyMetricReading(reading, unavailable: self.lastSnapshot.unavailableText(for: refs)) }
        }
    }
    func returnToOverview() {
        guard drilledModule != nil || drilledMetricCard != nil else { return }
        clearNavigation(closePanels: false)
        rebuildAndPosition()
    }
    static func clampedContentSize(_ contentSize: NSSize, visibleFrame: NSRect?) -> NSSize { PopupPlacement.clampedSize(contentSize, maxHeight: (visibleFrame?.height ?? 900) - 80, minHeight: 240) }
    private var activeScreenFrame: NSRect { PopupPlacement.activeScreenFrame(for: anchorButton, panel: panel) }
    private func install(_ view: NSView, contentSize: NSSize, visibleFrame: NSRect? = nil, force: Bool = false, reposition: Bool = false) {
        PopupPanels.updateInstalled(view, contentSize: contentSize, visibleSize: Self.clampedContentSize(contentSize, visibleFrame: visibleFrame ?? activeScreenFrame), in: panel, force: force, configureKeyLoop: true)
        if reposition { position() }
    }
    func reclampForActiveScreen(visibleFrame: NSRect? = nil) {
        if let active: (NSView, NSSize) = drilldown.map({ ($0, $0.contentSize) }) ?? content.map({ ($0, $0.contentSize) }) { install(active.0, contentSize: active.1, visibleFrame: visibleFrame) }
    }

    // MARK: - Control library & editing
    private func syncLibrarySnapshot(_ snapshot: AppSnapshot) {
        library?.update(snapshot: snapshot, diskSettings: dataSource.moduleSettings(.disk))
    }
    private func showLibrary() {
        let window = library ?? ControlLibraryWindow()
        if library == nil { (window.onAdd, window.onDone, library) = ({ [weak self] in self?.addFromLibrary($0) }, { [weak self] in self?.endEditing() }, window) }
        libraryVisible = true
        window.center(on: activeScreenFrame)
        syncLibrarySnapshot(lastSnapshot)
        refreshLibraryItems(resetFilter: true)
        window.present()
    }
    private func refreshLibraryItems(resetFilter: Bool = false) {
        guard libraryVisible, let library, let layout = currentLayout else { return }
        let items = libraryScopeModule.map { module -> [ControlLibraryItem] in
            let s = dataSource.moduleSettings(module)
            let rows = PopupPanels.panelModel(for: module, settings: s, snapshot: lastSnapshot, arranging: true).rows
            return ControlLibraryItem.catalog(rows: rows, order: s.rowOrder, hidden: s.hiddenRows)
        } ?? ControlLibraryItem.catalog(cards: layout.cards, toolRow: dataSource.toolRow(), snapshot: lastSnapshot)
        library.update(items: items, resetFilter: resetFilter)
    }
    func editingScopeChanged(_ module: PopupModule?) {
        libraryScopeModule = module
        refreshLibraryItems(resetFilter: true)
    }
    func secondaryDidClose() {
        selectedCardIndex = nil
        if let content { (content.selectedCard, content.openPanelCardIndex) = (nil, nil) }
    }
    func panelRowsChanged(module: PopupModule, order: [String], hidden: [String]) {
        onAction?(.updatePanelRows(module: module, order: order, hidden: hidden))
        refreshLibraryItems()
    }
    func addFromLibrary(_ item: ControlLibraryItem) { applyLibraryControl(ControlLibraryDragPayload(item: item), at: nil) }
    func dropControl(_ payload: ControlLibraryDragPayload, at insertion: Int) { applyLibraryControl(payload, at: insertion) }
    private func applyLibraryControl(_ payload: ControlLibraryDragPayload, at insertion: Int?) {
        switch payload.kind {
        case .card:
            guard let preset = ControlLibraryItem.cardPreset(id: payload.id, in: lastSnapshot),
                  !(currentLayout?.cards.contains { ControlLibraryItem.cardMatchesPreset($0, preset) } ?? false) else { return }
            applyEdit { layout in insertion.map { layout.insertingCard(preset.card(), at: $0) } ?? layout.addingCard(preset.card()) }
        case .tool:
            var row = dataSource.toolRow().normalized()
            guard let slot = ToolSlot(rawValue: payload.id), row.hidden.remove(slot) != nil else { return }
            onAction?(.updateToolRow(row))
            rebuildAndPosition()
        case .row: panels.secondaryView?.insertLibraryRow(payload.id, at: nil)
        }
    }
    private func commitLayout(_ updated: SurfaceLayout) {
        currentLayout = updated
        onAction?(.updateLayout(updated))
        rebuildAndPosition(layout: updated)
    }
    func applyEdit(_ transform: (SurfaceLayout) -> SurfaceLayout) {
        guard let layout = currentLayout else { return }
        let updated = transform(layout)
        guard updated != layout else { return }
        undoStack = Array((undoStack + [layout]).suffix(64))
        redoStack.removeAll()
        commitLayout(updated)
    }
    private func stepHistory(from source: inout [SurfaceLayout], to destination: inout [SurfaceLayout]) {
        guard isEditing, let current = currentLayout, let target = source.popLast() else { return }
        destination = Array((destination + [current]).suffix(64))
        commitLayout(target)
    }
    func undoEdit() { stepHistory(from: &undoStack, to: &redoStack) }
    func resetLayout() {
        guard isEditing, let layout = currentLayout, let factory = Configuration.factory.layout(for: .popup),
              factory.cards.map(\.layout) != layout.cards.map(\.layout) else { return }
        applyEdit { _ in factory }
    }

    // MARK: - Card interaction & keyboard navigation
    private func cardEntry(at index: Int) -> (content: PopupContentView, entry: PopupCardEntry, screenFrame: NSRect)? {
        guard let content, let frame = content.cardFrames[index], let entry = content.rows.first(where: { $0.cardIndex == index }) else { return nil }
        return (content, entry, panel.convertToScreen(content.convert(frame, to: nil)))
    }
    private func cardTarget(at index: Int) -> (content: PopupContentView, module: PopupModule, screenFrame: NSRect)? { cardEntry(at: index).flatMap { f in PopupModule.of(f.entry.view.binding).map { (f.content, $0, f.screenFrame) } } }
    func hoverCard(_ index: Int?, keyboard: Bool = false) {
        panels.keyboardNavigation = keyboard
        guard navigationMode == .dualColumn, panels.lockedModule == nil else { return }
        guard let index, !isEditing, let target = cardTarget(at: index) else {
            if index != nil { content?.openPanelCardIndex = nil }
            return panels.hover(module: nil, anchor: .zero, snapshot: lastSnapshot)
        }
        target.content.openPanelCardIndex = index
        panels.hover(module: target.module, anchor: target.screenFrame, snapshot: lastSnapshot)
    }
    func clickCard(_ index: Int) {
        guard !isEditing, safeModeReason == nil, let found = cardEntry(at: index) else { return }
        if let module = PopupModule.of(found.entry.view.binding) {
            if navigationMode == .dualColumn {
                selectedCardIndex = panels.toggleLock(module: module, anchor: found.screenFrame, snapshot: lastSnapshot) ? index : nil
                (found.content.selectedCard, found.content.openPanelCardIndex) = (selectedCardIndex, selectedCardIndex)
                return
            }
            (drilledModule, drilledMetricCard) = (module, nil)
        } else {
            panels.close()
            (selectedCardIndex, drilledModule, drilledMetricCard, drilldownHistoryWindow) = (nil, nil, found.entry.view.card, .hour)
        }
        rebuildAndPosition(layout: currentLayout ?? SurfaceLayout(surface: .popup))
    }
    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
    static func isPlainNavigation(_ flags: NSEvent.ModifierFlags) -> Bool { flags.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .capsLock, .numericPad, .function, .help]).isEmpty }
    static func isUndoKey(_ event: NSEvent) -> Bool {
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        return ch == "z" || (!(ch.count == 1 && ch.first.map { $0.isASCII && $0.isLetter } == true) && event.keyCode == 6)
    }
    func handleKey(_ event: NSEvent) -> Bool {
        guard panel.isVisible else { return false }
        let isPopupWindow = event.window === panel
        guard isPopupWindow || (libraryVisible && library != nil && event.window === library) else { return false }
        let code = event.keyCode, mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let responder = event.window?.firstResponder
        if isEditing, Self.isUndoKey(event), !(responder is NSText || (responder as? NSTextField)?.isEditable == true) {
            let relevant = mods.subtracting([.capsLock, .numericPad, .function, .help])
            if relevant == [.command] || relevant == [.command, .shift] {
                relevant.contains(.shift) ? stepHistory(from: &redoStack, to: &undoStack) : undoEdit()
                return true
            }
        }
        guard isPopupWindow, Self.isPlainNavigation(event.modifierFlags) else { return false }
        if code == 48 {
            guard panel.stepTabFocus(backwards: mods.contains(.shift)) else { return false }
            content?.setKeyboardCard(nil)
            return true
        }
        let isControl = panel.firstResponder is NSControl
        if isEditing {
            guard code == 53 || ((code == 36 || code == 76) && !isControl) else { return false }
            endEditing()
            return true
        }
        let isRTL = (drilldown ?? content ?? panel.contentView)?.isRTL == true
        let (backArrow, forwardArrow): (UInt16, UInt16) = isRTL ? (124, 123) : (123, 124)
        if code == 53 || code == backArrow { return escape() }
        guard drilldown == nil else { return false }
        switch code {
        case 49, forwardArrow, 36, 76:
            guard !isControl else { return false }
            if navigationMode == .dualColumn, panels.hasSecondary { panels.activateKeyboardRow() }
            else if let i = content?.keyboardCard { (navigationMode == .dualColumn && cardTarget(at: i) != nil) ? focusCardForKeyboard(i) : clickCard(i) }
            return true
        case 125, 126:
            if isControl { panel.makeFirstResponder(panel) }
            let delta = code == 125 ? 1 : -1
            if panels.hasSecondary { panels.moveKeyboardRow(by: delta) }
            else if let index = content?.moveKeyboardCard(by: delta) { focusCardForKeyboard(index) }
            else { return false }
            return true
        default: return false
        }
    }
    private func focusCardForKeyboard(_ index: Int) {
        hoverCard(index, keyboard: true)
        panels.focusFirstRow()
    }
    @discardableResult
    func escape() -> Bool {
        if drilldown != nil { returnToOverview() }
        else if panels.hasSecondary { panels.close() }
        else { close() }
        return true
    }

    // MARK: - Positioning, screen/space resilience & focus dismissal
    private func position(under button: NSStatusBarButton? = nil) { PopupPlacement.position(panel, under: button ?? anchorButton) }
    private func screenOrSpaceDidChange() {
        if panel.isVisible {
            reclampForActiveScreen()
            position()
            if panels.hasSecondary { panels.reposition(anchor: (selectedCardIndex ?? content?.openPanelCardIndex).flatMap(cardEntry)?.screenFrame ?? panel.frame) }
        }
        if libraryVisible { library?.center(on: activeScreenFrame) }
    }
    private func dismissForFocusLoss() {
        let p = NSEvent.mouseLocation, slack: CGFloat = 10
        let near = ([panel.frame] + panels.visibleFrames).contains { $0.insetBy(dx: -slack, dy: -slack).contains(p) }
        if Self.closesOnFocusLoss(libraryVisible: libraryVisible, pointerOverAnchor: PopupPlacement.isPointer(p, overAnchor: anchorButton), pointerNearPopup: near) { close() }
    }
    static func closesOnFocusLoss(libraryVisible: Bool, pointerOverAnchor: Bool, pointerNearPopup: Bool) -> Bool { !libraryVisible && !pointerOverAnchor && !pointerNearPopup }
    private func didClose() {
        isClosing = true
        teardownSession()
        onAction?(.visibilityDidChange)
    }
}
