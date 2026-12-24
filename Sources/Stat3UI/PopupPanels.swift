import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

@MainActor
final class PopupPanel: NSPanel {
    var onCancel: (() -> Void)?
    private let allowsKey: Bool

    init(size: NSSize, allowsKey: Bool) {
        self.allowsKey = allowsKey
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() ?? close() }

    static func makeFloating(size: NSSize, allowsKey: Bool, hidesOnDeactivate: Bool, becomesKeyOnlyIfNeeded: Bool) -> PopupPanel {
        let panel = PopupPanel(size: size, allowsKey: allowsKey)
        (panel.isFloatingPanel, panel.becomesKeyOnlyIfNeeded, panel.level) = (true, becomesKeyOnlyIfNeeded, .popUpMenu)
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        (panel.hidesOnDeactivate, panel.isOpaque, panel.backgroundColor) = (hidesOnDeactivate, false, .clear)
        (panel.hasShadow, panel.isMovable, panel.animationBehavior) = (true, false, .none)
        WindowPresentation.configure(panel)
        return panel
    }
}

/// Popup placement under the status item: left-aligned (-10pt X, 5pt gap) clamped to screen margins.
enum PopupPlacement {
    static let anchorOffsetX: CGFloat = -10, anchorGap: CGFloat = 5, sideMargin: CGFloat = 6, topMargin: CGFloat = 2

    static func clamp(_ origin: NSPoint, size: NSSize, screen: NSRect) -> NSPoint {
        NSPoint(x: Stat3UI.clamp(origin.x, screen.minX + sideMargin, screen.maxX - size.width - sideMargin),
                y: Stat3UI.clamp(origin.y, screen.minY + sideMargin, screen.maxY - size.height - topMargin))
    }
    static func clampedSize(_ contentSize: NSSize, maxHeight: CGFloat, minHeight: CGFloat) -> NSSize {
        NSSize(width: contentSize.width, height: min(contentSize.height, max(minHeight, maxHeight)))
    }
    static func origin(anchor: NSRect, size: NSSize, screen: NSRect) -> NSPoint {
        clamp(NSPoint(x: anchor.minX + anchorOffsetX, y: anchor.minY - size.height - anchorGap), size: size, screen: screen)
    }
    @MainActor static func screenRect(of button: NSStatusBarButton?) -> NSRect? { button?.window?.frame }
    @MainActor static func isPointer(_ point: NSPoint, overAnchor button: NSStatusBarButton?) -> Bool {
        screenRect(of: button).map { ($0.minX...$0.maxX).contains(point.x) && ($0.minY...$0.maxY).contains(point.y) } ?? false
    }
    /// Picks the candidate whose frame has the largest strictly positive intersection area with `rect`.
    static func bestMatching<T>(for rect: NSRect, in candidates: [T], frame: (T) -> NSRect) -> T? {
        candidates.reduce(into: (item: T?.none, area: CGFloat(0))) { best, candidate in
            let overlap = frame(candidate).intersection(rect)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > best.area { best = (candidate, area) }
        }.item
    }
    static func screenFrame(for anchor: NSRect?, screens: [(frame: NSRect, visibleFrame: NSRect)], fallback: NSRect? = nil) -> NSRect {
        anchor.flatMap { bestMatching(for: $0, in: screens, frame: \.frame)?.visibleFrame } ?? fallback ?? screens.first?.visibleFrame ?? PopupPanels.fallbackScreenFrame
    }
    @MainActor static func screenFrame(for anchor: NSRect?, fallbackScreen: NSScreen?) -> NSRect {
        screenFrame(for: anchor, screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) }, fallback: fallbackScreen?.visibleFrame)
    }
    @MainActor static func activeScreenFrame(for button: NSStatusBarButton?, panel: NSWindow) -> NSRect {
        screenFrame(for: screenRect(of: button), fallbackScreen: button?.window?.screen ?? panel.screen ?? NSScreen.main)
    }
    @MainActor static func position(_ panel: NSWindow, under button: NSStatusBarButton?) {
        let size = panel.frame.size, screen = activeScreenFrame(for: button, panel: panel)
        let origin = screenRect(of: button).map { Self.origin(anchor: $0, size: size, screen: screen) }
            ?? clamp(NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 8), size: size, screen: screen)
        panel.setFrameOrigin(origin)
    }
    static func panelX(toTheRight: Bool, parent: NSRect, width: CGFloat, screen: NSRect) -> CGFloat {
        Stat3UI.clamp(toTheRight ? parent.maxX : parent.minX - width, screen.minX + sideMargin, screen.maxX - width - sideMargin)
    }
    static func panelY(top: CGFloat, height: CGFloat, screen: NSRect) -> CGFloat {
        Stat3UI.clamp(top - height, screen.minY + sideMargin, screen.maxY - height - topMargin)
    }
}

/// Single-window drill-down: a back bar over a built-in module panel or generic `HistoryPanelView`.
@MainActor
final class PopupDrilldownView: FlippedLeafView {
    let panel: ModulePanelView?, historyView: HistoryPanelView?, titleLabel: NSTextField
    var onBack: (() -> Void)?
    private let bodyView: NSView, backButton: NSButton

    var title: String { titleLabel.stringValue }
    private var bodySize: NSSize { panel?.preferredSize ?? NSSize(width: DS.Metrics.popupDetailWidth, height: historyView?.cardHeight ?? 0) }
    var contentSize: NSSize { NSSize(width: max(DS.Metrics.popupDetailWidth, bodySize.width), height: DS.Metrics.popupNavHeaderHeight + bodySize.height) }

    init(title: String, panel: ModulePanelView? = nil, historyView: HistoryPanelView? = nil) {
        (self.panel, self.historyView, self.bodyView) = (panel, historyView, panel ?? historyView ?? NSView(frame: .zero))
        let backTitle = L10n.shared.text("popup.nav.back")
        (backButton, titleLabel) = (NSButton(title: backTitle, target: nil, action: nil), makeSettingsLabel(title, font: DS.Font.body))
        (backButton.isBordered, backButton.font) = (false, DS.Font.body)
        backButton.setAccessibilityLabel(backTitle)
        titleLabel.setAccessibilityLabel(title)
        super.init(frame: .zero)
        (backButton.target, backButton.action) = (self, #selector(backPressed(_:)))
        [backButton, titleLabel, bodyView].forEach(addSubview)
        applyTheme()
    }

    func setTitle(_ newTitle: String) {
        guard title != newTitle else { return }
        titleLabel.stringValue = newTitle
        titleLabel.setAccessibilityLabel(newTitle)
    }
    func applyTheme() {
        (backButton.contentTintColor, titleLabel.textColor) = (DS.Color.data(.accent), DS.Color.label)
        markForDisplayRecursively()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }
    override func layout() {
        super.layout()
        let base = L10n.shared.text("popup.nav.back"), expected = isRTL ? base.replacingOccurrences(of: "‹", with: "›") : base
        if backButton.title != expected { backButton.title = expected }
        if backButton.accessibilityLabel() != base { backButton.setAccessibilityLabel(base) }
        let inset = DS.Metrics.popupInset, h = DS.Metrics.popupNavHeaderHeight, fitted = backButton.fittingSize
        let back = NSRect(x: inset, y: (h - fitted.height) / 2, width: fitted.width, height: fitted.height), titleX = back.maxX + 8
        (backButton.frame, titleLabel.alignment) = (mirror(back), TextDraw.leadingAlignment(isRTL: isRTL))
        titleLabel.frame = mirror(NSRect(x: titleX, y: (h - 16) / 2, width: max(0, bounds.width - titleX - inset), height: 16))
        bodyView.frame = NSRect(x: 0, y: h, width: bounds.width, height: bodySize.height)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawHairline(x: 0, y: DS.Metrics.popupNavHeaderHeight - 0.5, width: bounds.width)
    }
    @objc private func backPressed(_ sender: NSButton) { onBack?() }

    func applyMetricReading(_ reading: ChartReading, unavailable: String?) {
        guard let historyView else { return }
        let kind: HistoryChartKind = reading.series.count > 1 ? .stackedBars : .bars
        if historyView.chart != kind { historyView.chart = kind }
        (historyView.reading, historyView.unavailableReasonText) = (reading, unavailable)
    }
    static func metricContext(for card: Card, snapshot: AppSnapshot) -> (refs: [MetricRef], live: ChartReading, title: String, unavailable: String?) {
        let refs = card.primaryChart?.metrics ?? card.layout.metricRefs, live = snapshot.reading(for: refs)
        let title = snapshot.resolvedTitle(explicit: card.title ?? card.primaryChart?.title, reading: live, ref: refs.first, fallback: L10n.shared.text("settings.cards.custom"))
        return (refs, live, title, snapshot.unavailableText(for: refs))
    }
    static func makeMetric(
        card: Card, snapshot: AppSnapshot, window: HistoryWindow,
        rangeAvailability: @escaping (HistoryWindow) -> Bool, onWindowChange: @escaping ([MetricRef], HistoryWindow) -> Void
    ) -> (view: PopupDrilldownView, refs: [MetricRef]) {
        let info = metricContext(for: card, snapshot: snapshot)
        let historyView = HistoryPanelView(title: info.title, reading: info.live, window: window, scaleMaximum: nil, honorsFreshness: true, rangeAvailability: rangeAvailability)
        (historyView.showsHeaderReading, historyView.onWindowChange) = (true, { onWindowChange(info.refs, $0) })
        let drill = PopupDrilldownView(title: info.title, historyView: historyView)
        drill.applyMetricReading(info.live, unavailable: info.unavailable)
        return (drill, info.refs)
    }
}

/// Owns the single floating second-level module panel window, hover grace timer, and process refresh.
@MainActor
final class PopupPanels {
    weak var owner: PopupController?

    let secondaryWindow: PopupPanel
    private(set) var secondaryView: ModulePanelView?
    private var currentModule: PopupModule?, snapshot: AppSnapshot = .empty, cardAnchor: NSRect = .zero
    private(set) var lockedModule: PopupModule?
    nonisolated(unsafe) private(set) var processTimer: Timer?
    nonisolated(unsafe) private(set) var processPrewarmTask: Task<Void, Never>?
    nonisolated(unsafe) var processTask: Task<Void, Never>?
    private var latestProcesses: [ProcessSample]?, latestProcessesAt: TimeInterval?, lastDrilldownProcessFetch: TimeInterval?
    private(set) var isArranging = false
    private var docksRight = true, keyboardRow: Int?
    nonisolated(unsafe) private var closeWork: DispatchWorkItem?
    var warmUpRetryDelay: TimeInterval = 0.25, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var keyboardNavigation = false, screenFrameProvider: (@MainActor (NSRect) -> NSRect)?

    nonisolated static let hoverGrace: TimeInterval = 0.25, processCacheTTL: TimeInterval = 4.0, drilldownProcessRefreshInterval: TimeInterval = 2
    nonisolated static let maxWarmUpRetries = 2, fallbackScreenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
    nonisolated static func closesOnHoverExit(pointer: NSPoint, popup: NSRect, secondary: NSRect?) -> Bool {
        !(secondary?.contains(pointer) == true || popup.contains(pointer))
    }

    init(owner: PopupController? = nil) {
        self.owner = owner
        secondaryWindow = PopupPanel.makeFloating(size: NSSize(width: 272, height: 120), allowsKey: false, hidesOnDeactivate: false, becomesKeyOnlyIfNeeded: true)
    }
    deinit {
        closeWork?.cancel()
        processTask?.cancel()
        processPrewarmTask?.cancel()
        if let timer = processTimer {
            nonisolated(unsafe) let target = timer
            runOnMain { target.invalidate() }
        }
    }

    var visibleFrames: [NSRect] { secondaryWindow.isVisible ? [secondaryWindow.frame] : [] }
    var hasSecondary: Bool { secondaryWindow.isVisible }
    var hasActiveProcessTimer: Bool { processTimer?.isValid == true }

    // MARK: - Keyboard navigation & popup coordination
    func focusFirstRow() { selectKeyboardRow(0) }
    func moveKeyboardRow(by delta: Int) {
        if let view = secondaryView, let next = PopupContentView.steppedIndex(current: keyboardRow, count: view.rows.count, delta: delta) { selectKeyboardRow(next) }
    }
    private func selectKeyboardRow(_ index: Int) {
        guard let view = secondaryView, view.rows.indices.contains(index) else { return }
        (keyboardNavigation, keyboardRow) = (true, index)
        view.setHighlighted(row: index)
    }
    func activateKeyboardRow() { if let index = keyboardRow { secondaryView?.activateRow(index) } }

    func hover(module: PopupModule?, anchor: NSRect, snapshot: AppSnapshot) {
        self.snapshot = snapshot
        guard let module else {
            if lockedModule == nil, !keyboardNavigation, !isArranging { scheduleClose() }
            return
        }
        if lockedModule == nil { cancelClose() }
        presentSecondary(module: lockedModule != nil ? (currentModule ?? module) : module, anchor: anchor)
    }
    @discardableResult
    func toggleLock(module: PopupModule, anchor: NSRect, snapshot: AppSnapshot) -> Bool {
        (self.snapshot, keyboardNavigation, keyboardRow) = (snapshot, false, nil)
        cancelClose()
        if lockedModule == module {
            close()
            return false
        }
        lockedModule = module
        presentSecondary(module: module, anchor: anchor)
        return true
    }
    func openEditing(module: PopupModule, anchor: NSRect, snapshot: AppSnapshot) {
        (self.snapshot, keyboardNavigation, keyboardRow) = (snapshot, false, nil)
        cancelClose()
        if secondaryWindow.isVisible, currentModule == module { return close() }
        presentSecondary(module: module, anchor: anchor, arranging: true)
    }
    func update(_ snapshot: AppSnapshot) {
        self.snapshot = snapshot
        guard let view = secondaryView else { return }
        if view.processes == nil, let cached = freshProcesses() { view.update(snapshot, processes: cached) }
        else { view.update(snapshot) }
    }
    func refreshLocalization() {
        guard let view = secondaryView else { return }
        view.refreshLocalization()
        if secondaryWindow.isVisible { layoutSecondary(anchor: cardAnchor) }
    }
    func close() {
        if isArranging { owner?.editingScopeChanged(nil) }
        (keyboardNavigation, isArranging, keyboardRow, lockedModule) = (false, false, nil, nil)
        dismissSecondary(clearCache: true)
    }
    /// Reused window teardown: detaches subviews from the material wrapper so the tree releases.
    private func dismissSecondary(clearCache: Bool = false) {
        cancelClose()
        stopProcesses(clearCache: clearCache)
        secondaryView?.cancelTrend()
        secondaryWindow.orderOut(nil)
        secondaryWindow.contentView?.subviews.forEach { $0.removeFromSuperview() }
        secondaryWindow.contentView = nil
        (secondaryView, currentModule, snapshot, cardAnchor) = (nil, nil, .empty, .zero)
        owner?.secondaryDidClose()
    }
    func reposition(anchor: NSRect) {
        guard secondaryWindow.isVisible else { return }
        cardAnchor = anchor
        layoutSecondary(anchor: anchor, updateSide: true)
    }

    // MARK: - Module panel construction & presentation
    static func panelModel(for module: PopupModule, settings: ModulePanelSettings, snapshot: AppSnapshot, arranging: Bool) -> PopupPanelModel {
        var resolved = settings
        if arranging { resolved.hiddenRows = [] }
        return PanelCatalog.model(for: module, settings: resolved, fanIndices: snapshot.fanIndices, sensorModel: Sysctl.modelIdentifier())
    }
    func makeModulePanel(for module: PopupModule, snapshot: AppSnapshot, arranging: Bool = false, onSizeChange: @escaping () -> Void) -> (view: ModulePanelView, settings: ModulePanelSettings) {
        let settings = owner?.dataSource.moduleSettings(module) ?? .default(for: module), combine = owner?.dataSource.combineProcesses() ?? false
        let model = Self.panelModel(for: module, settings: settings, snapshot: snapshot, arranging: arranging)
        let view = ModulePanelView(model: model, snapshot: snapshot, processFormat: settings.processFormat(for: module),
                                   settings: settings, combineProcesses: combine, showsTrendViewport: true, historyWindow: settings.historyWindow)
        if view.hasProcessRows, let cached = freshProcesses() { view.processes = combine ? ProcessSample.combined(cached) : cached }
        (view.onOpenProcess, view.onOpenNetworkSettings, view.onSizeChange) = ({ [weak self] in self?.owner?.onAction?(.openProcessMonitor) }, { [weak self] in self?.owner?.onAction?(.openNetworkSettings) }, onSizeChange)
        view.configureTrend(provider: owner?.dataSource.history, availability: owner?.dataSource.historyWindowAvailability, window: settings.historyWindow) { [weak self] in
            self?.owner?.onAction?(.updateHistoryWindow(module, $0))
        }
        return (view, settings)
    }
    private func presentSecondary(module: PopupModule, anchor: NSRect, arranging: Bool = false) {
        cardAnchor = anchor
        if !arranging, currentModule == module, secondaryWindow.isVisible {
            update(snapshot)
            return layoutSecondary(anchor: anchor)
        }
        secondaryView?.cancelTrend()
        let (view, settings) = makeModulePanel(for: module, snapshot: snapshot, arranging: arranging) { [weak self] in
            if let self { self.layoutSecondary(anchor: self.cardAnchor) }
        }
        view.onPointerEntered = { [weak self] in
            self?.keyboardNavigation = false
            self?.cancelClose()
        }
        view.onPointerExited = { [weak self] in self?.scheduleClose() }
        if arranging {
            view.beginEditing(order: settings.rowOrder, hidden: settings.hiddenRows)
            view.onPanelRowsChange = { [weak self] in self?.owner?.panelRowsChanged(module: module, order: $0, hidden: $1) }
        }
        let wasArranging = isArranging
        (secondaryView, currentModule, isArranging, keyboardRow) = (view, module, arranging, nil)
        if arranging || wasArranging { owner?.editingScopeChanged(arranging ? module : nil) }
        layoutSecondary(anchor: anchor, forceInstall: true, updateSide: true)
        WindowPresentation.present(secondaryWindow)
        startProcessRefresh()
    }
    private func layoutSecondary(anchor: NSRect, forceInstall: Bool = false, updateSide: Bool = false) {
        guard let view = secondaryView else { return }
        let screen = screenFrameProvider?(anchor) ?? PopupPlacement.screenFrame(for: anchor, fallbackScreen: owner?.panel.screen ?? NSScreen.main)
        let contentSize = NSSize(width: max(DS.Metrics.popupDetailWidth, view.preferredSize.width), height: view.preferredSize.height)
        let visibleSize = PopupPlacement.clampedSize(contentSize, maxHeight: screen.height - PopupPlacement.topMargin - PopupPlacement.sideMargin, minHeight: 120)
        Self.updateInstalled(view, contentSize: contentSize, visibleSize: visibleSize, in: secondaryWindow, force: forceInstall)
        if updateSide { docksRight = anchor.maxX + visibleSize.width <= screen.maxX - PopupPlacement.sideMargin }
        secondaryWindow.setFrameOrigin(NSPoint(
            x: PopupPlacement.panelX(toTheRight: docksRight, parent: anchor, width: visibleSize.width, screen: screen),
            y: PopupPlacement.panelY(top: anchor.maxY + 8, height: visibleSize.height, screen: screen)
        ))
    }

    // MARK: - Process cache, prewarm & refresh
    private var liveProcessProvider: (() async -> [ProcessSample]?)? {
        guard let owner, !owner.isPaused, !owner.isSuspendedForPower, owner.safeModeReason == nil else { return nil }
        return owner.dataSource.processes
    }
    func freshProcesses() -> [ProcessSample]? {
        guard let samples = latestProcesses, let at = latestProcessesAt, (0...Self.processCacheTTL).contains(now() - at) else { return nil }
        return samples
    }
    func seedProcesses(_ samples: [ProcessSample]) {
        (latestProcesses, latestProcessesAt) = (samples, now())
        for (panel, snap) in [(secondaryView, snapshot), (owner?.drilldown?.panel, owner?.lastSnapshot ?? .empty)] where panel?.hasProcessRows == true && panel?.processes == nil {
            panel?.update(snap, processes: samples)
        }
    }
    func stopProcesses(refresh: Bool = true, prewarm: Bool = false, clearCache: Bool = false) {
        if refresh {
            processTimer?.invalidate()
            processTask?.cancel()
            (processTimer, processTask, lastDrilldownProcessFetch) = (nil, nil, nil)
        }
        if prewarm {
            processPrewarmTask?.cancel()
            processPrewarmTask = nil
        }
        if clearCache { (latestProcesses, latestProcessesAt) = (nil, nil) }
    }
    private func runProcessFetch(retries: Int = 0, isAlive: @escaping @MainActor () -> Bool = { true },
                                 handle: @escaping @MainActor (PopupPanels, [ProcessSample]?) -> Bool) -> Task<Void, Never>? {
        guard let provider = liveProcessProvider else { return nil }
        let retryDelay = max(0, warmUpRetryDelay)
        return Task { @MainActor [weak self] in
            for attempt in 0...max(0, retries) {
                if attempt > 0 { try? await Task.sleep(for: .seconds(retryDelay)) }
                guard !Task.isCancelled, self != nil, isAlive() else { return }
                let samples = await provider()
                guard !Task.isCancelled, let self, handle(self, samples) else { return }
            }
        }
    }
    func prewarmProcesses() {
        stopProcesses(refresh: false, prewarm: true)
        processPrewarmTask = runProcessFetch { panels, samples in
            panels.processPrewarmTask = nil
            if panels.owner?.isVisible == true, panels.liveProcessProvider != nil, let samples { panels.seedProcesses(samples) }
            return false
        }
    }
    func refreshDrilldownProcesses(_ panel: ModulePanelView, force: Bool = false) {
        guard panel.hasProcessRows, liveProcessProvider != nil, let timestamp = owner?.now() else { return }
        if !force, let last = lastDrilldownProcessFetch, timestamp - last < Self.drilldownProcessRefreshInterval { return }
        lastDrilldownProcessFetch = timestamp
        loadProcesses(into: panel, snapshot: { [weak owner] in owner?.lastSnapshot ?? .empty }, warmUpRetries: force ? Self.maxWarmUpRetries : 0)
    }
    func startProcessRefresh() {
        stopProcesses()
        guard let view = secondaryView, secondaryWindow.isVisible, view.hasProcessRows, liveProcessProvider != nil else { return }
        loadProcesses(into: view, warmUpRetries: Self.maxWarmUpRetries)
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if let self, self.owner?.isPaused != true, self.owner?.isSuspendedForPower != true, let view = self.secondaryView, self.secondaryWindow.isVisible { self.loadProcesses(into: view, warmUpRetries: 0) }
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        processTimer = timer
    }
    private func loadProcesses(into targetPanel: ModulePanelView, snapshot latestSnapshot: (() -> AppSnapshot)? = nil, warmUpRetries: Int) {
        processTask?.cancel()
        processTask = targetPanel.hasProcessRows ? runProcessFetch(retries: warmUpRetries, isAlive: { [weak targetPanel] in targetPanel != nil }) { [weak targetPanel] panels, samples in
            guard let targetPanel else { return false }
            if let samples {
                (panels.latestProcesses, panels.latestProcessesAt) = (samples, panels.now())
                targetPanel.update(latestSnapshot?() ?? panels.snapshot, processes: samples)
                return false
            }
            if targetPanel.processes == nil { targetPanel.update(latestSnapshot?() ?? panels.snapshot, processes: nil) }
            return true
        } : nil
    }
    private func scheduleClose() {
        guard !isArranging, lockedModule == nil else { return }
        cancelClose()
        let work = DispatchWorkItem { [weak self] in self?.dismissForHover(pointer: NSEvent.mouseLocation) }
        closeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverGrace, execute: work)
    }
    private func cancelClose() {
        closeWork?.cancel()
        closeWork = nil
    }
    func dismissForHover(pointer: NSPoint) {
        if lockedModule == nil, Self.closesOnHoverExit(pointer: pointer, popup: cardAnchor, secondary: secondaryWindow.isVisible ? secondaryWindow.frame : nil) { dismissSecondary() }
    }

    // MARK: - Window & material helpers
    static func scaleHeaderText(for target: PanelDetailTarget) -> String? {
        guard target.scaleHeader, let maximum = target.scaleMaximum else { return nil }
        return MetricFormatter.shared.string(value: maximum, format: target.refs.first.flatMap { BuiltinMetrics.display(for: $0.name)?.format } ?? .temperature)
    }
    static func makeMaterial(size: NSSize) -> AccessibleMaterialView { AccessibleMaterialView(frame: NSRect(origin: .zero, size: size), cornerRadius: 16.5) }
    private static func hasScrollView(in window: NSWindow) -> Bool { window.contentView?.subviews.contains(where: { $0 is NSScrollView }) == true }
    static func updateInstalled(_ content: NSView, contentSize: NSSize, visibleSize: NSSize, in window: NSPanel, force: Bool = false, configureKeyLoop: Bool = false) {
        let needsScroll = contentSize.height > visibleSize.height, hasScroll = hasScrollView(in: window)
        guard force || window.contentView == nil || needsScroll != hasScroll else {
            if hasScroll, content.frame.size != contentSize { content.frame = NSRect(origin: .zero, size: contentSize) }
            if window.contentLayoutRect.size != visibleSize { window.setContentSize(visibleSize) }
            return
        }
        content.removeFromSuperview()
        let effect = makeMaterial(size: visibleSize), visibleRect = NSRect(origin: .zero, size: visibleSize)
        content.frame = NSRect(origin: .zero, size: needsScroll ? contentSize : visibleSize)
        if !needsScroll { content.autoresizingMask = [.width, .height] }
        effect.addSubview(needsScroll ? makeOverlayScrollView(frame: visibleRect, document: content) : content)
        window.contentView = effect
        window.setContentSize(visibleSize)
        guard configureKeyLoop else { return }
        content.layoutSubtreeIfNeeded()
        window.installFocusableKeyViewLoop(in: [effect], controlsOnly: true)
    }
}

/// Shared vibrancy surface tracking effective appearance and Reduce Transparency.
@MainActor
final class AccessibleMaterialView: NSVisualEffectView {
    private let delegatesReduceTransparencyBacking: Bool, activeState: NSVisualEffectView.State
    private let reduceTransparencyProvider: () -> Bool, roundedMaskRadius: CGFloat?, observers = ObserverBag()
    var onReduceTransparencyChange: ((Bool) -> Void)?
    private var lastMaskSize: NSSize = .zero

    init(
        frame: NSRect = .zero, material: NSVisualEffectView.Material = .popover,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow, activeState: NSVisualEffectView.State = .active,
        cornerRadius: CGFloat = 0, continuous: Bool = false, masksToRoundedBounds: Bool = false,
        delegatesReduceTransparencyBacking: Bool = false,
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        onReduceTransparencyChange: ((Bool) -> Void)? = nil, hosting content: NSView? = nil
    ) {
        (self.roundedMaskRadius, self.delegatesReduceTransparencyBacking, self.activeState, self.reduceTransparencyProvider, self.onReduceTransparencyChange) = (
            masksToRoundedBounds ? cornerRadius : nil, delegatesReduceTransparencyBacking, activeState, reduceTransparency, onReduceTransparencyChange
        )
        super.init(frame: frame)
        (self.material, self.blendingMode, state, wantsLayer) = (material, blendingMode, activeState, true)
        if cornerRadius > 0, let layer {
            (layer.cornerRadius, layer.cornerCurve, layer.masksToBounds) = (cornerRadius, continuous ? .continuous : .circular, true)
        }
        if let content {
            (content.frame, content.autoresizingMask) = (bounds, [.width, .height])
            addSubview(content)
        }
        applyAccessibilityTransparency()
        observers.add(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in self?.applyAccessibilityTransparency() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("AccessibleMaterialView is created in code") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAccessibilityTransparency()
    }
    override func layout() {
        super.layout()
        guard let radius = roundedMaskRadius, bounds.width > 1, bounds.height > 1, bounds.size != lastMaskSize else { return }
        lastMaskSize = bounds.size
        maskImage = Self.makeMask(size: bounds.size, path: CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
    }
    /// Replaces vibrancy with an opaque backing when Reduce Transparency is enabled.
    func applyAccessibilityTransparency(reduceTransparency: Bool? = nil) {
        let reduced = reduceTransparency ?? reduceTransparencyProvider()
        (wantsLayer, state) = (true, reduced ? .inactive : activeState)
        if reduced, !delegatesReduceTransparencyBacking { withAppearance { layer?.backgroundColor = DS.Color.panelSurfaceBacking.cgColor } }
        else { layer?.backgroundColor = nil }
        onReduceTransparencyChange?(reduced)
    }
    static func makeMask(size: NSSize, path: CGPath) -> NSImage {
        let fillColor = DS.Color.black.cgColor
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(fillColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
    }
}
