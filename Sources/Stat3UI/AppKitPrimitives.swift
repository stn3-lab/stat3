import AppKit
import Stat3Charts
import Stat3Model

func clamp<T: Comparable>(_ value: T, _ lower: T, _ upper: T) -> T { min(max(value, lower), upper) }

extension NSRect {
    func centered(size: NSSize, rounded: Bool = false) -> NSRect {
        let (x, y) = (midX - size.width / 2, midY - size.height / 2)
        return NSRect(x: rounded ? x.rounded() : x, y: rounded ? y.rounded() : y, width: size.width, height: size.height)
    }
}

extension NSEvent {
    var hasNoUserModifiers: Bool { modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty }
    var isPlainActivationKey: Bool { hasNoUserModifiers && [36, 49, 76].contains(keyCode) }
}

extension AppSnapshot {
    @MainActor func unavailableText(for refs: [MetricRef]) -> String? {
        refs.first.flatMap(unavailableReason(for:)).map(L10n.shared.text(for:))
    }
}

func runOnMain(_ work: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(work) }
    else { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
}

/// Registers `NotificationCenter` observers and removes them automatically on `removeAll()` or deinit.
@MainActor
final class ObserverBag {
    enum ScreenChangeKind { case screenParameters, activeSpace }

    nonisolated(unsafe) private var entries: [(NotificationCenter, NSObjectProtocol)] = []
    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    func add(_ name: Notification.Name, center: NotificationCenter = .default, object: Any? = nil, _ handler: @escaping @MainActor () -> Void) {
        entries.append((center, center.addObserver(forName: name, object: object, queue: nil) { _ in
            if Thread.isMainThread { MainActor.assumeIsolated(handler) }
            else { DispatchQueue.main.async { MainActor.assumeIsolated(handler) } }
        }))
    }
    /// Observes `NSApplication.didChangeScreenParametersNotification` (and optionally
    /// `NSWorkspace.activeSpaceDidChangeNotification`) with automatic teardown on `removeAll()` or `deinit`.
    func observeScreenParameters(workspaceCenter: NotificationCenter? = nil, _ handler: @escaping @MainActor (ScreenChangeKind) -> Void) {
        add(NSApplication.didChangeScreenParametersNotification) { handler(.screenParameters) }
        if let workspaceCenter { add(NSWorkspace.activeSpaceDidChangeNotification, center: workspaceCenter) { handler(.activeSpace) } }
    }
    func observeScreenParameters(workspaceCenter: NotificationCenter? = nil, _ handler: @escaping @MainActor () -> Void) {
        observeScreenParameters(workspaceCenter: workspaceCenter) { _ in handler() }
    }
    func removeAll() {
        entries.forEach { $0.0.removeObserver($0.1) }
        entries.removeAll()
    }
    deinit { entries.forEach { $0.0.removeObserver($0.1) } }
}

@MainActor
extension NSImage {
    static func sfSymbol(
        _ name: String, accessibilityDescription: String? = nil, pointSize: CGFloat? = nil,
        weight: NSFont.Weight = .regular, color: NSColor? = nil, hierarchical: Bool = false, size: CGFloat? = nil
    ) -> NSImage? {
        let base = pointSize.map { SymbolConfiguration(pointSize: $0, weight: weight) }
        let tint = color.map { hierarchical ? SymbolConfiguration(hierarchicalColor: $0) : SymbolConfiguration(paletteColors: [$0]) }
        let raw = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
        let image = (tint.map { base?.applying($0) ?? $0 } ?? base).flatMap { raw?.withSymbolConfiguration($0) } ?? raw
        if let size { image?.size = NSSize(width: size, height: size) }
        return image
    }
}

@MainActor
extension NSView {
    var isRTL: Bool { userInterfaceLayoutDirection == .rightToLeft }
    var pointerIsInside: Bool { window.map { bounds.contains(convert($0.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)) } ?? false }
    func withAppearance(_ body: () -> Void) { effectiveAppearance.performAsCurrentDrawingAppearance(body) }
    func markForDisplayRecursively() { forEachDescendant { $0.needsDisplay = true } }
    func fillRounded(_ rect: NSRect, radius: CGFloat, color: NSColor) { Schematic.rounded(rect, radius: radius, fill: color, stroke: nil) }
    func drawHairline(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat = 1, color: NSColor = DS.Color.popupRule) { Schematic.fillRect(NSRect(x: x, y: y, width: width, height: height), color: color) }
    static func drawSingleDial(center: NSPoint, diameter: CGFloat, fraction: Double?, color: NSColor, track: NSColor = DS.Color.ringTrack, isFlipped: Bool) {
        DialDraw.draw(center: center, diameter: diameter, fractions: fraction.flatMap { $0.isFinite && $0 > 0 ? [(fraction: $0, color: color)] : nil } ?? [], trackColor: track, isFlipped: isFlipped)
    }
    func drawSingleDial(center: NSPoint, diameter: CGFloat, fraction: Double?, color: NSColor, track: NSColor = DS.Color.ringTrack) { Self.drawSingleDial(center: center, diameter: diameter, fraction: fraction, color: color, track: track, isFlipped: isFlipped) }
    func drawSingleDial(in rect: NSRect, fraction: Double?, role: ColorRole) { drawSingleDial(center: NSPoint(x: rect.midX, y: rect.midY), diameter: rect.width, fraction: fraction, color: DS.Color.data(role)) }
    func installTrackingArea(_ storage: inout NSTrackingArea?, options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], rect: NSRect = .zero) {
        if let existing = storage { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: rect, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        storage = area
    }
    func syncHoverTrackingArea(_ storage: inout NSTrackingArea?, cachedBounds: inout NSRect) {
        guard cachedBounds != bounds else { return }
        cachedBounds = bounds
        installTrackingArea(&storage, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect])
    }
    func lockPriorities(_ priority: NSLayoutConstraint.Priority = .required, for orientation: NSLayoutConstraint.Orientation) {
        setContentHuggingPriority(priority, for: orientation)
        setContentCompressionResistancePriority(priority, for: orientation)
    }
    func pin(width: CGFloat? = nil, height: CGFloat? = nil) {
        translatesAutoresizingMaskIntoConstraints = false
        width.map { widthAnchor.constraint(equalToConstant: $0).isActive = true }
        height.map { heightAnchor.constraint(equalToConstant: $0).isActive = true }
    }
    private func attach(to host: NSView, leading: CGFloat, trailing: CGFloat?, extra: [NSLayoutConstraint]) {
        translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(self)
        NSLayoutConstraint.activate([leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: leading)]
            + (trailing.map { [trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -$0)] } ?? []) + extra)
    }
    func pinEdges(to host: NSView, top: CGFloat = 0, leading: CGFloat = 0, bottom: CGFloat? = 0, trailing: CGFloat = 0) {
        attach(to: host, leading: leading, trailing: trailing, extra: [topAnchor.constraint(equalTo: host.topAnchor, constant: top)] + (bottom.map { [bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -$0)] } ?? []))
    }
    func pinCenterY(in host: NSView, leading: CGFloat = DS.Metrics.settingsRowLabelInset, trailing: CGFloat? = DS.Metrics.settingsRowLabelInset) { attach(to: host, leading: leading, trailing: trailing, extra: [centerYAnchor.constraint(equalTo: host.centerYAnchor)]) }
    func forEachDescendant(skippingHidden: Bool = false, _ body: (NSView) -> Void) {
        if skippingHidden, isHidden { return }
        body(self)
        subviews.forEach { $0.forEachDescendant(skippingHidden: skippingHidden, body) }
    }
    func firstDescendant(skippingHidden: Bool = false, where predicate: (NSView) -> Bool) -> NSView? {
        if skippingHidden, isHidden { return nil }
        if predicate(self) { return self }
        for subview in subviews {
            if let match = subview.firstDescendant(skippingHidden: skippingHidden, where: predicate) { return match }
        }
        return nil
    }
    /// Mirrors this view's layout direction onto `child` and refreshes chrome buttons when it changes.
    func syncDirection(to child: NSView) {
        guard child.userInterfaceLayoutDirection != userInterfaceLayoutDirection else { return }
        child.userInterfaceLayoutDirection = userInterfaceLayoutDirection
        (child as? LibraryChromeButton)?.refreshAppearance()
    }
    static func fileIcon(forPath path: String, size: CGFloat) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: size, height: size)
        return icon
    }
    func cachedBitmap(scale: CGFloat? = nil) -> NSBitmapImageRep? {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return nil }
        let rep: NSBitmapImageRep? = if let s = scale {
            s.isFinite && s > 0 ? {
                let pw = (bounds.width * s).rounded(), ph = (bounds.height * s).rounded()
                guard pw.isFinite, ph.isFinite, pw <= 16_384, ph <= 16_384,
                      let b = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: max(1, Int(pw)), pixelsHigh: max(1, Int(ph)),
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
                b.size = bounds.size
                return b
            }() : nil
        } else { bitmapImageRepForCachingDisplay(in: bounds) }
        rep.map { cacheDisplay(in: bounds, to: $0) }
        return rep
    }
    static func drawSymbol(_ name: String, in rect: NSRect, color: NSColor, pointSize: CGFloat? = nil, weight: NSFont.Weight = .regular,
                           hierarchical: Bool = false, fraction: CGFloat = 1, fitAspect: Bool = false) {
        guard let image = NSImage.sfSymbol(name, pointSize: pointSize, weight: weight, color: color, hierarchical: hierarchical) else { return }
        let target = fitAspect ? rect.centered(size: NSSize(width: min(image.size.width, rect.width), height: min(image.size.height, rect.height))) : rect
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: fraction, respectFlipped: true, hints: nil)
    }
}

@MainActor
extension NSStackView {
    func clearArrangedSubviews() {
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }
}

@MainActor
extension NSPopUpButton {
    /// Updates menu items only when titles changed, avoiding tearing down open menus on live ticks.
    func syncItems(titles: [String], selecting index: Int) {
        if (menu?.items.map(\.title) ?? itemTitles) != titles {
            removeAllItems()
            if let menu { titles.forEach { menu.addItem(NSMenuItem(title: $0, action: nil, keyEquivalent: "")) } }
            else { addItems(withTitles: titles) }
        }
        guard !titles.isEmpty else { return }
        let clamped = clamp(index, 0, titles.count - 1)
        if indexOfSelectedItem != clamped { selectItem(at: clamped) }
    }
}

@MainActor
extension NSMenu {
    func addSeparatorIfNeeded() { if numberOfItems > 0 { addItem(.separator()) } }
    func addSubmenu(title: String, items: [NSMenuItem]) {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: ""), sub = NSMenu()
        items.forEach(sub.addItem)
        parent.submenu = sub
        addItem(parent)
    }
}

@MainActor func makeOverlayScrollView(frame: NSRect = .zero, document: NSView) -> NSScrollView {
    let scroll = NSScrollView(frame: frame)
    (scroll.drawsBackground, scroll.hasVerticalScroller, scroll.autohidesScrollers, scroll.scrollerStyle, scroll.documentView) = (false, true, true, .overlay, document)
    scroll.autoresizingMask = [.width, .height]
    return scroll
}
@MainActor func makeSmallSearchField(placeholder: String = "", value: String = "") -> NSSearchField {
    let field = NSSearchField()
    (field.placeholderString, field.stringValue, field.controlSize, field.sendsSearchStringImmediately) = (placeholder, value, .small, true)
    return field
}

/// Shared borderless button base for library chrome, sidebar rows, and custom-drawn settings rows.
@MainActor
class LibraryChromeButton: NSButton {
    var onPress: (() -> Void)?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        (isBordered, bezelStyle, wantsLayer, target, action) = (false, .regularSquare, true, self, #selector(pressed))
        layer?.cornerCurve = .continuous
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("\(Self.self) is created in code") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
    func refreshAppearance() {}
    @objc func pressed() { onPress?() }
}

@MainActor
class FocusableLibraryButton: LibraryChromeButton {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { event.isPlainActivationKey ? performClick(nil) : super.keyDown(with: event) }
}

/// Shared RTL-aware selectable row button for sidebars and pickers: supports a leading symbol or
/// tinted tile icon, optional trailing badge, selection/hover highlight, and keyboard focus ring.
@MainActor
final class SelectableRowButton: FocusableLibraryButton {
    enum LeadingIcon {
        case none, symbol(String, pointSize: CGFloat = 14)
        case tile(symbol: String, tint: @MainActor () -> NSColor, size: CGFloat = 28, radius: CGFloat = 7, symbolSize: CGFloat = 14)
    }

    let rowID: String
    var isSelected: Bool { didSet { if isSelected != oldValue { refreshAppearance() } } }
    var badge: String? { didSet { if badge != oldValue { needsDisplay = true } } }
    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { if userInterfaceLayoutDirection != oldValue { refreshAppearance() } } }

    private let titleText: DisplayText, icon: LeadingIcon
    private let selectedFill: (@MainActor () -> NSColor)?, selectedRim: (@MainActor () -> NSColor)?
    private let showsHoverHighlight: Bool, stepsFocusOnArrows: Bool, usesPointingCursor: Bool
    private var isHovered = false { didSet { if isHovered != oldValue { refreshAppearance() } } }
    private var isFocused = false { didSet { if isFocused != oldValue { refreshAppearance() } } }
    private var hoverTracking: NSTrackingArea?

    init(
        id: String, title: DisplayText, icon: LeadingIcon = .none, cornerRadius: CGFloat = 7,
        selectedFill: (@MainActor () -> NSColor)? = nil, selectedRim: (@MainActor () -> NSColor)? = nil,
        showsHoverHighlight: Bool = false, stepsFocusOnArrows: Bool = false, usesPointingCursor: Bool = false,
        isSelected: Bool = false, badge: String? = nil, onPress: (() -> Void)? = nil
    ) {
        (rowID, titleText, self.icon, self.selectedFill, self.selectedRim) = (id, title, icon, selectedFill, selectedRim)
        (self.showsHoverHighlight, self.stepsFocusOnArrows, self.usesPointingCursor, self.isSelected, self.badge) = (showsHoverHighlight, stepsFocusOnArrows, usesPointingCursor, isSelected, badge)
        super.init(frame: .zero)
        (self.onPress, focusRingType, imagePosition, imageHugsTitle) = (onPress, .none, .imageLeading, true)
        layer?.cornerRadius = cornerRadius
        setAccessibilityRole(.button)
        refreshAppearance()
    }

    override func layout() {
        super.layout()
        if alignment != TextDraw.leadingAlignment(isRTL: isRTL) { refreshAppearance() }
    }
    override func refreshAppearance() {
        let label = L10n.shared.text(titleText), rtl = isRTL
        alignment = TextDraw.leadingAlignment(isRTL: rtl)
        setAccessibilityLabel(label)
        switch icon {
        case .none: contentTintColor = DS.Color.label
        case .symbol(let name, let pointSize): (image, contentTintColor) = (.sfSymbol(name, pointSize: pointSize), isSelected ? DS.Color.label : DS.Color.secondaryLabel)
        case .tile(let symbol, let tint, let side, let radius, let symbolSize):
            let iconSize = NSSize(width: side + 16, height: side)
            image = NSImage(size: iconSize, flipped: true) { _ in
                MainActor.assumeIsolated {
                    let rect = TextDraw.flipRect(NSRect(x: 10, y: 0, width: side, height: side), in: NSRect(origin: .zero, size: iconSize), isRTL: rtl)
                    Schematic.rounded(rect, radius: radius, fill: tint(), stroke: nil)
                    NSView.drawSymbol(symbol, in: rect.centered(size: NSSize(width: symbolSize, height: symbolSize)), color: DS.Color.onDarkInk)
                }
                return true
            }
        }
        let prefix = if case .symbol = icon { " " } else { "" }
        attributedTitle = NSAttributedString(string: prefix + label, attributes: [.font: DS.Font.listRow, .foregroundColor: DS.Color.label])
        withAppearance {
            layer?.backgroundColor = (isSelected ? selectedFill?() : (showsHoverHighlight && isHovered ? DS.Color.ink(0.08) : nil))?.cgColor
            layer?.borderColor = (isFocused ? DS.Color.controlAccent.withAlphaComponent(0.8) : (isSelected ? selectedRim?() : nil))?.cgColor
        }
        layer?.borderWidth = isFocused ? 2 : ((isSelected && selectedRim != nil) ? 1 : 0)
        if badge != nil { needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let badge, !badge.isEmpty else { return }
        let width = min(TextDraw.width(badge, font: DS.Font.note) + 4, max(0, bounds.width / 3))
        TextDraw.draw(badge, in: NSRect(x: bounds.width - 10 - width, y: (bounds.height - 14) / 2, width: width, height: 14),
                      mirroredIn: bounds, isRTL: isRTL, font: DS.Font.note, color: DS.Color.secondaryLabel, edge: .trailing)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if showsHoverHighlight { installTrackingArea(&hoverTracking) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { (isHovered, isFocused) = (false, false) }
    }
    override func mouseEntered(with event: NSEvent) { if showsHoverHighlight { isHovered = true } }
    override func mouseExited(with event: NSEvent) { if showsHoverHighlight { isHovered = false } }
    override func resetCursorRects() { if usesPointingCursor { addCursorRect(bounds, cursor: .pointingHand) } }
    override func keyDown(with event: NSEvent) {
        if stepsFocusOnArrows, [48, 125, 126].contains(event.keyCode) {
            window?.stepTabFocus(backwards: event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift)))
        } else { super.keyDown(with: event) }
    }
    private func updateFocus(_ ok: Bool, _ value: Bool) -> Bool {
        if ok { isFocused = value }
        return ok
    }
    override func becomeFirstResponder() -> Bool { updateFocus(super.becomeFirstResponder(), true) }
    override func resignFirstResponder() -> Bool { updateFocus(super.resignFirstResponder(), false) }
}

/// Top-left-origin vertical stack matching flipped AppKit containers for drag hit-testing.
@MainActor
final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
    static func vertical(views: [NSView] = [], spacing: CGFloat = 0, in host: NSView? = nil) -> FlippedStackView {
        let stack = FlippedStackView(views: views)
        (stack.orientation, stack.alignment, stack.spacing, stack.translatesAutoresizingMaskIntoConstraints) = (.vertical, .leading, spacing, false)
        if let host { stack.pinEdges(to: host) }
        return stack
    }
    func addFullWidth(_ view: NSView, height: CGFloat? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        if let height { view.pin(height: height) } else { view.lockPriorities(for: .vertical) }
    }
    @discardableResult
    func moveArrangedSubview(_ view: NSView, toY y: CGFloat, rowHeight: CGFloat, limit: Int? = nil) -> Bool {
        guard rowHeight > 0, rowHeight.isFinite, y.isFinite, let from = arrangedSubviews.firstIndex(where: { $0 === view }) else { return false }
        let maxCount = clamp(limit ?? arrangedSubviews.count, 0, arrangedSubviews.count)
        guard maxCount > 0 else { return false }
        let ratio = y / rowHeight, upper = maxCount - 1
        let target = ratio <= 0 ? 0 : (ratio >= CGFloat(upper) ? upper : Int(ratio))
        guard target != from else { return false }
        removeArrangedSubview(view)
        insertArrangedSubview(view, at: target)
        return true
    }
}

/// `NSWindow` whose Tab / Shift-Tab walks its key-view loop even when Full Keyboard Access is off.
@MainActor
class TabLoopWindow: NSWindow {
    override func keyDown(with event: NSEvent) {
        event.keyCode == 48 ? _ = stepTabFocus(backwards: event.modifierFlags.contains(.shift)) : super.keyDown(with: event)
    }
}

@MainActor
extension NSWindow {
    func installKeyViewLoop(_ stops: [NSView]) {
        (autorecalculatesKeyViewLoop, initialFirstResponder) = (false, stops.first)
        if stops.count == 1 {
            stops[0].nextKeyView = nil
            stops[0].previousKeyView?.nextKeyView = nil
        } else if stops.count > 1 { for (i, stop) in stops.enumerated() { stop.nextKeyView = stops[(i + 1) % stops.count] } }
    }
    func installFocusableKeyViewLoop(in roots: [NSView], controlsOnly: Bool = false) {
        var stops: [NSView] = []
        for root in roots {
            root.forEachDescendant(skippingHidden: true) { view in
                if !(view is NSScroller), view.acceptsFirstResponder,
                   !controlsOnly || ((view as? NSControl)?.isEnabled == true && ((view as? NSTextField)?.isEditable ?? true)) { stops.append(view) }
            }
        }
        installKeyViewLoop(stops)
    }
    func handleTabCommand(_ selector: Selector) -> Bool {
        let back = selector == #selector(NSResponder.insertBacktab(_:))
        return (back || selector == #selector(NSResponder.insertTab(_:))) && stepTabFocus(backwards: back)
    }
    /// Steps focus along the key-view loop, wrapping around and skipping hidden or disabled views.
    @discardableResult
    func stepTabFocus(backwards: Bool) -> Bool {
        let active = firstResponder === self ? nil : ((firstResponder as? NSTextView)?.delegate as? NSView) ?? (firstResponder as? NSView)
        let step: (NSView) -> NSView? = { backwards ? $0.previousKeyView : $0.nextKeyView }
        guard let origin = active.flatMap(step) ?? (backwards ? (initialFirstResponder?.previousKeyView ?? initialFirstResponder) : initialFirstResponder) else { return false }
        var candidate: NSView? = origin
        for _ in 0..<500 {
            guard let view = candidate else { return false }
            if !view.isHiddenOrHasHiddenAncestor, (view as? NSControl)?.isEnabled != false, view.acceptsFirstResponder, makeFirstResponder(view) { return true }
            candidate = step(view)
            if candidate === origin { return false }
        }
        return false
    }
}

/// The Stat3 app mark: compiled app icon in a `.app` bundle, else `Stat3.icns` from `Bundle.module`.
@MainActor
public enum AppIcon {
    private static func nonEmpty(_ image: NSImage?) -> NSImage? { image.flatMap { $0.size != .zero ? $0 : nil } }
    public static func image(size: CGFloat = 128) -> NSImage {
        let side = max(1, size), source = (Bundle.main.bundleURL.pathExtension == "app" ? nonEmpty(NSImage(named: NSImage.applicationIconName)) ?? icns(in: .main) : nil)
            ?? moduleIcon() ?? nonEmpty(NSApp?.applicationIconImage)
            ?? NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil) ?? NSImage()
        guard let copy = source.copy() as? NSImage else { return source }
        copy.size = NSSize(width: side, height: side)
        return copy
    }
    static func moduleIcon() -> NSImage? { icns(in: .module) }
    private static func icns(in bundle: Bundle) -> NSImage? { nonEmpty(bundle.url(forResource: "Stat3", withExtension: "icns").flatMap(NSImage.init(contentsOf:))) }
}

/// The menu bar's C2 tick crown and telemetry pulse, drawn as one alpha template image.
@MainActor
enum MenuBarGlyph {
    static let size = NSSize(width: 18, height: 18)

    static func image() -> NSImage {
        let ink = DS.Color.ink(1), reach = (1.0 / 6.4) * 180 / .pi, scale = 8.0 / 360.0, centreY = 9.5 + 6 * scale
        let crown: [NSBezierPath] = [-8 as CGFloat, 90, 188].map { centre in
            let path = NSBezierPath()
            (path.lineWidth, path.lineCapStyle) = (2, .round)
            path.appendArc(withCenter: NSPoint(x: 9, y: 9), radius: 6.4, startAngle: centre + 37 - reach, endAngle: centre - 37 + reach, clockwise: true)
            return path
        }
        let wave = NSBezierPath(), pts: [(CGFloat, CGFloat)] = [(332, 544), (404, 544), (448, 410), (516, 626), (568, 474), (610, 544), (692, 544)]
        for (i, pt) in pts.enumerated() {
            let mapped = NSPoint(x: 9 + (pt.0 - 512) * scale, y: centreY + (512 - pt.1) * scale)
            if i == 0 { wave.move(to: mapped) } else { wave.line(to: mapped) }
        }
        (wave.lineWidth, wave.lineCapStyle, wave.lineJoinStyle) = (1.5, .round, .round)
        let image = NSImage(size: size, flipped: false) { _ in
            ink.setStroke()
            (crown + [wave]).forEach { $0.stroke() }
            return true
        }
        image.isTemplate = true
        return image
    }
}
