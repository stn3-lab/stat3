import AppKit
import QuartzCore
import Stat3Charts
import Stat3Model

// MARK: - Controller

/// The screen-edge monitor strip: a capsule hugging one screen edge that expands on
/// hover, pins on click, and lifts on a 0.3s long press for magnetic repositioning.
@MainActor
final class EdgeStripController {
    private struct DragSession {
        var start: NSPoint, centre: NSPoint = .zero, edge: EdgeStripEdge? = nil, size: NSSize = .zero, active = false, moved = false
        func freeFrame(at p: NSPoint) -> NSRect { NSRect(x: centre.x + p.x - start.x - size.width / 2, y: centre.y + p.y - start.y - size.height / 2, width: size.width, height: size.height) }
    }

    let content = EdgeStripContentView(), panel: PopupPanel, observers = ObserverBag()
    var onMove: ((EdgeStripEdge, Double) -> Void)?
    var window: NSWindow? { panel.isVisible ? panel : nil }
    var isVisible: Bool { panel.isVisible }
    var isDragging: Bool { drag?.active == true }
    var isBusy: Bool { isDragging || isLanding }

    private(set) var state: EdgeStripState = .collapsed, edge: EdgeStripEdge = .right, offset: Double = 0.5
    private(set) var isPinned = false, isArming = false, autoHideInFullScreen = true
    var isLanding = false
    private(set) var display: EdgeStripDisplay = .main, displayIdentifier: String?, references: [MetricRef] = [], screenRecoveryCount = 0

    private(set) var hasPlaced = false
    private var snapshot: AppSnapshot = .empty, isPaused = false, hovered = false
    nonisolated(unsafe) private(set) var hoverWork: DispatchWorkItem?
    nonisolated(unsafe) private(set) var longPressWork: DispatchWorkItem?
    private var drag: DragSession?, pendingPlacement: (edge: EdgeStripEdge, offset: Double)?
    private var canAutoReposition: Bool { panel.isVisible && !isBusy }
    private var pointerInside: Bool { panel.frame.contains(NSEvent.mouseLocation) }
    private var geometry: EdgeStripScreenGeometry? { EdgeStripScreens.geometry(for: display, displayID: displayIdentifier) }

    init() {
        panel = PopupPanel.makeFloating(size: EdgeStripLayout.size(.collapsed, edge: .right),
                                        allowsKey: false, hidesOnDeactivate: false, becomesKeyOnlyIfNeeded: true)
        (panel.level, panel.isReleasedWhenClosed, panel.contentView, content.strip) = (.floating, false, content, self)
        applyAutoHideInFullScreen(autoHideInFullScreen)
        setScreenObserver(active: true)
    }
    deinit {
        hoverWork?.cancel()
        longPressWork?.cancel()
    }

    func setDropHighlighted(_ highlighted: Bool) { content.isLifted = highlighted }
    func applyTheme() { content.applyTheme() }
    func applyAutoHideInFullScreen(_ hides: Bool) {
        autoHideInFullScreen = hides
        panel.collectionBehavior = EdgeStripLayout.collectionBehavior(autoHideInFullScreen: hides)
        WindowPresentation.configure(panel)
    }
    private func setScreenObserver(active: Bool) {
        guard active else { return observers.removeAll() }
        guard observers.isEmpty else { return }
        for (center, name, isScreen) in [(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, true), (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification, false)] {
            observers.add(name, center: center) { [weak self] in
                guard let self else { return }
                if isScreen {
                    self.screenRecoveryCount &+= 1
                    if self.isBusy { self.hasPlaced = false }
                }
                guard self.canAutoReposition, let geometry = self.geometry,
                      isScreen || ((self.display == .active || self.display == .main) && self.panel.frame != self.stripFrame(in: geometry)) else { return }
                self.place(in: geometry)
            }
        }
    }
    private func stripSize(_ s: EdgeStripState? = nil, edge e: EdgeStripEdge? = nil) -> NSSize { EdgeStripLayout.size(s ?? state, edge: e ?? edge, items: references.count) }
    private func stripFrame(state s: EdgeStripState? = nil, edge e: EdgeStripEdge? = nil, offset o: Double? = nil, in g: EdgeStripScreenGeometry) -> NSRect {
        let resolved = e ?? edge
        return EdgeStripLayout.frame(size: stripSize(s, edge: resolved), edge: resolved, offset: o ?? offset, geometry: g)
    }
    private func place(in geometry: EdgeStripScreenGeometry) {
        EdgeStripAnimation.cancel()
        EdgeStripAnimation.fade(content.readings, to: 1, over: 0)
        (content.isFloating, isArming, hasPlaced) = (false, false, true)
        content.setPinned(isPinned, animated: false)
        setEdge(edge)
        panel.setFrame(stripFrame(in: geometry), display: false)
        content.syncProgress()
    }
    /// Fixed order: level → direction → size.
    private func setEdge(_ newEdge: EdgeStripEdge) {
        let wanted: NSWindow.Level = newEdge == .top ? .statusBar : .floating
        if panel.level != wanted {
            panel.level = wanted
            if panel.isVisible { WindowPresentation.present(panel, regardless: true) }
        }
        (edge, content.edge) = (newEdge, newEdge)
    }
    func setVisible(
        _ visible: Bool, layout: SurfaceLayout?, snapshot: AppSnapshot, edge newEdge: EdgeStripEdge, offset newOffset: Double,
        display newDisplay: EdgeStripDisplay = .main, displayIdentifier newIdentifier: String? = nil, autoHideInFullScreen hidesInFullScreen: Bool = true
    ) {
        let refs = EdgeStripItems.references(in: layout)
        guard visible, !refs.isEmpty else { return close() }
        setScreenObserver(active: true)
        let placementChanged = newEdge != edge || abs(newOffset - offset) > 0.0001
        if placementChanged || refs.count != references.count || newDisplay != display || newIdentifier != displayIdentifier { hasPlaced = false }
        (references, display, displayIdentifier, self.snapshot) = (refs, newDisplay, newIdentifier, snapshot)
        if isBusy { pendingPlacement = placementChanged ? (newEdge, newOffset) : nil } else { (pendingPlacement, edge, offset) = (nil, newEdge, newOffset) }
        content.configure(references: refs, bindingTitles: EdgeStripItems.bindingTitles(in: layout))
        applyAutoHideInFullScreen(hidesInFullScreen)
        content.update(snapshot: snapshot, paused: isPaused)
        if !isBusy { if !hasPlaced || !panel.isVisible, let geometry { place(in: geometry) } else { setEdge(newEdge) } }
        WindowPresentation.present(panel, regardless: true)
    }
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        content.update(snapshot: snapshot, paused: paused)
    }
    func update(_ snapshot: AppSnapshot) {
        self.snapshot = snapshot
        guard panel.isVisible else { return }
        if display == .specific, canAutoReposition, let target = geometry,
           panel.screen.flatMap(EdgeStripScreens.identifier) != target.screenIdentifier,
           panel.frame != stripFrame(in: target) { place(in: target) }
        content.update(snapshot: snapshot, paused: isPaused)
    }
    func close() { teardown(hidePanel: true) }
    private func teardown(hidePanel: Bool) {
        if hidePanel {
            EdgeStripAnimation.cancel()
            panel.orderOut(nil)
        }
        [hoverWork, longPressWork].forEach { $0?.cancel() }
        (hoverWork, longPressWork, drag, pendingPlacement, hovered, isArming, isLanding) = (nil, nil, nil, nil, false, false, false)
        EdgeStripAnimation.fade(content.readings, to: 1, over: 0)
        (content.isLifted, content.isFloating) = (false, false)
        setScreenObserver(active: false)
    }
    private func setTimer(_ slot: inout DispatchWorkItem?, after delay: TimeInterval = 0, _ action: (@MainActor () -> Void)? = nil) {
        slot?.cancel()
        slot = action.map { work in DispatchWorkItem { MainActor.assumeIsolated(work) } }
        if let work = slot { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    }
    func hover(_ inside: Bool) {
        hovered = inside
        setTimer(&hoverWork)
        guard !isBusy else { return }
        if inside { return setState(.expanded) }
        guard !isPinned else { return }
        setTimer(&hoverWork, after: 0.25) { [weak self] in if let self, !self.isPinned { self.pointerInside ? self.hover(true) : self.setState(.collapsed) } }
    }
    func click() {
        guard !isBusy else { return }
        isPinned.toggle()
        content.setPinned(isPinned)
        let target: EdgeStripState = (isPinned || hovered) ? .expanded : .collapsed
        if state == target { EdgeStripAnimation.pulse(panel, edge: edge) { [weak self] in self?.content.rimFlash = $0 } } else { setState(target) }
    }
    private func setState(_ newState: EdgeStripState, animated: Bool = true) {
        guard state != newState else { return }
        state = newState
        if newState == .expanded { content.setStackHidden(false) }
        if let geometry { EdgeStripAnimation.move(panel, to: stripFrame(in: geometry), edge: edge, animated: animated) { [weak self] in self?.content.syncProgress() } }
        if newState == .collapsed { content.syncProgress() }
    }
    func pressBegan(at point: NSPoint) {
        guard !isBusy else { return }
        drag = DragSession(start: point)
        EdgeStripAnimation.fade(content.readings, to: 0.35, over: 0.3)
        setTimer(&longPressWork, after: 0.3) { [weak self] in
            guard let self, !self.isLanding, var session = self.drag else { return }
            EdgeStripAnimation.cancel()
            if self.state == .collapsed { self.setState(.expanded, animated: false) }
            (session.centre, session.edge, session.size, session.active) = (NSPoint(x: self.panel.frame.midX, y: self.panel.frame.midY), self.edge, self.stripSize(), true)
            (self.drag, self.content.isLifted, self.isArming) = (session, true, true)
            EdgeStripAnimation.move(self.panel, to: self.panel.frame, edge: self.edge, lift: DS.Metrics.edgeStripLift) { [weak self] in self?.isArming = false }
        }
    }
    private func cancelArmingIfNeeded() {
        guard isArming else { return }
        EdgeStripAnimation.cancel()
        isArming = false
    }
    private func clearPress() {
        setTimer(&longPressWork)
        (drag, content.isLifted, content.isFloating) = (nil, false, false)
        cancelArmingIfNeeded()
        EdgeStripAnimation.fade(content.readings, to: 1, over: 0.18)
    }
    func pressMoved(at point: NSPoint) {
        guard var session = drag else { return }
        let pastThreshold = hypot(point.x - session.start.x, point.y - session.start.y) > 3
        guard session.active else { return pastThreshold ? clearPress() : () }
        guard let geometry else { return }
        if pastThreshold { session.moved = true }
        cancelArmingIfNeeded()
        let previousVertical = edge.isVertical, candidate = session.freeFrame(at: point)
        let snapped = snap(candidate, attached: session.edge, allowFallback: false, in: geometry)
        if let target = snapped?.edge, target.isVertical != previousVertical { session.size = stripSize(edge: target) }
        (session.edge, content.isFloating, drag) = (snapped?.edge, snapped == nil, session)
        panel.setFrame(snapped.map { EdgeStripLayout.lifted($0.frame, edge: $0.edge) } ?? EdgeStripLayout.lifted(candidate, edge: edge, floating: true), display: true)
        if snapped != nil { content.syncProgress() }
    }
    func pressEnded(at point: NSPoint) {
        guard let session = drag else { return setTimer(&longPressWork) }
        clearPress()
        guard session.active else { return click() }
        guard let geometry else { return applyPendingPlacement() }
        if !session.moved {
            applyPendingPlacement(placeIfNeeded: false)
            return land(to: stripFrame(in: geometry), edge: edge, stretch: 0)
        }
        pendingPlacement = nil
        guard let target = snap(session.freeFrame(at: point), attached: session.edge, allowFallback: true, in: geometry) else { return applyPendingPlacement() }
        offset = target.offset
        land(to: target.frame, edge: target.edge, stretch: 12)
        onMove?(target.edge, target.offset)
    }
    private func applyPendingPlacement(placeIfNeeded: Bool = true) {
        if let deferred = pendingPlacement {
            (pendingPlacement, offset) = (nil, deferred.offset)
            setEdge(deferred.edge)
        }
        if placeIfNeeded, !hasPlaced, let geometry { place(in: geometry) }
    }
    private func snap(_ free: NSRect, attached: EdgeStripEdge?, allowFallback: Bool, in geometry: EdgeStripScreenGeometry) -> (edge: EdgeStripEdge, offset: Double, frame: NSRect)? {
        guard let target = EdgeStripLayout.snapEdge(for: free, attached: attached, allowFallback: allowFallback, in: geometry) else { return nil }
        let newOffset = target == .top ? 0.5 : EdgeStripLayout.offset(of: free, on: target, geometry: geometry)
        setEdge(target)
        return (target, newOffset, stripFrame(edge: target, offset: newOffset, in: geometry))
    }
    private func land(to target: NSRect, edge targetEdge: EdgeStripEdge, stretch: CGFloat) {
        isLanding = true
        EdgeStripAnimation.move(panel, to: target, edge: targetEdge, stretch: stretch) { [weak self] in
            guard let self else { return }
            self.isLanding = false
            self.applyPendingPlacement()
            self.content.syncProgress()
            if !self.isPinned, !self.pointerInside { self.setState(.collapsed) }
        }
    }
}

// MARK: - Content

/// Content view: `.popover` material masked by the capsule silhouette, a `CAShapeLayer` black
/// backdrop (faded out when pinned), pass-through readings, and a 1pt `CAShapeLayer` inner rim.
@MainActor
final class EdgeStripContentView: NSView {
    private struct IdentityKey: Equatable {
        let ref: MetricRef, bindingTitle: DisplayText?, display: MetricDisplay?, semantics: MetricSemantics?
        let language: ResolvedLanguage, declarationCount: Int, declarationHash: Int, hostSuffix: String
    }
    private struct SilhouetteKey: Equatable { let width: Int, height: Int, edge: EdgeStripEdge, floating: Bool }

    weak var strip: EdgeStripController?
    let readings = NSView(), miniRings = EdgeStripMiniRings(), stack = NSView()
    let caption = NSTextField(labelWithString: ""), material = AccessibleMaterialView(delegatesReduceTransparencyBacking: true)
    let backdropLayer = CAShapeLayer(), rimLayer = CAShapeLayer()
    private(set) var items: [EdgeStripItem] = [], reduceTransparency = false
    var references: [MetricRef] = []

    private var tracking: NSTrackingArea?, silhouetteKey: SilhouetteKey?, lastRenderKey: SurfaceRenderKey?, paused = false
    private var bindingTitles: [DisplayText?] = [], identityKeys: [IdentityKey?] = [], lastCollapsedAccessibilityValue: String?
    private var backdropOpacity: Float { (reduceTransparency || ink == .onBlack) ? 1 : 0 }
    var isLifted = false { didSet { updateLayerColors() } }
    var rimFlash: CGFloat = 0 { didSet { updateLayerColors() } }
    var isFloating = false { didSet { if isFloating != oldValue { needsLayout = true } } }
    var edge: EdgeStripEdge = .right { didSet { if edge != oldValue { (miniRings.isVertical, needsLayout) = (edge.isVertical, true) } } }
    private(set) var ink: DS.Color.EdgeStripInk = .onBlack {
        didSet {
            guard ink != oldValue else { return }
            items.forEach { $0.ink = ink }
            (miniRings.ink, caption.textColor) = (ink, ink.secondary)
            updateLayerColors()
        }
    }

    init() {
        super.init(frame: .zero)
        (wantsLayer, readings.wantsLayer, miniRings.isVertical) = (true, true, edge.isVertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        (backdropLayer.zPosition, rimLayer.fillColor, rimLayer.zPosition) = (1, nil, 3)
        readings.layer?.zPosition = 2
        (caption.font, caption.textColor, caption.alignment, caption.isHidden) = (DS.Font.edgeStripCaption, ink.secondary, .center, true)
        (caption.lineBreakMode, caption.maximumNumberOfLines) = (.byTruncatingTail, 1)
        [material, readings].forEach(addSubview)
        [backdropLayer, rimLayer].forEach { layer?.addSublayer($0) }
        [miniRings, stack].forEach(readings.addSubview)
        stack.addSubview(caption)
        material.onReduceTransparencyChange = { [weak self] in self?.setReduceTransparency($0) }
        setReduceTransparency(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("EdgeStripContentView is created in code") }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }

    func setPinned(_ pinned: Bool, animated: Bool = true) {
        ink = pinned ? .onSurface : .onBlack
        EdgeStripAnimation.fade(backdropLayer, to: backdropOpacity, over: animated ? 0.18 : 0, window: window)
    }
    private func setReduceTransparency(_ reduced: Bool) {
        (reduceTransparency, material.isHidden) = (reduced, reduced)
        EdgeStripAnimation.withoutActions { backdropLayer.opacity = backdropOpacity }
        updateLayerColors()
        readings.markForDisplayRecursively()
    }
    private func bindingTitle(at index: Int) -> DisplayText? { bindingTitles.indices.contains(index) ? bindingTitles[index] : nil }

    func configure(references: [MetricRef], bindingTitles: [DisplayText?] = []) {
        (self.references, self.bindingTitles, identityKeys) = (references, bindingTitles, Array(repeating: nil, count: references.count))
        while items.count < references.count {
            let item = EdgeStripItem(ink: ink, color: EdgeStripItems.color(for: items.count), valueHidden: paused)
            stack.addSubview(item)
            items.append(item)
        }
        for (index, item) in items.enumerated() {
            item.isHidden = index >= references.count
            if index < references.count { applyIdentity(to: item, at: index) }
        }
        miniRings.count = references.count
        updateContainerAccessibilityLabel()
        updateCollapsedAccessibilityValue()
        needsLayout = true
    }
    private func applyIdentity(to item: EdgeStripItem, at index: Int, snapshot: AppSnapshot? = nil, reading: ChartReading? = nil, descriptor: MetricDescriptor? = nil) {
        let ref = references[index], explicit = bindingTitle(at: index)
        item.setSymbol(EdgeStripItems.symbol(for: ref, descriptor: descriptor),
                       label: EdgeStripItems.name(for: ref, snapshot: snapshot, reading: reading, bindingTitle: explicit))
        let title = EdgeStripItems.label(for: ref, snapshot: snapshot, reading: reading, bindingTitle: explicit)
        if item.label.stringValue != title { (item.label.stringValue, item.label.toolTip) = (title, title) }
    }
    func setStackHidden(_ hidden: Bool) {
        guard stack.isHidden != hidden else { return }
        stack.isHidden = hidden
        if !hidden { items.prefix(references.count).forEach { $0.needsDisplay = true } }
        updateCollapsedAccessibilityValue()
    }
    func syncProgress() {
        let rail = edge.railThickness, full = edge.expandedThickness
        let progress = unitClamp(full > rail ? (edge.pick(bounds.width, bounds.height) - rail) / (full - rail) : 1)
        setStackHidden(progress <= 0.001 && strip?.state != .expanded)
        if abs(miniRings.alphaValue - (1 - progress)) > 0.0001 { (miniRings.alphaValue, miniRings.needsDisplay) = (1 - progress, true) }
        if abs(stack.alphaValue - progress) > 0.0001 { stack.alphaValue = progress }
    }
    func update(snapshot: AppSnapshot, paused: Bool) {
        let renderKey = SurfaceRenderKey.current(for: self), previousLanguage = lastRenderKey?.language
        if let previous = lastRenderKey, previous != renderKey { applyTheme() }
        lastRenderKey = renderKey
        let declarationCount = snapshot.declarations.count, declarationHash = declarationCount == 0 ? 0 : snapshot.declarations.hashValue
        var identityChanged = false
        miniRings.readings = (0..<min(references.count, items.count)).map { index in
            let chartReading = snapshot.reading(for: references[index]), descriptor = chartReading.primary.flatMap { snapshot.descriptors[$0.key.metric] }
            let key = IdentityKey(ref: references[index], bindingTitle: bindingTitle(at: index), display: chartReading.primary?.display,
                                  semantics: descriptor?.semantics, language: renderKey.language, declarationCount: declarationCount,
                                  declarationHash: declarationHash, hostSuffix: snapshot.disambiguatedTitle("", for: references[index]))
            if identityKeys[index] != key {
                applyIdentity(to: items[index], at: index, snapshot: snapshot, reading: chartReading, descriptor: descriptor)
                (identityKeys[index], identityChanged) = (key, true)
            }
            let reading = EdgeStripItems.reading(chartReading, color: EdgeStripItems.color(for: index), descriptor: descriptor), item = items[index]
            if item.value.stringValue != reading.text {
                item.value.stringValue = reading.text
                if !paused { item.setAccessibilityValue(reading.text) }
            }
            let shownFraction = paused ? nil : reading.fraction
            item.fraction = shownFraction
            return EdgeStripItems.Reading(text: reading.text, fraction: shownFraction, color: reading.color)
        }
        if identityChanged || previousLanguage != renderKey.language { updateContainerAccessibilityLabel() }
        setPaused(paused)
        updateCollapsedAccessibilityValue()
    }
    func setPaused(_ value: Bool) {
        let text = L10n.shared.text("popup.source.paused"), localizedChanged = caption.stringValue != text
        if localizedChanged { caption.stringValue = text }
        guard paused != value || (value && localizedChanged) else { return }
        (paused, caption.isHidden) = (value, !value)
        let accessibilityText = L10n.shared.text("settings.status.paused")
        items.forEach {
            if value { $0.fraction = nil }
            $0.value.isHidden = value
            $0.setAccessibilityValue(value ? accessibilityText : $0.value.stringValue)
        }
        updateCollapsedAccessibilityValue()
        needsLayout = true
    }
    private func updateContainerAccessibilityLabel() {
        let next = references.count == 1
            ? (items.first?.accessibilityLabel() ?? EdgeStripItems.name(for: references[0], bindingTitle: bindingTitle(at: 0)))
            : L10n.shared.text("edge.rings")
        if accessibilityLabel() != next { setAccessibilityLabel(next) }
    }
    private func updateCollapsedAccessibilityValue() {
        let entries = stack.isHidden ? items.prefix(references.count).map { ($0.accessibilityLabel() ?? $0.label.stringValue, $0.value.stringValue) } : []
        let next = EdgeStripItems.collapsedSummary(entries: entries, paused: paused)
        guard next != lastCollapsedAccessibilityValue else { return }
        lastCollapsedAccessibilityValue = next
        setAccessibilityValue(next)
    }
    override func accessibilityPerformPress() -> Bool {
        guard let strip, !strip.isBusy else { return false }
        strip.click()
        return true
    }
    func applyTheme() {
        lastRenderKey = SurfaceRenderKey.current(for: self)
        for (index, item) in items.enumerated() { item.color = EdgeStripItems.color(for: index) }
        miniRings.readings = miniRings.readings.enumerated().map {
            EdgeStripItems.Reading(text: $0.element.text, fraction: $0.element.fraction, color: EdgeStripItems.color(for: $0.offset))
        }
        readings.markForDisplayRecursively()
        updateLayerColors()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, tracking == nil { installTrackingArea(&tracking) }
    }
    override func mouseEntered(with event: NSEvent) { strip?.hover(true) }
    override func mouseExited(with event: NSEvent) { strip?.hover(false) }
    override func mouseDown(with event: NSEvent) { strip?.pressBegan(at: NSEvent.mouseLocation) }
    override func mouseDragged(with event: NSEvent) { strip?.pressMoved(at: NSEvent.mouseLocation) }
    override func mouseUp(with event: NSEvent) { strip?.pressEnded(at: NSEvent.mouseLocation) }

    override func layout() {
        super.layout()
        guard !bounds.isNull, let width = EdgeStripLayout.safePixelDimension(bounds.size.width),
              let height = EdgeStripLayout.safePixelDimension(bounds.size.height) else { return }
        if backdropLayer.superlayer == nil, let root = layer { [backdropLayer, rimLayer].forEach(root.addSublayer) }
        (material.frame, readings.frame) = (bounds, bounds)
        let key = SilhouetteKey(width: width, height: height, edge: edge, floating: isFloating)
        if key != silhouetteKey {
            silhouetteKey = key
            let fillPath = EdgeStripLayout.silhouettePath(in: bounds, edge: edge, floating: isFloating)
            let strokePath = EdgeStripLayout.silhouettePath(in: bounds.insetBy(dx: 0.5, dy: 0.5), edge: edge, closed: isFloating, floating: isFloating)
            EdgeStripAnimation.withoutActions { (backdropLayer.frame, backdropLayer.path, rimLayer.frame, rimLayer.path) = (bounds, fillPath, bounds, strokePath) }
            material.maskImage = AccessibleMaterialView.makeMask(size: bounds.size, path: fillPath)
        }
        syncProgress()
        miniRings.frame = EdgeStripLayout.miniRingsFrame(in: bounds, edge: edge)
        let visible = items.prefix(references.count)
        guard !visible.isEmpty else { return }
        let count = CGFloat(visible.count), item = EdgeStripItem.size, gap = DS.Metrics.edgeStripRingGap
        let itemW = edge.pick(48, item.width), along = edge.pick(item.height, item.width)
        let design = edge.size(thickness: edge.pick(itemW, item.height), length: count * along + (count - 1) * gap)
        let full = EdgeStripLayout.size(.expanded, edge: edge, items: visible.count)
        let scale = min(1, max(0, bounds.width / max(full.width, 1)), max(0, bounds.height / max(full.height, 1)))
        (stack.frame, stack.bounds) = (bounds.centered(size: NSSize(width: design.width * scale, height: design.height * scale)), NSRect(origin: .zero, size: design))
        let inkAlpha = paused ? 1 : unitClamp((scale - 0.5) / 0.35)
        for (index, view) in visible.enumerated() {
            let pos = CGFloat(index) * (along + gap)
            view.frame = NSRect(origin: edge.pick(NSPoint(x: 0, y: design.height - item.height - pos), NSPoint(x: pos, y: 0)), size: NSSize(width: itemW, height: item.height))
            if abs(view.value.alphaValue - inkAlpha) > 0.001 { view.value.alphaValue = inkAlpha }
        }
        let cw = min(design.width, caption.intrinsicContentSize.width), ch: CGFloat = 14
        caption.frame = NSRect(x: (design.width - cw) / 2, y: EdgeStripItem.valueTop + (EdgeStripItem.valueHeight - ch) / 2, width: cw, height: ch)
    }
    private func updateLayerColors() {
        withAppearance { EdgeStripAnimation.withoutActions {
            backdropLayer.fillColor = (reduceTransparency && ink == .onSurface ? DS.Color.panelSurfaceBacking : DS.Color.black).cgColor
            rimLayer.strokeColor = ink.rim(lifted: isLifted, flash: rimFlash).cgColor
        } }
    }
}

/// One expanded group: a 44pt ring with a centred SF Symbol, its reading, and its short label.
@MainActor
final class EdgeStripItem: NSView {
    let value = NSTextField(labelWithString: MetricFormatter.missing), label = NSTextField(labelWithString: "")
    static let valueHeight: CGFloat = 16, labelHeight: CGFloat = 13
    static var size: NSSize { NSSize(width: DS.Metrics.edgeStripRing, height: DS.Metrics.edgeStripItemHeight) }
    static var valueTop: CGFloat { labelHeight + 2 }
    override var isOpaque: Bool { false }

    var fraction: Double? { didSet { if fraction != oldValue, !isHiddenOrHasHiddenAncestor { needsDisplay = true } } }
    var color: NSColor { didSet { if color != oldValue { needsDisplay = true } } }
    var ink: DS.Color.EdgeStripInk = .onBlack { didSet { if ink != oldValue { (value.textColor, label.textColor, needsDisplay) = (ink.value, ink.secondary, true) } } }
    private var symbol = "cpu"

    init(ink: DS.Color.EdgeStripInk = .onBlack, color: NSColor = DS.Color.data(.primary), valueHidden: Bool = false) {
        (self.ink, self.color) = (ink, color)
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.valueIndicator)
        setAccessibilityValue(MetricFormatter.missing)
        (value.font, value.isHidden, value.alignment, value.textColor, value.lineBreakMode, value.maximumNumberOfLines) = (DS.Font.edgeStripValue, valueHidden, .center, ink.value, .byTruncatingTail, 1)
        (label.font, label.alignment, label.textColor, label.lineBreakMode, label.maximumNumberOfLines) = (DS.Font.edgeStripLabel, .center, ink.secondary, .byTruncatingTail, 1)
        [value, label].forEach(addSubview)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("EdgeStripItem is created in code") }

    func setSymbol(_ symbol: String, label: String) {
        guard self.symbol != symbol || accessibilityLabel() != label else { return }
        self.symbol = symbol
        setAccessibilityLabel(label)
        needsDisplay = true
    }
    override func layout() {
        (label.frame, value.frame) = (NSRect(x: 0, y: 0, width: bounds.width, height: Self.labelHeight),
                                      NSRect(x: 0, y: Self.valueTop, width: bounds.width, height: Self.valueHeight))
    }
    override func draw(_ dirtyRect: NSRect) {
        let side = DS.Metrics.edgeStripRing
        guard side.isFinite, side > 0, bounds.width > 0, bounds.height >= side else { return }
        let ringRect = NSRect(x: (bounds.width - side) / 2, y: bounds.height - side, width: side, height: side), s = side * 0.42
        drawSingleDial(center: NSPoint(x: ringRect.midX, y: ringRect.midY), diameter: side, fraction: fraction, color: color, track: ink.track)
        Self.drawSymbol(symbol, in: ringRect.centered(size: NSSize(width: s, height: s)), color: ink.secondary, pointSize: s, hierarchical: true)
    }
}

/// The collapsed rail's mini rings, with a reserved `+N` overflow band when clamped.
@MainActor
final class EdgeStripMiniRings: NSView {
    var readings: [EdgeStripItems.Reading] = [] { didSet { if readings != oldValue, alphaValue > 0.001 { needsDisplay = true } } }
    var count = 4 { didSet { if count != oldValue { needsDisplay = true } } }
    var isVertical = true { didSet { if isVertical != oldValue { needsDisplay = true } } }
    var ink: DS.Color.EdgeStripInk = .onBlack { didSet { if ink != oldValue { needsDisplay = true } } }
    private var capacity: Int { EdgeStripMiniRingLayout.capacity(in: bounds, vertical: isVertical) }
    var overflowCount: Int { max(0, count - visibleCount) }
    var visibleCount: Int { capacity > 0 ? (count > capacity ? min(count, EdgeStripMiniRingLayout.capacity(in: ringBounds, vertical: isVertical)) : count) : 0 }
    var ringBounds: NSRect { EdgeStripMiniRingLayout.ringBounds(in: bounds, vertical: isVertical, hasOverflow: count > capacity) }
    var cueRect: NSRect { EdgeStripMiniRingLayout.cueRect(in: bounds, vertical: isVertical, overflowCount: overflowCount) }
    override func draw(_ dirtyRect: NSRect) {
        let shown = visibleCount
        guard shown > 0, let layout = EdgeStripMiniRingLayout(count: shown, in: ringBounds, vertical: isVertical) else { return }
        for (index, center) in layout.centres.enumerated() {
            let reading = index < readings.count ? readings[index] : nil
            drawSingleDial(center: center, diameter: layout.diameter, fraction: reading?.fraction, color: reading?.color ?? ink.track, track: ink.track)
        }
        if overflowCount > 0 { TextDraw.draw("+\(overflowCount)", in: cueRect, font: DS.Font.edgeStripLabel, color: ink.secondary) }
    }
}
