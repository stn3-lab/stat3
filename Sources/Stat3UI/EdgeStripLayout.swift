import AppKit
import QuartzCore
import Stat3Charts
import Stat3Model

extension EdgeStripEdge {
    /// Left and right edges run vertically; the top edge is the menu bar island.
    var isVertical: Bool { self != .top }
    var railThickness: CGFloat { pick(DS.Metrics.edgeStripRailThickness, 24) }
    var expandedThickness: CGFloat { pick(DS.Metrics.edgeStripThickness, 90) }
    func pick<T>(_ vertical: T, _ horizontal: T) -> T { isVertical ? vertical : horizontal }
    func size(thickness: CGFloat, length: CGFloat) -> NSSize { isVertical ? NSSize(width: thickness, height: length) : NSSize(width: length, height: thickness) }
}

/// One screen's geometry: side strips hug `visibleFrame`, while the top island sits in the menu bar band
/// and avoids the camera notch reported by `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`.
@MainActor
struct EdgeStripScreenGeometry: Equatable {
    var frame: NSRect, visibleFrame: NSRect
    var auxiliaryTopLeftArea: NSRect? = nil, auxiliaryTopRightArea: NSRect? = nil
    var screenIdentifier: String? = nil
    var menuBarHeight: CGFloat { max(0, frame.maxY - visibleFrame.maxY) }
    var notchBand: (left: NSRect, right: NSRect)? {
        guard let left = auxiliaryTopLeftArea, !left.isEmpty, let right = auxiliaryTopRightArea, !right.isEmpty, left.maxX < right.minX else { return nil }
        return (left, right)
    }
}

/// Pure edge-strip geometry: one edge, a proportional centre `offset` (vertical 0 = top…1 = bottom;
/// top 0 = left…1 = right), always clamped inside the visible frame.
@MainActor
enum EdgeStripLayout {
    static let magnetAttachDistance: CGFloat = 40, magnetDetachDistance: CGFloat = 70
    static let maxSilhouetteDimension: CGFloat = 16_384

    /// Safely converts a positive finite bounds dimension into an integer pixel key without trapping.
    static func safePixelDimension(_ value: CGFloat) -> Int? {
        guard value.isFinite, value > 0, value <= maxSilhouetteDimension else { return nil }
        return Int(value)
    }

    static func size(_ state: EdgeStripState, edge: EdgeStripEdge, items: Int = 4) -> NSSize {
        let count = max(1, items), m = DS.Metrics.self
        let horizontal = 66 + m.edgeStripRing * CGFloat(count) + m.edgeStripRingGap * CGFloat(max(0, count - 1))
        let length = state == .expanded
            ? edge.pick(m.edgeStripLength(items: count), horizontal)
            : max(edge.pick(m.edgeStripRailLength, 120), CGFloat(count) * (EdgeStripMiniRingLayout.minDiameter + EdgeStripMiniRingLayout.minGap) + EdgeStripMiniRingLayout.railInset * 2)
        return edge.size(thickness: state == .expanded ? edge.expandedThickness : edge.railThickness, length: length)
    }
    static func islandTop(_ g: EdgeStripScreenGeometry) -> CGFloat { g.frame.maxY - max(0, (g.menuBarHeight - EdgeStripEdge.top.railThickness) / 2) }
    /// Swells the strip inward by `distance` while keeping the edge-touching line fixed.
    static func lifted(_ frame: NSRect, edge: EdgeStripEdge, floating: Bool = false, by d: CGFloat = DS.Metrics.edgeStripLift) -> NSRect {
        guard abs(d) > 0.0001 else { return frame }
        let left = (floating || edge != .left) ? d : 0, right = (floating || edge != .right) ? d : 0, top = (floating || edge != .top) ? d : 0
        return NSRect(x: frame.minX - left, y: frame.minY - d, width: frame.width + left + right, height: frame.height + d + top)
    }
    static func frame(size proposed: NSSize, edge: EdgeStripEdge, offset: Double, geometry: EdgeStripScreenGeometry) -> NSRect {
        let fraction = CGFloat(unitClamp(offset)), width = max(0, proposed.width), height = max(0, proposed.height)
        let (lo, hi, length, fromMax) = edge.pick(
            (geometry.visibleFrame.minY, geometry.visibleFrame.maxY, max(0, min(height, geometry.visibleFrame.height)), true),
            (geometry.frame.minX, geometry.frame.maxX, max(0, min(width, geometry.frame.width)), false)
        )
        let limit = hi - length, raw = (fromMax ? hi - (hi - lo) * fraction : lo + (hi - lo) * fraction) - length / 2
        var along = limit >= lo ? min(max(raw, lo), limit) : (fromMax ? limit : lo)
        if edge.isVertical {
            return NSRect(x: edge == .left ? geometry.visibleFrame.minX : geometry.visibleFrame.maxX - width, y: along, width: width, height: length)
        }
        var y = islandTop(geometry) - height
        if let notch = geometry.notchBand, along < notch.right.minX, along + length > notch.left.maxX {
            let sides = along + length / 2 < (notch.left.maxX + notch.right.minX) / 2 ? [notch.left, notch.right] : [notch.right, notch.left]
            if let side = sides.first(where: { $0.width >= length }) { along = min(max(along, side.minX), side.maxX - length) }
            else { y = min(notch.left.minY, notch.right.minY) - height }
        }
        return NSRect(x: along, y: y, width: length, height: height)
    }
    /// Drag magnetism with attach/detach hysteresis (or nearest-edge fallback on release).
    static func snapEdge(for free: NSRect, attached: EdgeStripEdge?, allowFallback: Bool, in g: EdgeStripScreenGeometry) -> EdgeStripEdge? {
        let distances: [(EdgeStripEdge, CGFloat)] = [(.left, free.minX - g.visibleFrame.minX), (.right, g.visibleFrame.maxX - free.maxX), (.top, islandTop(g) - free.maxY)]
        if let attached, let current = distances.first(where: { $0.0 == attached })?.1, current <= magnetDetachDistance { return attached }
        return distances.min { $0.1 < $1.1 }.flatMap { ($0.1 <= magnetAttachDistance || allowFallback) ? $0.0 : nil } ?? (allowFallback ? .top : nil)
    }
    /// Proportional position on `edge` — the inverse of `frame(size:edge:offset:geometry:)`.
    static func offset(of frame: NSRect, on edge: EdgeStripEdge, geometry: EdgeStripScreenGeometry) -> Double {
        let (delta, span) = edge.pick((geometry.visibleFrame.maxY - frame.midY, geometry.visibleFrame.height),
                                      (frame.midX - geometry.frame.minX, geometry.frame.width))
        return span > 0 ? Double(unitClamp(delta / span)) : 0.5
    }

    static func miniRingsFrame(in bounds: NSRect, edge: EdgeStripEdge) -> NSRect {
        let rail = edge.railThickness
        return edge.pick(NSRect(x: edge == .right ? bounds.maxX - rail : bounds.minX, y: 0, width: rail, height: bounds.height),
                         NSRect(x: 0, y: bounds.maxY - rail, width: bounds.width, height: rail))
    }
    /// Leaving `.fullScreenAuxiliary` out is the entire auto-hide mechanism (no capture permissions).
    nonisolated static func collectionBehavior(autoHideInFullScreen: Bool) -> NSWindow.CollectionBehavior {
        autoHideInFullScreen ? [.canJoinAllSpaces, .stationary] : [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
    }

    // MARK: Silhouette
    static func silhouettePath(in bounds: NSRect, edge: EdgeStripEdge, closed: Bool = true, floating: Bool = false) -> CGPath {
        guard !bounds.isNull, safePixelDimension(bounds.size.width) != nil, safePixelDimension(bounds.size.height) != nil,
              bounds.size.width > 1, bounds.size.height > 1, bounds.minX.isFinite, bounds.minY.isFinite else { return CGMutablePath() }
        if edge == .top || floating {
            let r = min(bounds.width, bounds.height) / 2
            return CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let run = min(bounds.width * 0.72, bounds.height / 2)
        let glassX = edge == .right ? bounds.maxX : bounds.minX, inboardX = edge == .right ? bounds.minX : bounds.maxX
        let path = CGMutablePath()
        path.move(to: CGPoint(x: glassX, y: bounds.maxY))
        appendShoulder(path, glass: CGPoint(x: glassX, y: bounds.maxY), inboard: CGPoint(x: inboardX, y: bounds.maxY - run), fromGlass: true)
        path.addLine(to: CGPoint(x: inboardX, y: bounds.minY + run))
        appendShoulder(path, glass: CGPoint(x: glassX, y: bounds.minY), inboard: CGPoint(x: inboardX, y: bounds.minY + run), fromGlass: false)
        if closed { path.closeSubpath() }
        return path
    }
    private static func appendShoulder(_ path: CGMutablePath, glass: CGPoint, inboard: CGPoint, fromGlass: Bool) {
        let sx: CGFloat = inboard.x < glass.x ? -1 : 1, sy: CGFloat = inboard.y < glass.y ? -1 : 1
        let radius = abs(inboard.x - glass.x) * 0.4375, phi: CGFloat = 40 * .pi / 180
        let centre = CGPoint(x: inboard.x - sx * radius, y: inboard.y)
        let end = CGPoint(x: centre.x + sx * radius * cos(phi), y: inboard.y - sy * radius * sin(phi))
        let span = hypot(glass.x - end.x, glass.y - end.y) * 0.35
        let c1 = CGPoint(x: end.x - sx * sin(phi) * span, y: end.y - sy * cos(phi) * span), c2 = CGPoint(x: glass.x, y: glass.y + sy * span)
        let startAngle: CGFloat = sx > 0 ? 0 : .pi, delta: CGFloat = sx * sy > 0 ? -phi : phi
        if fromGlass { path.addCurve(to: end, control1: c2, control2: c1) }
        path.addArc(center: centre, radius: radius, startAngle: fromGlass ? startAngle + delta : startAngle,
                    endAngle: fromGlass ? startAngle : startAngle + delta, clockwise: fromGlass ? delta > 0 : delta < 0)
        if !fromGlass { path.addCurve(to: glass, control1: c1, control2: c2) }
    }
}

enum EdgeStripState { case collapsed, expanded }

@MainActor
enum EdgeStripScreens {
    static func identifier(for screen: NSScreen) -> String? { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue }
    static func geometry(for preference: EdgeStripDisplay, displayID: String?) -> EdgeStripScreenGeometry? {
        let screens = NSScreen.screens, fallback = NSScreen.main ?? screens.first
        let chosen: NSScreen? = switch preference {
        case .primary: screens.first ?? fallback
        case .main: fallback
        case .active: screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? fallback
        case .specific: screens.first { identifier(for: $0) == displayID } ?? fallback
        }
        return chosen.map {
            EdgeStripScreenGeometry(
                frame: $0.frame, visibleFrame: $0.visibleFrame,
                auxiliaryTopLeftArea: $0.auxiliaryTopLeftArea, auxiliaryTopRightArea: $0.auxiliaryTopRightArea,
                screenIdentifier: identifier(for: $0)
            )
        }
    }
}

/// Shared mapping from bound metrics to strip readings, colours, labels and SF Symbols.
@MainActor
enum EdgeStripItems {
    struct Reading: Equatable { let text: String, fraction: Double?, color: NSColor }
    static func references(in layout: SurfaceLayout?) -> [MetricRef] { layout?.cards.flatMap { $0.primaryChart?.metrics ?? [] } ?? [] }
    static func color(for index: Int) -> NSColor {
        let roles = ColorRole.allCases
        return DS.Color.data(roles[((index % roles.count) + roles.count) % roles.count])
    }
    static func symbol(for ref: MetricRef, descriptor: MetricDescriptor? = nil) -> String { MenuBarStrip.symbol(for: ref.name, semantics: descriptor?.semantics) }
    static func bindingTitles(in layout: SurfaceLayout?) -> [DisplayText?] {
        layout?.cards.compactMap(\.primaryChart).flatMap { $0.metrics.count == 1 ? [$0.title] : Array(repeating: nil, count: $0.metrics.count) } ?? []
    }
    static func reading(_ reading: ChartReading, color: NSColor, descriptor: MetricDescriptor? = nil) -> Reading {
        guard let series = reading.primary, let value = availableValue(series) else {
            return Reading(text: MetricFormatter.missing, fraction: nil, color: color)
        }
        return Reading(text: MetricFormatter.shared.string(value: value, format: series.display.format),
                       fraction: RingScale.fraction(for: series, descriptor: descriptor), color: color)
    }
    static func collapsedSummary(entries: [(name: String, value: String)], paused: Bool) -> String? {
        guard !entries.isEmpty else { return nil }
        if paused { return L10n.shared.text("settings.status.paused") }
        return entries.map { L10n.shared.text("statusItem.entry", $0.name, $0.value) }.joined(separator: L10n.shared.text("statusItem.joiner"))
    }
    private static func title(_ ref: MetricRef, _ snapshot: AppSnapshot?, _ reading: ChartReading?, _ binding: DisplayText?, short: Bool) -> String {
        (snapshot ?? .empty).resolvedTitle(explicit: binding, reading: reading ?? snapshot?.reading(for: ref), ref: ref, preferShort: short, preferDisplayOverExplicit: true)
    }
    static func label(for ref: MetricRef, snapshot: AppSnapshot? = nil, reading: ChartReading? = nil, bindingTitle: DisplayText? = nil) -> String { title(ref, snapshot, reading, bindingTitle, short: true) }
    static func name(for ref: MetricRef, snapshot: AppSnapshot? = nil, reading: ChartReading? = nil, bindingTitle: DisplayText? = nil) -> String { title(ref, snapshot, reading, bindingTitle, short: false) }
}

/// Pure mini-ring rail geometry.
@MainActor
struct EdgeStripMiniRingLayout {
    private static let maxCapacity = 10_000
    fileprivate static let railInset: CGFloat = 8, minDiameter: CGFloat = 8, minGap: CGFloat = 3, margin: CGFloat = 5
    let diameter: CGFloat, centres: [NSPoint]
    private static func axes(in bounds: NSRect, vertical: Bool) -> (long: CGFloat, thick: CGFloat, available: CGFloat)? {
        guard !bounds.isNull, bounds.size.width.isFinite, bounds.size.height.isFinite, bounds.size.width > 0, bounds.size.height > 0 else { return nil }
        let (long, thick) = vertical ? (bounds.size.height, bounds.size.width) : (bounds.size.width, bounds.size.height)
        let available = long - railInset * 2
        return available > 0 && thick - margin * 2 > 0 ? (long, thick, available) : nil
    }
    static func capacity(in bounds: NSRect, vertical: Bool) -> Int {
        guard let (_, _, available) = axes(in: bounds, vertical: vertical) else { return 0 }
        let raw = (available + minGap) / (minDiameter + minGap)
        return raw.isFinite && raw > 0 ? max(1, Int(min(raw, CGFloat(maxCapacity)))) : 0
    }
    init?(count: Int, in bounds: NSRect, vertical: Bool) {
        guard count > 0, let (long, thick, available) = Self.axes(in: bounds, vertical: vertical) else { return nil }
        let maxD = min(thick - Self.margin * 2, DS.Metrics.edgeStripMiniRingMax)
        let (preferred, gap): (CGFloat, CGFloat) = count >= 5 ? (min(maxD, 13), Self.minGap) : (maxD, 6)
        let minD = min(Self.minDiameter, maxD, available)
        let diameter = max(minD, min(preferred, (available - gap * CGFloat(count - 1)) / CGFloat(count)))
        guard diameter > 0 else { return nil }
        let pitch = max(diameter, min(diameter + gap, count > 1 ? (available - diameter) / CGFloat(count - 1) : diameter + gap))
        let first = (long - pitch * CGFloat(count - 1)) / 2
        self.diameter = diameter
        centres = (0..<count).map { vertical ? NSPoint(x: bounds.midX, y: bounds.maxY - first - CGFloat($0) * pitch) : NSPoint(x: bounds.minX + first + CGFloat($0) * pitch, y: bounds.midY) }
    }
    static func ringBounds(in bounds: NSRect, vertical: Bool, hasOverflow: Bool) -> NSRect {
        guard hasOverflow else { return bounds }
        return vertical ? NSRect(x: bounds.minX, y: bounds.minY + 13, width: bounds.width, height: max(0, bounds.height - 13))
                        : NSRect(x: bounds.minX, y: bounds.minY, width: max(0, bounds.width - 36), height: bounds.height)
    }
    static func cueRect(in bounds: NSRect, vertical: Bool, overflowCount: Int) -> NSRect {
        let s = TextDraw.size("+\(overflowCount)", font: DS.Font.edgeStripLabel)
        return vertical
            ? NSRect(x: bounds.minX + (bounds.width - s.width) / 2, y: bounds.minY + 1, width: s.width, height: s.height)
            : NSRect(x: max(bounds.minX + 1, bounds.maxX - s.width - 2), y: bounds.minY + (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
    func ringRect(at index: Int) -> NSRect { NSRect(origin: centres[index], size: .zero).centered(size: NSSize(width: diameter, height: diameter)) }
}

// MARK: - Motion

/// Single animation entry point for the edge strip; Reduce Motion or off-screen windows snap immediately.
@MainActor
enum EdgeStripAnimation {
    private static let moveCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    private static let landCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.15, 0.36, 1.0)
    private static var token = 0
    private static weak var activeWindow: NSWindow?

    private static func canAnimate(_ d: TimeInterval, window: NSWindow?) -> Bool {
        d > 0.01 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window?.isVisible == true && window?.screen != nil
    }
    private static func nextToken(for window: NSWindow) -> Int {
        (token, activeWindow) = (token &+ 1, window)
        return token
    }
    private static func animate(
        _ duration: TimeInterval, timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut),
        expectedToken: Int? = nil, _ changes: () -> Void, completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        NSAnimationContext.runAnimationGroup({ ctx in
            (ctx.duration, ctx.timingFunction) = (duration, timing)
            changes()
        }, completionHandler: completion.map { handler in { @Sendable in MainActor.assumeIsolated { if expectedToken == nil || token == expectedToken { handler() } } } })
    }
    static func withoutActions(_ body: () -> Void) { fade(duration: nil, body) }
    private static func fade(duration: TimeInterval?, _ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(duration == nil)
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        body()
        CATransaction.commit()
    }
    static func move(_ window: NSWindow, to target: NSRect, edge: EdgeStripEdge, stretch: CGFloat = 0, lift: CGFloat = 0, animated: Bool = true, completion: (@MainActor @Sendable () -> Void)? = nil) {
        let destination = EdgeStripLayout.lifted(target, edge: edge, by: lift), current = nextToken(for: window)
        guard animated, canAnimate(0.24, window: window), window.frame != destination else {
            window.setFrame(destination, display: true)
            return completion?() ?? ()
        }
        animate(0.24, timing: abs(stretch) > 0.001 ? landCurve : moveCurve, expectedToken: current, { window.animator().setFrame(destination, display: true) }, completion: completion)
    }
    static func pulse(_ window: NSWindow, edge: EdgeStripEdge, setFlash: @escaping @MainActor (CGFloat) -> Void) {
        let d: TimeInterval = 0.25
        guard canAnimate(d, window: window) else { return setFlash(0) }
        let rest = window.frame, popped = EdgeStripLayout.lifted(rest, edge: edge, by: 4), current = nextToken(for: window)
        setFlash(1)
        animate(d * 0.35, { window.animator().setFrame(popped, display: true) }) {
            setFlash(0)
            if token == current { animate(d * 0.65, timing: CAMediaTimingFunction(name: .easeInEaseOut), { window.animator().setFrame(rest, display: true) }) }
        }
    }
    static func cancel() {
        token &+= 1
        activeWindow.map { $0.setFrame($0.frame, display: false) }
        activeWindow = nil
    }
    static func fade(_ view: NSView, to alpha: CGFloat, over duration: TimeInterval) {
        let animated = canAnimate(duration, window: view.window)
        animate(animated ? duration : 0, { view.animator().alphaValue = alpha })
        if !animated {
            view.alphaValue = alpha
            view.layer?.removeAnimation(forKey: "opacity")
        }
    }
    static func fade(_ layer: CALayer, to opacity: Float, over duration: TimeInterval, window: NSWindow?) {
        fade(duration: canAnimate(duration, window: window) ? duration : nil) { layer.opacity = opacity }
    }
}
