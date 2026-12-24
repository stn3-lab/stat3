import AppKit
import Stat3Charts
import Stat3Model

/// Shared vector chrome primitives used by Settings plates, previews, and live controls.
@MainActor
enum Schematic {
    static func card(in bounds: NSRect, radius: CGFloat, gradient: (NSColor, NSColor)? = nil) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        rounded(r, radius: radius, fill: gradient == nil ? DS.Color.settingsGroupFill : nil, gradient: gradient,
                inside: gradient == nil ? { fillRect(NSRect(x: r.minX, y: r.maxY - 1, width: r.width, height: 1), color: DS.Color.settingsGroupHighlight) } : nil)
    }
    static func fillRect(_ rect: NSRect, color: NSColor = DS.Color.popupRule) { rounded(rect, radius: 0, fill: color, stroke: nil) }
    static func dot(in rect: NSRect, color: NSColor) { rounded(rect, radius: min(rect.width, rect.height) / 2, fill: color, stroke: nil) }
    static func flippedSymbol(_ symbol: String, in ltrRect: NSRect, bounds: NSRect, isRTL: Bool, color: NSColor, pointSize: CGFloat, weight: NSFont.Weight = .regular) {
        NSView.drawSymbol(symbol, in: TextDraw.flipRect(ltrRect, in: bounds, isRTL: isRTL), color: color, pointSize: pointSize, weight: weight)
    }
    static func rounded(_ rect: NSRect, radius: CGFloat, fill: NSColor? = nil, gradient: (NSColor, NSColor)? = nil,
                        stroke: NSColor? = DS.Color.settingsGroupRim, lineWidth: CGFloat = 1, inside: (() -> Void)? = nil) {
        guard rect.width > 0, rect.height > 0 else { return }
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if let (top, bottom) = gradient { NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90) }
        else if let fill {
            fill.setFill()
            path.fill()
        }
        if let inside {
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            inside()
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let stroke else { return }
        stroke.setStroke()
        path.lineWidth = lineWidth
        path.stroke()
    }
}

/// Base class for surface previews and static demo stages in Settings.
class SettingsPreviewView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("SettingsPreviewView is created in code") }
    var isSchematic: Bool { false }
    var isInteractive: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { isInteractive ? super.hitTest(point) : nil }
    func drawSchematic(in rect: NSRect) {}
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard isSchematic else { return drawSchematic(in: bounds) }
        Schematic.card(in: bounds, radius: 12)
        drawSchematic(in: NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - 16)))
        let text = L10n.shared.text("settings.schematic"), size = TextDraw.size(text, font: DS.Font.note)
        let captionRect = TextDraw.flipRect(NSRect(x: bounds.maxX - size.width - 2, y: bounds.maxY - size.height - 1, width: size.width + 1, height: size.height), in: bounds, isRTL: isRTL)
        drawNote(text, in: captionRect, alignment: TextDraw.trailingAlignment(isRTL: isRTL), color: DS.Color.tertiaryLabel)
    }
    func drawPanel(_ rect: NSRect, radius: CGFloat = 10, alpha: CGFloat = 1) { Schematic.rounded(rect, radius: radius, fill: DS.Color.controlBackground.withAlphaComponent(alpha)) }
    func drawNote(_ text: String, in rect: NSRect, alignment: NSTextAlignment = .left, font: NSFont = DS.Font.note, color: NSColor = DS.Color.schematicInk) { TextDraw.draw(text, in: rect, font: font, color: color, alignment: alignment) }
    func drawStatus(enabled: Bool, emptyKey: LocalizationKey = "settings.preview.noItems", in rect: NSRect, alignment: NSTextAlignment = .center) { drawNote(L10n.shared.text(enabled ? emptyKey : "settings.status.off"), in: alignment == .center ? NSRect(x: rect.minX, y: rect.midY - 7, width: rect.width, height: 14) : rect, alignment: alignment) }
    func drawDial(center: NSPoint, diameter: CGFloat, fraction: Double?, color: NSColor) { drawSingleDial(center: center, diameter: diameter, fraction: fraction, color: color, track: color.withAlphaComponent(0.28)) }
    func drawCursor(at point: NSPoint) { Self.drawSymbol("cursorarrow", in: NSRect(x: point.x, y: point.y - 16, width: 14, height: 16), color: DS.Color.label, pointSize: 14) }
    @discardableResult func drawDesktop(in rect: NSRect, inset: CGFloat = 0, radius: CGFloat = 10, bandHeight: CGFloat = 18, minSize: CGFloat = 20) -> NSRect? {
        let f = rect.insetBy(dx: inset, dy: inset)
        guard rect.width > minSize, rect.height > minSize, f.width > 4, f.height > 4 else { return nil }
        Schematic.rounded(f, radius: radius, gradient: (DS.Color.previewScreenTop, DS.Color.previewScreenBottom)) {
            Schematic.fillRect(NSRect(x: f.minX, y: f.maxY - bandHeight, width: f.width, height: bandHeight), color: DS.Color.previewMenuBarFill)
        }
        return f
    }
    static func barColumns(_ series: [[Double]]) -> BarColumns { BarColumns.make(points: series.map { $0.enumerated().map { ChartPoint(timestamp: Date(timeIntervalSinceReferenceDate: Double($0.offset)), value: $0.element) } }, columns: max(1, series.map(\.count).max() ?? 1), cadence: 1) }
}

enum EdgeDemoBeat: String, CaseIterable, PrefixedTitleKey {
    case hover, pin, drag, fullScreen
    static let titleKeyPrefix = "settings.edge.demo"
}

/// Live preview for Screen Edge: Overview card (hover-expanded) and Screen Edge interaction demo.
final class EdgePreviewView: SettingsPreviewView {
    private(set) var edge: EdgeStripEdge = .right, offset = 0.5, references: [MetricRef] = [], enabled = true, beat: EdgeDemoBeat?, isHovered = false
    private var snapshot: AppSnapshot = .empty
    convenience init(edge: EdgeStripEdge = .right, offset: Double = 0.5, references: [MetricRef] = [], snapshot: AppSnapshot = .empty, enabled: Bool = true, beat: EdgeDemoBeat? = nil) {
        self.init(frame: .zero)
        self.beat = beat
        update(edge: edge, offset: offset, references: references, snapshot: snapshot, enabled: enabled)
    }
    func update(edge: EdgeStripEdge, offset: Double, references: [MetricRef], snapshot: AppSnapshot, enabled: Bool = true) { (self.edge, self.offset, self.references, self.snapshot, self.enabled, needsDisplay) = (edge, offset, references, snapshot, enabled, true) }
    func setBeat(_ beat: EdgeDemoBeat) { (self.beat, needsDisplay) = (beat, true) }
    func setHovered(_ hovered: Bool) { if isHovered != hovered { (isHovered, needsDisplay) = (hovered, true) } }
    func previewItem(at index: Int) -> (reading: EdgeStripItems.Reading, label: String) {
        let ref = references[index], r = snapshot.reading(for: ref)
        return (EdgeStripItems.reading(r, color: EdgeStripItems.color(for: index), descriptor: r.primary.flatMap { snapshot.descriptors[$0.key.metric] }), EdgeStripItems.label(for: ref, snapshot: snapshot, reading: r))
    }
    static let expandedVerticalThickness: CGFloat = 100

    override func drawSchematic(in rect: NSRect) {
        guard let desktop = drawDesktop(in: rect, inset: 8) else { return }
        guard beat != nil || (enabled && !references.isEmpty) else { return drawStatus(enabled: enabled, in: desktop) }
        let (e, off) = beat == .drag ? (edge == .right ? .left : .right, clamp(offset + 0.16, 0.12, 0.88)) : (edge, offset)
        let expanded = beat != nil || isHovered, strip = Self.stripRect(in: desktop, edge: e, expanded: expanded, offset: off, items: references.count)
        if beat == .fullScreen { drawPanel(desktop.insetBy(dx: 1, dy: 1), radius: 7) }
        else if !references.isEmpty, strip.width > 1, strip.height > 1 {
            let (thick, span) = e.pick((strip.width, strip.height), (strip.height, strip.width))
            let pad: CGFloat = expanded ? 10 : 5, usableSpan = max(1, span - pad * 2)
            let count = min(references.count, max(1, Int(usableSpan / e.pick(24, 62)))), pitch = usableSpan / CGFloat(count)
            Schematic.rounded(strip, radius: expanded ? min(18, thick / 2) : thick / 2, fill: expanded ? DS.Color.controlBackground : DS.Color.black, stroke: expanded ? DS.Color.settingsGroupRim : nil)
            let ringDiameter: CGFloat = expanded ? 15 : min(8.2, thick * 0.64 + 1.2)
            let ringCenterOffset: CGFloat = expanded ? 15 : thick / 2
            let rtl = isRTL
            for i in 0..<count {
                let (r, label) = previewItem(at: i), along = pad + pitch * (CGFloat(i) + 0.5)
                let ltrRingX = strip.minX + ringCenterOffset
                let ringX = rtl ? strip.maxX - ringCenterOffset : ltrRingX
                let c = e.pick(NSPoint(x: ringX, y: strip.maxY - along), NSPoint(x: strip.minX + along, y: strip.midY + (expanded ? 5 : 0)))
                drawDial(center: c, diameter: ringDiameter, fraction: r.fraction, color: r.color)
                let textX = ltrRingX + ringDiameter / 2 + 5
                let w = e.pick(max(0, strip.maxX - textX - 8), max(8, pitch - 6))
                if expanded, !e.isVertical || w > 10 {
                    let ltrRect = NSRect(x: e.pick(textX, c.x - w / 2), y: e.pick(c.y - 6.5, strip.minY + 2), width: w, height: 13)
                    let targetRect = e.isVertical ? TextDraw.flipRect(ltrRect, in: strip, isRTL: rtl) : ltrRect
                    drawNote("\(label) \(r.text)", in: targetRect, alignment: e.pick(TextDraw.leadingAlignment(isRTL: rtl), .center), font: DS.Font.sensorRingDetail)
                }
            }
            if references.count > count { drawNote("+\(references.count - count)", in: Self.overflowIndicatorRect(in: desktop, strip: strip, edge: e, width: 24), font: DS.Font.sensorRingDetail) }
        }
        if let beat { drawCursor(at: beat == .pin ? NSPoint(x: desktop.midX, y: desktop.midY) : beat == .fullScreen ? NSPoint(x: desktop.midX, y: desktop.maxY - 30) : NSPoint(x: strip.midX, y: strip.midY)) }
        drawNote(L10n.shared.text(beat?.titleKey ?? "settings.edge.hoverHint"), in: NSRect(x: desktop.minX + 8, y: desktop.maxY - 34, width: max(0, desktop.width - 16), height: 14), alignment: TextDraw.leadingAlignment(isRTL: isRTL), font: DS.Font.edgeStripLabel)
    }
    static func stripRect(in tile: NSRect, edge: EdgeStripEdge, expanded: Bool, offset: Double = 0.5, items: Int = 4) -> NSRect {
        let span = edge.pick(tile.height, tile.width), box = tile.insetBy(dx: min(edge.pick(2, 4), tile.width / 2), dy: min(edge.pick(4, 2), tile.height / 2))
        let len = max(0, min(max(0, span - 8), max(36, expanded ? CGFloat(max(1, items)) * edge.pick(26, 66) + edge.pick(20, 16) : span * 0.66)))
        let expandedThick = edge.pick(min(expandedVerticalThickness, max(66, box.width - 24)), 38)
        return EdgeStripLayout.frame(size: edge.size(thickness: expanded ? expandedThick : 9, length: len), edge: edge, offset: offset, geometry: EdgeStripScreenGeometry(frame: box, visibleFrame: box))
    }
    static func overflowIndicatorRect(in tile: NSRect, strip: NSRect, edge: EdgeStripEdge, width: CGFloat) -> NSRect {
        edge == .top ? NSRect(x: strip.midX - width / 2, y: max(tile.minY + 1, strip.minY - 12), width: width, height: 11) : NSRect(x: clamp(edge == .right ? strip.minX - width - 2 : strip.maxX + 2, tile.minX + 1, tile.maxX - width - 1), y: strip.minY + 2, width: width, height: 11)
    }
}

/// The user's actual menu bar item, drawn by the same renderer the status item uses.
final class MenuBarPreviewView: SettingsPreviewView {
    private(set) var cards: [Card] = [], enabled = true, stripImage: NSImage?
    private var showsDesktop = false
    convenience init(cards: [Card] = [], modes: [String: MenuBarMode] = [:], options: [String: MenuBarOptions] = [:], snapshot: AppSnapshot = .empty, gap: CGFloat = MenuBarStrip.defaultRowGap, monochrome: Bool = false, enabled: Bool = true, showsDesktop: Bool = false) {
        self.init(frame: .zero)
        self.showsDesktop = showsDesktop
        update(cards: cards, modes: modes, options: options, snapshot: snapshot, gap: gap, monochrome: monochrome, enabled: enabled)
    }
    @discardableResult func update(cards: [Card], modes: [String: MenuBarMode], options: [String: MenuBarOptions], snapshot: AppSnapshot, gap: CGFloat = MenuBarStrip.defaultRowGap, monochrome: Bool, enabled: Bool = true) -> CGFloat {
        (self.cards, self.enabled, needsDisplay) = (cards, enabled, true)
        stripImage = enabled ? MenuBarStrip.image(cards: cards, modes: modes, options: options, snapshot: snapshot, gap: gap, monochrome: monochrome) : nil
        return stripImage?.size.width ?? 0
    }
    override func drawSchematic(in rect: NSRect) {
        guard rect.width > 40, rect.height > 20, let bar = showsDesktop ? drawDesktop(in: rect, radius: DS.Metrics.settingsGroupRadius, bandHeight: 24).map({ NSRect(x: $0.minX, y: $0.maxY - 24, width: $0.width, height: 24) }) : rect.centered(size: NSSize(width: rect.width - 8, height: clamp(rect.height * 0.72, 20, 34))), showsDesktop || bar.width > 80 else { return }
        if !showsDesktop { Schematic.rounded(bar, radius: 7, fill: DS.Color.previewMenuBarFill) }
        Self.drawSymbol("apple.logo", in: TextDraw.flipRect(NSRect(x: bar.minX + 12, y: bar.midY - 7, width: 14, height: 14), in: bar, isRTL: isRTL), color: DS.Color.previewMenuBarInk, pointSize: 11)
        if enabled, let img = stripImage, img.size.width > 0 {
            let s = min(1, max(1, bar.width - 74) / img.size.width), sz = NSSize(width: img.size.width * s, height: img.size.height * s)
            img.draw(in: TextDraw.flipRect(NSRect(x: bar.maxX - 14 - sz.width, y: bar.midY - sz.height / 2, width: sz.width, height: sz.height), in: bar, isRTL: isRTL))
        } else if !enabled || !showsDesktop {
            drawStatus(enabled: enabled, in: TextDraw.flipRect(NSRect(x: bar.maxX - 134, y: bar.midY - 7, width: 120, height: 14), in: bar, isRTL: isRTL), alignment: TextDraw.trailingAlignment(isRTL: isRTL))
        }
    }
}

/// Live popup preview: Overview card list (`mode == nil`) or Popup navigation demo (`mode != nil`).
final class PopupPreviewView: SettingsPreviewView {
    private(set) var mode: PopupNavigationMode?, cards: [Card] = [], enabled = true
    private var snapshot: AppSnapshot = .empty
    convenience init(mode: PopupNavigationMode? = nil, cards: [Card] = [], snapshot: AppSnapshot = .empty, enabled: Bool = true) {
        self.init(frame: .zero)
        update(mode: mode, cards: cards, snapshot: snapshot, enabled: enabled)
    }
    func update(mode: PopupNavigationMode? = nil, cards: [Card], snapshot: AppSnapshot, enabled: Bool = true) { (self.mode, self.cards, self.snapshot, self.enabled, needsDisplay) = (mode ?? self.mode, cards, snapshot, enabled, true) }
    func setMode(_ mode: PopupNavigationMode) { (self.mode, needsDisplay) = (mode, true) }
    func cardSummary(_ card: Card, fixedPrimaryRole: Bool = false) -> (binding: ChartBinding?, reading: ChartReading, item: EdgeStripItems.Reading, title: String) {
        let binding = card.primaryChart, reading = snapshot.reading(for: binding?.metrics ?? [])
        let item = EdgeStripItems.reading(reading, color: DS.Color.data(fixedPrimaryRole ? .primary : (reading.primary?.display.role ?? .primary)), descriptor: reading.primary.flatMap { snapshot.descriptors[$0.key.metric] })
        return (binding, reading, item, previewTitle(for: card, binding: binding, reading: reading))
    }
    func previewTitle(for card: Card, binding: ChartBinding?, reading: ChartReading? = nil) -> String { snapshot.resolvedTitle(explicit: card.title ?? binding?.title, reading: reading ?? snapshot.reading(for: binding?.metrics ?? []), ref: binding?.metrics.first, preferShort: true, fallback: L10n.shared.text("settings.cards.custom")) }
    static func normalizedBarHeights(for values: [Double], maxHeight: CGFloat) -> [CGFloat]? {
        let finite = values.filter(\.isFinite)
        guard maxHeight.isFinite, maxHeight > 0, let lo = finite.min(), let hi = finite.max(), hi > lo else { return nil }
        return finite.compactMap { BarPlotDraw.normalizedFraction(for: $0, in: lo...hi).map { max(1, maxHeight * CGFloat($0)) } }
    }
    override func drawSchematic(in rect: NSRect) {
        if let mode {
            guard let stage = drawDesktop(in: rect, inset: 10) else { return }
            let dual = mode == .dualColumn, w = stage.width * (dual ? 0.46 : 0.62), list = NSRect(x: dual ? stage.minX + 12 : stage.midX - w / 2, y: stage.minY + 12, width: w, height: stage.height - 24)
            let detail = dual ? NSRect(x: list.maxX + 8, y: list.minY, width: stage.maxX - list.maxX - 20, height: list.height) : list.insetBy(dx: -8, dy: 0)
            drawCardList(in: list, radius: 9, inset: (6, 6), overview: false)
            drawPanel(detail, radius: 9, alpha: 0.96)
            if let s = cards.first.map({ cardSummary($0, fixedPrimaryRole: true) }) {
                drawDial(center: NSPoint(x: detail.midX, y: detail.maxY - 38), diameter: min(48, detail.width * 0.36) + 2.5, fraction: s.item.fraction, color: s.item.color)
                drawNote("\(s.title) · \(s.item.text)", in: NSRect(x: detail.minX + 8, y: detail.minY + 10, width: detail.width - 16, height: 14), alignment: .center, font: DS.Font.headerDetail)
            }
            return drawCursor(at: NSPoint(x: detail.midX, y: detail.midY))
        }
        let panel = rect.centered(size: NSSize(width: clamp(rect.width * 0.94, 140, 340), height: clamp(rect.height * 0.96, 70, 160)))
        if panel.width > 80 { drawCardList(in: panel, radius: 10, inset: (10, 8), overview: true) }
    }
    private func drawCardList(in panel: NSRect, radius: CGFloat, inset: (CGFloat, CGFloat), overview: Bool) {
        drawPanel(panel, radius: radius)
        let inner = panel.insetBy(dx: inset.0, dy: inset.1), rtl = isRTL
        if overview, !enabled { return drawStatus(enabled: false, in: inner) }
        guard !cards.isEmpty else { return drawStatus(enabled: true, emptyKey: "settings.preview.noCards", in: inner) }
        let rows = min(cards.count, 4), rowH = inner.height / CGFloat(rows), valueW: CGFloat = 52
        for i in 0..<rows {
            let row = NSRect(x: inner.minX, y: inner.maxY - CGFloat(i + 1) * rowH, width: inner.width, height: rowH), s = cardSummary(cards[i])
            let side = clamp(rowH - 8, 12, 22), ltrMark = NSRect(x: row.minX + 2, y: row.midY - side / 2, width: side, height: side), mark = TextDraw.flipRect(ltrMark, in: row, isRTL: rtl), chart = s.binding?.chart ?? .value
            if [.ring, .ringGroup, .value, .detailCard].contains(chart) { drawDial(center: NSPoint(x: mark.midX, y: mark.midY), diameter: side, fraction: s.item.fraction, color: s.item.color) }
            else if let p = s.reading.primary, p.isAvailable, !p.points.isEmpty {
                if chart == .sparkline || chart == .line { BarPlotDraw.drawNormalizedLine(layout: BarColumns.make(series: [p], columns: min(24, p.points.count)), series: 0, in: mark, color: s.item.color, lineWidth: 1.4) }
                else if let h = Self.normalizedBarHeights(for: p.points.suffix(8).map(\.value), maxHeight: mark.height) { BarPlotDraw.drawStacked(layout: Self.barColumns([h.map(Double.init)]), series: [(0, s.item.color)], scale: Double(mark.height), in: mark, isFlipped: false) }
            }
            let titleRect = TextDraw.flipRect(NSRect(x: ltrMark.maxX + 6, y: row.midY - 7, width: max(10, row.maxX - ltrMark.maxX - 6 - valueW), height: 14), in: row, isRTL: rtl)
            let valueRect = TextDraw.flipRect(NSRect(x: row.maxX - valueW, y: row.midY - 7, width: valueW, height: 14), in: row, isRTL: rtl)
            drawNote(s.title, in: titleRect, alignment: TextDraw.leadingAlignment(isRTL: rtl))
            drawNote(s.item.text, in: valueRect, alignment: TextDraw.trailingAlignment(isRTL: rtl), font: DS.Font.headerDetail)
            if i < rows - 1 { drawHairline(x: row.minX, y: row.minY, width: row.width, height: 0.5, color: DS.Color.popupRule) }
        }
        if overview, cards.count > 4 {
            let moreRect = TextDraw.flipRect(NSRect(x: panel.maxX - 74, y: panel.minY + 1, width: 68, height: 12), in: panel, isRTL: rtl)
            drawNote(L10n.shared.text("settings.preview.more", cards.count - 4), in: moreRect, alignment: TextDraw.trailingAlignment(isRTL: rtl), font: DS.Font.edgeStripLabel)
        }
    }
}

/// Appearance page preview: stacked bars, mirrored bars, and dials from the current theme.
final class ThemePreviewCard: SettingsPreviewView {
    private static let sample = [0.30, 0.55, 0.38, 0.78, 0.46, 0.92, 0.34, 0.66, 0.52, 0.84, 0.40, 0.60]
    private static let plots = (stacked: barColumns([sample.map { $0 * 0.55 }, sample.map { $0 * 0.45 }]), mirrored: barColumns([sample, sample.reversed()]))
    override var isSchematic: Bool { true }
    override func drawSchematic(in rect: NSRect) {
        let inset = rect.insetBy(dx: 16, dy: 12), c = DS.Color.data
        guard inset.width > 240, inset.height > 80 else { return }
        let left = TextDraw.flipRect(NSRect(x: inset.minX, y: inset.minY, width: floor((inset.width - 16) * 0.60), height: inset.height), in: inset, isRTL: isRTL), inner = left.insetBy(dx: 14, dy: 14)
        drawPanel(left)
        drawNote("CPU · \(L10n.shared.text("settings.schematic.user")) / \(L10n.shared.text("settings.schematic.system"))", in: NSRect(x: inner.minX, y: inner.maxY - 14, width: inner.width, height: 14), alignment: TextDraw.leadingAlignment(isRTL: isRTL))
        BarPlotDraw.drawStacked(layout: Self.plots.stacked, series: [(0, c(.primary)), (1, c(.secondary))], scale: 1, in: NSRect(x: inner.minX, y: inner.minY + 52, width: inner.width, height: inner.height - 72), isFlipped: false)
        for (i, (r, f)) in [(ColorRole.primary, 0.72), (.secondary, 0.48), (.tertiary, 0.30), (.accent, 0.62)].enumerated() { drawDial(center: NSPoint(x: inner.minX + 18 + CGFloat(i) * 52, y: inner.minY + 20), diameter: 34, fraction: f, color: c(r)) }
        let right = TextDraw.flipRect(NSRect(x: inset.minX + left.width + 16, y: inset.minY, width: inset.width - left.width - 16, height: inset.height), in: inset, isRTL: isRTL)
        drawPanel(right)
        BarPlotDraw.drawMirrored(layout: Self.plots.mirrored, in: right.insetBy(dx: 12, dy: 12), upScale: 1, downScale: 1, upColor: c(.secondary), downColor: c(.primary), isFlipped: false)
    }
}

/// Everything the live Dock tile needs; shared by the Overview card and Dock page.
struct DockPreviewState: Equatable {
    var style: DockIconStyle = .bars, reading = ChartReading(), secondaryReading = ChartReading()
    var title = "", secondaryTitle = "", role: ColorRole = .primary, secondaryRole: ColorRole = .secondary, enabled = true
    var descriptor: MetricDescriptor? = nil
    @MainActor static func resolve(layout: SurfaceLayout?, settings: UserSettings, snapshot: AppSnapshot) -> DockPreviewState {
        let binding = layout?.cards.compactMap(\.primaryChart).first, sec = settings.dockSecondaryMetric
        let refs = (binding?.metrics.isEmpty == false ? binding?.metrics : nil) ?? [.local(DockIconMetric.cpu.metricName)]
        func channel(_ ref: MetricRef, _ explicit: DisplayText?, _ fallback: LocalizationKey, _ defaultRole: ColorRole) -> (ChartReading, String, ColorRole) {
            let r = snapshot.reading(for: ref)
            return (r, snapshot.resolvedTitle(explicit: explicit, reading: r, ref: ref, preferShort: true, fallback: L10n.shared.text(fallback)), r.primary?.display.role ?? BuiltinMetrics.display(for: ref.name)?.role ?? defaultRole)
        }
        let p = channel(refs[0], binding?.title, DockIconMetric.cpu.titleKey, .primary), s = channel(refs.count > 1 ? refs[1] : .local(sec.metricName), nil, sec.titleKey, refs.count > 1 ? .secondary : sec.role)
        return DockPreviewState(style: settings.dockIconStyle, reading: p.0, secondaryReading: s.0, title: p.1, secondaryTitle: s.1, role: p.2, secondaryRole: s.2, enabled: settings.dockTileEnabled, descriptor: p.0.primary.flatMap { snapshot.descriptors[$0.key.metric] })
    }
}

/// Dock shelf preview shared by the Overview card and the Dock page.
final class DockPreviewView: SettingsPreviewView {
    private let tile = DockTileView(frame: .zero)
    private(set) var state = DockPreviewState()
    private func shelfMetrics() -> (shelf: NSRect, size: CGFloat) {
        let h = clamp(bounds.height * 0.38, 46, 52), w = min(max(1, bounds.width - 16), min(360, (h - 12) * 5 + 38))
        return (NSRect(x: (bounds.width - w) / 2, y: 2, width: w, height: h), h - 12)
    }
    convenience init(state: DockPreviewState = DockPreviewState()) {
        self.init(frame: .zero)
        addSubview(tile)
        update(state, force: true)
    }
    func update(_ state: DockPreviewState, force: Bool = false) {
        guard force || state != self.state else { return }
        (self.state, tile.alphaValue) = (state, state.enabled ? 1 : 0.55)
        tile.apply(state)
    }
    override func layout() {
        super.layout()
        let (shelf, size) = shelfMetrics()
        (tile.frame, needsDisplay) = (NSRect(x: shelf.midX - size / 2, y: shelf.minY + 6, width: size, height: size), true)
    }
    override func drawSchematic(in rect: NSRect) {
        let (shelf, size) = shelfMetrics()
        guard shelf.width > 0 else { return }
        Schematic.rounded(shelf, radius: shelf.height * 0.30, gradient: (DS.Color.previewDockShelfTop, DS.Color.previewDockShelfBottom))
        for (i, symbol) in ["folder.fill", "message.fill", nil, "music.note", "photo.fill"].enumerated() {
            let slot = NSRect(x: shelf.midX - (size * 5 + 8) / 2 + CGFloat(i) * (size + 2), y: shelf.minY + 6, width: size, height: size)
            if let symbol {
                Schematic.rounded(slot.insetBy(dx: 0.5, dy: 0.5), radius: size * 0.22, fill: DS.Color.overviewChipFill)
                Self.drawSymbol(symbol, in: slot.insetBy(dx: size * 0.20, dy: size * 0.20), color: DS.Color.schematicInk, pointSize: size * 0.52, weight: .medium)
            }
            Schematic.dot(in: NSRect(x: slot.midX - 1.5, y: shelf.minY + 3, width: 3, height: 3), color: DS.Color.previewDockRunningDot)
        }
    }
}

/// One overview card: preview above, icon + name + switch below, then an entry row with a chevron.
final class SettingsOverviewCard: SettingsPreviewView {
    private let statusSwitch = makeSettingsSwitch(label: ""), detailLabel = makeSettingsLabel("", font: DS.Font.body, color: DS.Color.secondaryLabel, compressible: true)
    private var title = "", actionButton: SettingsRowButton?, preview: NSView?, hoverTracking: NSTrackingArea?, action: (() -> Void)?, onToggle: ((Bool) -> Void)?
    convenience init(title: String, symbol: String, actionTitle: String, preview: NSView, action: @escaping () -> Void, onToggle: ((Bool) -> Void)? = nil) {
        self.init(frame: .zero)
        (self.title, self.preview, self.action, self.onToggle) = (title, preview, action, onToggle)
        let icon = NSImageView(image: .sfSymbol(symbol, pointSize: 14, weight: .medium, color: DS.Color.secondaryLabel, size: 18) ?? NSImage())
        icon.pin(width: 18, height: 18)
        (statusSwitch.target, statusSwitch.action) = (self, #selector(toggleStatus))
        statusSwitch.setAccessibilityLabel(title)
        let entry = SettingsRowButton(label: L10n.shared.text("settings.overview.entry", title, actionTitle), onPress: action) { [weak self] bounds, rtl in
            if self?.actionButton?.isHighlighted == true { Schematic.fillRect(bounds, color: DS.Color.popupRule) }
            Schematic.flippedSymbol(disclosureChevronSymbol(isRTL: rtl), in: NSRect(x: bounds.maxX - 8, y: bounds.midY - 6, width: 8, height: 12), bounds: bounds, isRTL: rtl, color: DS.Color.secondaryLabel, pointSize: 11, weight: .semibold)
        }
        (entry.bezelStyle, entry.focusRingType, actionButton) = (.inline, .exterior, entry)
        detailLabel.pinCenterY(in: entry, leading: 0, trailing: 14)
        let header = makeSettingsStack([icon, makeSettingsLabel(title, font: DS.Font.settingsGroup, compressible: true), makeSettingsSpacer(), statusSwitch], spacing: 7)
        let card = makeSettingsStack([preview, header, entry], orientation: .vertical, alignment: .leading, spacing: 8)
        card.pinEdges(to: self, top: 12, leading: 18, bottom: 14, trailing: 18)
        let minPreview = preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 140)
        minPreview.priority = .defaultHigh
        NSLayoutConstraint.activate([minPreview, entry.heightAnchor.constraint(equalToConstant: 20)] + [preview, header, entry].map { $0.widthAnchor.constraint(equalTo: card.widthAnchor) })
    }
    override var isInteractive: Bool { true }
    func update(on: Bool, detail: String) {
        statusSwitch.state = on ? .on : .off
        preview?.alphaValue = on ? 1 : 0.5
        statusSwitch.setAccessibilityLabel("\(title) \(L10n.shared.text(on ? "settings.status.on" : "settings.status.off"))")
        if detailLabel.stringValue != detail { detailLabel.stringValue = detail }
    }
    @objc private func toggleStatus() { onToggle?(statusSwitch.state == .on) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { hit in [statusSwitch, actionButton].compactMap { $0 }.first { hit.isDescendant(of: $0) } ?? self } }
    override func mouseDown(with event: NSEvent) { action?() }
    override func mouseEntered(with event: NSEvent) { (preview as? EdgePreviewView)?.setHovered(true) }
    override func mouseExited(with event: NSEvent) { (preview as? EdgePreviewView)?.setHovered(false) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if preview is EdgePreviewView { installTrackingArea(&hoverTracking, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]) }
    }
    override func draw(_ dirtyRect: NSRect) { Schematic.card(in: bounds, radius: 12, gradient: (DS.Color.settingsOverviewBackdropTop, DS.Color.settingsOverviewBackdropBottom)) }
}
