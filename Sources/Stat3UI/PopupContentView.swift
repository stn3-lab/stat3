import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// One card and the slot it renders.
@MainActor
struct PopupCardEntry { let view: CardView, cardIndex: Int }

/// The popup's content: a 1D vertical stack of cards, a control bar, and optional edit-mode
/// remove badges, drag-to-reorder, and control-library drop targets.
@MainActor
final class PopupContentView: FlippedLeafView {
    static let removeBadgeIdentifier = "popup.edit.remove"
    static let barControls: [ToolSlot] = [.pause, .editMenu, .settings, .quit]
    static let menuTools: [ToolSlot] = [.activityMonitor, .terminal, .diskUtility, .systemSettings]
    private static let emptyStateHeight: CGFloat = 64

    enum ToolbarAction: Int { case pause, edit, settings, quit, undo, reset }

    private struct DragState {
        let index: Int, start: NSPoint, originFrame: NSRect
        var dropTarget: SurfaceKind?, proxy: NSView?
    }

    let rows: [PopupCardEntry], isEditing: Bool, toolRow: ToolRow
    var diskSettings: ModulePanelSettings?
    var onMove: ((Int, Int) -> Void)?, onRemove, onSelectCard, onClickCard: ((Int) -> Void)?
    var onDropControl: ((ControlLibraryDragPayload, Int) -> Void)?
    var onDone: (() -> Void)?, onAction: ((ToolbarAction) -> Void)?
    var dropTargetAt: ((Int, NSPoint) -> SurfaceKind?)?, onDropTargetChanged: ((SurfaceKind?) -> Void)?
    var onMoveToSurface: ((Int, SurfaceKind) -> Void)?, onHoverCard: ((Int?) -> Void)?

    private var spacing: CGFloat { isEditing ? DS.Metrics.popupEditCardSpacing : DS.Metrics.cardSpacing }
    private lazy var toolbarStack = makeBarStack(rightInset: DS.Metrics.popupInset, spacing: 8)
    private var editBarStack: NSStackView?, doneButton: DonePillButton?, removeButtons: [Int: NSButton] = [:], toolbarButtons: [ToolSlot: NSButton] = [:]
    private let systemSettingsMenu = SystemSettingsMenu()
    private var toolsButton: NSButton?, sourceDot: NSView?, cardTracking: NSTrackingArea?, sourceLabel, emptyLabel, noteLabel: NSTextField?
    private var clickCardIndex: Int?, dropInsertion: Int?, drag: DragState?
    private(set) var isPaused = false, isSafeMode = false, cardFrames: [Int: NSRect] = [:]
    var sourceStopped = false { didSet { if sourceStopped != oldValue { applySourceState() } } }
    private(set) var hoveredCard: Int? { didSet { if hoveredCard != oldValue { applyHoverWash() } } }
    private(set) var keyboardCard: Int? { didSet { rows.forEach { $0.view.keyboardFocusRing = $0.cardIndex == keyboardCard } } }
    var openPanelCardIndex: Int? { didSet { applyHoverWash() } }
    var selectedCard: Int? { didSet { if selectedCard != oldValue { rows.forEach { $0.view.isSelected = $0.cardIndex == selectedCard } } } }
    private var hoveredToolButton: NSButton? {
        didSet {
            guard hoveredToolButton !== oldValue else { return }
            oldValue?.layer?.backgroundColor = nil
            applyToolHoverColor()
        }
    }

    init(rows: [PopupCardEntry], isEditing: Bool, toolRow: ToolRow = .factory, diskSettings: ModulePanelSettings? = nil) {
        (self.rows, self.isEditing, self.toolRow, self.diskSettings) = (rows, isEditing, toolRow, diskSettings)
        super.init(frame: .zero)
        for entry in rows {
            entry.view.reservesHeaderTrailingClearance = isEditing
            entry.view.onPress = { [weak self] in (self?.isEditing == true ? self?.onSelectCard : self?.onClickCard)?(entry.cardIndex) }
            addSubview(entry.view)
        }
        buildToolbar()
        if rows.isEmpty {
            let label = Self.makeWrappedLabel(L10n.shared.text(isEditing ? "popup.edit.empty" : "popup.empty"), font: DS.Font.control, color: DS.Color.secondaryLabel, alignment: .center)
            emptyLabel = label
            addSubview(label)
        }
        guard isEditing else { return }
        buildEditingControls()
        registerForDraggedTypes([ControlLibraryPasteboard.type])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTheme()
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishDrag() }
        super.viewWillMove(toWindow: newWindow)
    }

    private var noteBottom: CGFloat? { noteLabel.map { 6 + ceil($0.fittingSize.height) } }
    private var topInset: CGFloat { noteBottom.map { $0 + 4 } ?? DS.Metrics.popupInset }
    var contentSize: NSSize {
        let height = isSafeMode
            ? (noteBottom.map { $0 + DS.Metrics.popupInset } ?? DS.Metrics.popupInset * 2)
            : topInset + rows.reduce(0) { $0 + $1.view.cardHeight + spacing } + (emptyLabel != nil ? Self.emptyStateHeight : 0) + DS.Metrics.toolbarHeight * (isEditing ? 2 : 1) + DS.Metrics.popupInset
        return NSSize(width: DS.Metrics.popupWidth, height: height)
    }

    override func layout() {
        let inset = DS.Metrics.popupInset, h = DS.Metrics.toolbarHeight, contentWidth = max(0, bounds.width - inset * 2)
        noteLabel?.frame = NSRect(x: inset, y: 6, width: contentWidth, height: ceil(noteLabel?.fittingSize.height ?? 0))
        noteLabel?.alignment = TextDraw.leadingAlignment(isRTL: isRTL)
        cardFrames.removeAll()
        if !isSafeMode {
            var y = topInset
            for entry in rows {
                syncDirection(to: entry.view)
                let frame = NSRect(x: 0, y: y, width: entry.view.cardWidth, height: entry.view.cardHeight)
                (entry.view.frame, cardFrames[entry.cardIndex]) = (frame, frame)
                entry.view.layoutSubtreeIfNeeded()
                y += frame.height + spacing
            }
            if let emptyLabel {
                let textHeight = max(1, min(Self.emptyStateHeight, ceil(emptyLabel.fittingSize.height)))
                emptyLabel.frame = NSRect(x: inset, y: y + (Self.emptyStateHeight - textHeight) / 2, width: contentWidth, height: textHeight)
                y += Self.emptyStateHeight
            }
            toolbarStack.edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
            for (stack, barY) in [(toolbarStack as NSStackView?, y), (isEditing ? editBarStack : nil, y + h)] {
                stack?.frame = NSRect(x: 0, y: barY, width: bounds.width, height: h)
                stack?.layoutSubtreeIfNeeded()
            }
            if let label = sourceLabel { label.lineBreakMode = label.frame.width + 0.5 < label.intrinsicContentSize.width ? .byTruncatingTail : .byClipping }
            let size = DS.Metrics.popupRemoveBadgeSize, pad = DS.Metrics.popupRemoveBadgeInset
            for (index, b) in removeButtons {
                if let f = cardFrames[index] { b.frame = mirror(NSRect(x: f.maxX - pad - size, y: f.minY + pad, width: size, height: size), in: f) }
            }
        }
        setFrameSize(NSSize(width: bounds.width, height: contentSize.height))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !isSafeMode else { return }
        let inset = DS.Metrics.popupInset, ruleWidth = bounds.width - inset * 2
        if !isEditing {
            let ys = zip(rows, rows.dropFirst()).compactMap { p, n in cardFrames[p.cardIndex].flatMap { a in cardFrames[n.cardIndex].map { (a.maxY + $0.minY) / 2 } } }
            for y in ys + (toolbarStack.frame.minY > 0 ? [toolbarStack.frame.minY] : []) { drawHairline(x: inset, y: y - 0.5, width: ruleWidth, color: DS.Color.popupRule) }
        }
        if let dropInsertion {
            let y = cardFrames[dropInsertion]?.minY ?? rows.last.flatMap { cardFrames[$0.cardIndex]?.maxY } ?? topInset
            drawHairline(x: inset, y: y - 1, width: ruleWidth, height: 2, color: DS.Color.data(.accent))
        }
    }

    func update(_ snapshot: AppSnapshot) {
        let oldHeight = contentSize.height
        rows.forEach { $0.view.update(snapshot, diskSettings: diskSettings) }
        if contentSize.height != oldHeight { needsLayout = true }
    }
    func setPaused(_ paused: Bool) {
        guard !isSafeMode, isPaused != paused else { return }
        isPaused = paused
        if let b = toolbarButtons[.pause] {
            let title = L10n.shared.text(paused ? "tool.resume" : "tool.pause")
            (b.image, b.toolTip) = (.sfSymbol(paused ? "play.fill" : "pause.fill", accessibilityDescription: title, size: 15), title)
            b.setAccessibilityLabel(title)
        }
        applySourceState()
        setNote(paused ? L10n.shared.text("popup.pausedNote") : nil, color: DS.Color.data(.accent))
    }
    func setSafeMode(_ reason: String?) {
        guard reason != nil || isSafeMode else { return }
        (isSafeMode, isPaused) = (reason != nil, reason != nil ? false : isPaused)
        if isSafeMode {
            finishDrag()
            let hadHover = hoveredCard != nil
            (hoveredToolButton, hoveredCard, keyboardCard, clickCardIndex) = (nil, nil, nil, nil)
            if hadHover { onHoverCard?(nil) }
        }
        setNote(reason, color: DS.Color.secondaryLabel)
        let barViews: [NSView] = Array(toolbarButtons.values) + Array(removeButtons.values)
            + [toolbarStack, editBarStack, toolsButton, sourceDot, sourceLabel, emptyLabel].compactMap { $0 }
        (rows.map(\.view) + barViews).forEach { $0.isHidden = isSafeMode }
    }
    func refreshTheme() {
        if isPaused { noteLabel?.textColor = DS.Color.data(.accent) }
        applySourceState()
        withAppearance { removeButtons.values.forEach(Self.applyRemoveBadgeColors) }
        applyToolHoverColor()
        doneButton?.refreshAppearance()
        rows.forEach { $0.view.refreshTheme() }
        needsDisplay = true
    }
    private func applyToolHoverColor() {
        if let button = hoveredToolButton, button.isEnabled { withAppearance { button.layer?.backgroundColor = DS.Color.ink(0.10).cgColor } }
    }
    private func setNote(_ text: String?, color: NSColor) {
        noteLabel?.removeFromSuperview()
        noteLabel = text.map {
            let l = Self.makeWrappedLabel($0, font: DS.Font.body, color: color)
            l.setAccessibilityLabel($0)
            addSubview(l)
            return l
        }
        needsLayout = true
    }
    private func applySourceState() {
        let (dotColor, key): (NSColor, LocalizationKey) = sourceStopped
            ? (DS.Color.tertiaryLabel, "popup.source.stopped")
            : isPaused ? (DS.Color.statusOff, "popup.source.paused") : (DS.Color.statusOn, "popup.source.local")
        let text = L10n.shared.text(key)
        withAppearance { sourceDot?.layer?.backgroundColor = dotColor.cgColor }
        sourceLabel?.stringValue = text
        [sourceLabel, sourceDot].forEach { $0?.setAccessibilityLabel(text) }
        needsLayout = true
    }

    // MARK: - Tracking, hover, keyboard focus
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea(&cardTracking, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect])
    }
    override func mouseMoved(with event: NSEvent) {
        let tool = isEditing ? nil : (Array(toolbarButtons.values) + [toolsButton].compactMap { $0 }).first { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }
        updatePointerHover(tool: tool, card: cardIndex(at: localPoint(event)))
    }
    override func mouseExited(with event: NSEvent) { updatePointerHover(tool: nil, card: nil) }
    private func updatePointerHover(tool: NSButton?, card: Int?) {
        hoveredToolButton = tool
        guard !isEditing else { return }
        hoveredCard = card
        onHoverCard?(card)
    }
    func setHoveredCard(_ index: Int?) { hoveredCard = index }
    func setKeyboardCard(_ index: Int?) { keyboardCard = index }
    private func applyHoverWash() { rows.forEach { $0.view.isHovered = $0.cardIndex == (hoveredCard ?? openPanelCardIndex) } }
    static func steppedIndex(current: Int?, count: Int, delta: Int) -> Int? { count > 0 ? (current.map { ($0 + delta + count) % count } ?? (delta < 0 ? count - 1 : 0)) : nil }
    @discardableResult
    func moveKeyboardCard(by delta: Int) -> Int? {
        let indices = rows.map(\.cardIndex).sorted()
        guard let next = Self.steppedIndex(current: keyboardCard.flatMap(indices.firstIndex), count: indices.count, delta: delta) else { return nil }
        keyboardCard = indices[next]
        return keyboardCard
    }

    // MARK: - Hit testing & card drag/click
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEditing else { return super.hitTest(point) }
        guard let hit = super.hitTest(point) else { return nil }
        return (hit as? NSButton)?.isEnabled == true ? hit : self
    }
    override func mouseDown(with event: NSEvent) {
        let point = localPoint(event)
        guard isEditing else { return clickCardIndex = cardIndex(at: point) }
        if let index = cardIndex(at: point), let frame = cardFrames[index] { drag = DragState(index: index, start: point, originFrame: frame) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard isEditing, var current = drag else { return }
        let point = localPoint(event)
        if current.proxy == nil {
            guard hypot(point.x - current.start.x, point.y - current.start.y) >= 3 else { return }
            current.proxy = makeDragProxy(for: current.index, frame: current.originFrame)
        }
        current.proxy?.frame.origin = NSPoint(x: current.originFrame.minX + point.x - current.start.x, y: current.originFrame.minY + point.y - current.start.y)
        let target = dropTargetAt?(current.index, screenPoint(for: event))
        if target != current.dropTarget {
            current.dropTarget = target
            onDropTargetChanged?(target)
        }
        drag = current
    }
    override func mouseUp(with event: NSEvent) {
        let point = localPoint(event)
        guard isEditing else {
            if let index = clickCardIndex, cardFrames[index]?.contains(point) == true { onClickCard?(index) }
            return clickCardIndex = nil
        }
        guard let current = drag else { return }
        defer { finishDrag() }
        if current.proxy == nil {
            if cardFrames[current.index]?.contains(point) == true { onSelectCard?(current.index) }
        } else if let target = dropTargetAt?(current.index, screenPoint(for: event)) ?? current.dropTarget {
            onMoveToSurface?(current.index, target)
        } else if case let dest = insertionIndex(at: point), dest != current.index, dest != current.index + 1 {
            onMove?(current.index, dest)
        }
    }
    private func cardView(at index: Int) -> CardView? { rows.first { $0.cardIndex == index }?.view }
    private func localPoint(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }
    private func screenPoint(for event: NSEvent) -> NSPoint { window?.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero)).origin ?? .zero }
    private func cardIndex(at point: NSPoint) -> Int? { cardFrames.first { $0.value.contains(point) }?.key }
    private func insertionIndex(at point: NSPoint) -> Int { rows.first { cardFrames[$0.cardIndex].map { point.y < $0.midY } == true }?.cardIndex ?? rows.count }
    private func makeDragProxy(for index: Int, frame: NSRect) -> NSView? {
        guard let view = cardView(at: index) else { return nil }
        view.alphaValue = 0.3
        let proxy = NSView(frame: frame)
        proxy.wantsLayer = true
        if let layer = proxy.layer {
            withAppearance {
                (layer.cornerRadius, layer.backgroundColor, layer.contents) = (7.5, DS.Color.ink(0.08).cgColor, view.cachedBitmap()?.cgImage)
                (layer.shadowColor, layer.shadowOpacity, layer.shadowRadius, layer.shadowOffset) = (DS.Color.black.cgColor, 0.22, 10, CGSize(width: 0, height: -2))
            }
        }
        addSubview(proxy)
        return proxy
    }
    func finishDrag() {
        clearDropInsertion()
        guard let current = drag else { return }
        cardView(at: current.index)?.alphaValue = 1
        current.proxy?.removeFromSuperview()
        drag = nil
        if current.dropTarget != nil { onDropTargetChanged?(nil) }
    }

    // MARK: - Toolbar & editing controls
    private static func appURL(for tool: ToolSlot) -> URL? { tool.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } }
    private static func applyRemoveBadgeColors(_ button: NSButton) {
        if let layer = button.layer { (layer.backgroundColor, layer.borderColor) = (DS.Color.controlBackground.cgColor, DS.Color.popupRule.cgColor) }
    }
    private static func makeWrappedLabel(_ text: String, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left) -> NSTextField {
        let label = makeSettingsLabel(text, font: font, color: color, wrapping: true, lines: 0)
        (label.alignment, label.preferredMaxLayoutWidth) = (alignment, DS.Metrics.popupWidth - DS.Metrics.popupInset * 2)
        return label
    }
    private final class BorderlessToolbarButton: NSButton {
        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    }

    private func makeButton(
        title: String, action: Selector, tag: Int = 0, symbol: String? = nil, size: CGFloat = 0,
        cornerRadius: CGFloat? = nil, width: CGFloat? = nil, height: CGFloat? = nil, pointSize: CGFloat? = nil, weight: NSFont.Weight = .regular
    ) -> NSButton {
        let b = BorderlessToolbarButton(frame: .zero)
        (b.title, b.target, b.action, b.isBordered, b.bezelStyle, b.tag, b.toolTip) = ("", self, action, false, .regularSquare, tag, title)
        b.setAccessibilityLabel(title)
        if let symbol {
            (b.contentTintColor, b.imagePosition, b.imageScaling, b.image) = (DS.Color.secondaryLabel, .imageOnly, .scaleProportionallyDown, .sfSymbol(symbol, accessibilityDescription: title, pointSize: pointSize, weight: weight, size: size))
        } else { b.attributedTitle = NSAttributedString(string: title, attributes: [.font: DS.Font.control, .foregroundColor: DS.Color.secondaryLabel]) }
        if let cornerRadius {
            b.wantsLayer = true
            b.layer?.cornerRadius = cornerRadius
        }
        if width != nil || height != nil { b.pin(width: width, height: height) }
        return b
    }
    private func makeBarStack(rightInset: CGFloat, spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: DS.Metrics.toolbarHeight))
        (stack.orientation, stack.alignment, stack.spacing, stack.translatesAutoresizingMaskIntoConstraints, stack.edgeInsets) = (.horizontal, .centerY, spacing, true, NSEdgeInsets(top: 0, left: DS.Metrics.popupInset, bottom: 0, right: rightInset))
        addSubview(stack)
        return stack
    }
    private func buildToolbar() {
        let dot = NSView(frame: .zero), label = makeSettingsLabel("", font: DS.Font.control, color: DS.Color.secondaryLabel)
        (dot.wantsLayer, label.lineBreakMode) = (true, .byClipping)
        dot.layer?.cornerRadius = 3
        dot.pin(width: 6, height: 6)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let tools = makeButton(title: L10n.shared.text("popup.tools"), action: #selector(toolsClicked(_:)), symbol: "wrench.and.screwdriver", size: 14, cornerRadius: 6, width: 22, height: 22)
        (sourceDot, sourceLabel, toolsButton) = (dot, label, tools)
        let barButtons: [NSButton] = Self.barControls.enumerated().compactMap { index, tool in
            guard tool != .editMenu || !toolRow.hidden.contains(tool) else { return nil }
            let b = makeButton(title: L10n.shared.text(tool.titleKey), action: #selector(actionClicked(_:)), tag: index, symbol: tool.symbol, size: 15, cornerRadius: 6, width: 22, height: 22)
            toolbarButtons[tool] = b
            return b
        }
        ([tools] + barButtons).forEach { $0.isEnabled = !isEditing }
        toolbarStack.setViews([dot, label, tools], in: .leading)
        toolbarStack.setViews(barButtons, in: .trailing)
        [dot, label].forEach { toolbarStack.setCustomSpacing(5, after: $0) }
        applySourceState()
    }
    static func toolHint(_ tool: ToolSlot, isInstalled: Bool) -> String {
        let title = L10n.shared.text(tool.titleKey)
        return isInstalled ? title : L10n.shared.text("tool.unavailable", title)
    }
    private func buildEditingControls() {
        let undo = makeButton(title: L10n.shared.text("popup.edit.undo"), action: #selector(actionClicked(_:)), tag: ToolbarAction.undo.rawValue, symbol: "arrow.uturn.backward", size: 13, width: 18, height: 20)
        let reset = makeButton(title: L10n.shared.text("popup.edit.reset"), action: #selector(actionClicked(_:)), tag: ToolbarAction.reset.rawValue, height: 18)
        let done = DonePillButton(frame: .zero), editBar = makeBarStack(rightInset: DS.Metrics.popupInset, spacing: 12)
        done.onPress = { [weak self] in self?.onDone?() }
        done.pin(width: 72, height: 24)
        editBar.setViews([undo, reset, done], in: .trailing)
        editBar.setCustomSpacing(4, after: undo)
        (editBarStack, doneButton) = (editBar, done)
        let removeTitle = L10n.shared.text("popup.edit.remove")
        withAppearance {
            for entry in rows {
                let b = makeButton(title: removeTitle, action: #selector(removeClicked(_:)), tag: entry.cardIndex, symbol: "minus", size: 9,
                                   cornerRadius: DS.Metrics.popupRemoveBadgeSize / 2, pointSize: 8.5, weight: .semibold)
                (b.bezelStyle, b.focusRingType) = (.regularSquare, .none)
                b.layer?.borderWidth = 1
                b.setButtonType(.momentaryChange)
                b.setAccessibilityIdentifier(Self.removeBadgeIdentifier)
                addSubview(b)
                Self.applyRemoveBadgeColors(b)
                removeButtons[entry.cardIndex] = b
            }
        }
    }

    // MARK: - Control library drops & actions
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditing, let payload = ControlLibraryPasteboard.payload(from: sender), payload.kind != .row else { return [] }
        (dropInsertion, needsDisplay) = (insertionIndex(at: convert(sender.draggingLocation, from: nil)), true)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearDropInsertion() }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { clearDropInsertion() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearDropInsertion() }
        return ControlLibraryPasteboard.payload(from: sender).map { acceptLibraryDrop($0, at: convert(sender.draggingLocation, from: nil)) } ?? false
    }
    private func clearDropInsertion() {
        guard dropInsertion != nil else { return }
        (dropInsertion, needsDisplay) = (nil, true)
    }
    @discardableResult
    func acceptLibraryDrop(_ payload: ControlLibraryDragPayload, at point: NSPoint) -> Bool {
        guard isEditing, payload.kind != .row else { return false }
        onDropControl?(payload, insertionIndex(at: point))
        return true
    }
    @objc private func toolsClicked(_ sender: NSButton) {
        let menu = NSMenu()
        menu.items = Self.menuTools.map { tool in
            let url = Self.appURL(for: tool), item = NSMenuItem(title: Self.toolHint(tool, isInstalled: url != nil), action: #selector(menuToolClicked(_:)), keyEquivalent: "")
            (item.target, item.representedObject, item.isEnabled, item.image) = (self, tool, url != nil, url.map { Self.fileIcon(forPath: $0.path, size: 16) })
            return item
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }
    @objc private func menuToolClicked(_ sender: NSMenuItem) {
        guard let tool = sender.representedObject as? ToolSlot else { return }
        if tool == .systemSettings, let b = toolsButton { systemSettingsMenu.popUp(relativeTo: NSRect(x: b.bounds.maxX - 1, y: 0, width: 0, height: 0), of: b) }
        else if let url = Self.appURL(for: tool) { NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) }
    }
    @objc private func actionClicked(_ sender: NSButton) { if let action = ToolbarAction(rawValue: sender.tag) { onAction?(action) } }
    @objc private func removeClicked(_ sender: NSButton) { onRemove?(sender.tag) }
}

/// Thirteen macOS System Settings deep links; pane names stay in English.
struct SystemSettingsPane: Hashable, Sendable {
    let title: String, rawValue: String
    var url: URL? { URL(string: "x-apple.systempreferences:" + rawValue) }

    static let allCases: [SystemSettingsPane] = [
        ("Appearance", "com.apple.Appearance-Settings.extension"), ("Battery", "com.apple.Battery-Settings.extension"),
        ("Bluetooth", "com.apple.BluetoothSettings"), ("Date & Time", "com.apple.Date-Time-Settings.extension"),
        ("Displays", "com.apple.Displays-Settings.extension"), ("Keyboard", "com.apple.Keyboard-Settings.extension"),
        ("Mouse", "com.apple.Mouse-Settings.extension"), ("Network", "com.apple.Network-Settings.extension"),
        ("Sharing", "com.apple.Sharing-Settings.extension"), ("Sound", "com.apple.Sound-Settings.extension"),
        ("Storage", "com.apple.settings.Storage"), ("Time Machine", "com.apple.Time-Machine-Settings.extension"),
        ("Wi-Fi", "com.apple.wifi-settings-extension"),
    ].map(SystemSettingsPane.init)
}

/// Native menu opened by the toolbar's System Settings slot; unparseable pane links stay disabled with a reason.
@MainActor
final class SystemSettingsMenu: NSObject {
    static var appIsInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") != nil }

    func makeMenu() -> NSMenu {
        let title = L10n.shared.text("tool.systemSettings"), menu = NSMenu(title: title)
        guard Self.appIsInstalled else {
            let missing = NSMenuItem(title: L10n.shared.text("tool.unavailable", title), action: nil, keyEquivalent: "")
            missing.isEnabled = false
            menu.items = [missing]
            return menu
        }
        menu.items = SystemSettingsPane.allCases.map { pane in
            let item = NSMenuItem(title: pane.title, action: #selector(openPane(_:)), keyEquivalent: "")
            (item.target, item.representedObject, item.isEnabled) = (self, pane.url, pane.url != nil)
            if pane.url == nil { item.toolTip = L10n.shared.text("tool.systemSettings.unavailableLink", pane.title) }
            return item
        }
        return menu
    }
    func popUp(relativeTo rect: NSRect, of view: NSView) { makeMenu().popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.minY), in: view) }
    @objc private func openPane(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) } }
}
