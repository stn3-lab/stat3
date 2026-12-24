import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

func unitClamp<T: FloatingPoint>(_ value: T) -> T { min(1, max(0, value)) }
func availableValue(_ series: ChartSeries?) -> Double? {
    guard let series, series.isAvailable, let value = series.latest?.value, value.isFinite else { return nil }
    return value
}
func componentSeries(in reading: ChartReading, key: String) -> ChartSeries? {
    reading.series.first { $0.key.attributes["component"] == key || $0.key.attributes["state"] == key }
}

/// Draws a card's layout tree: single-chart and composed cards alike divide the canvas rectangle
/// into leaves whose sizes and typography come from `DS`.
@MainActor
final class CardCanvasView: FlippedLeafView {
    private indirect enum Shape {
        case row([Shape], [Double]?), column([Shape], [Double]?), grid(columns: Int, [Shape]), leaf(CardNode, NSView)
    }

    private static let spacing: CGFloat = 8
    private let root: Shape, updaters: [(AppSnapshot, ModulePanelSettings?) -> Void], containsBattery: Bool
    private var hasBattery = false
    var reservesHeaderTrailingClearance = false {
        didSet { for case let leaf as FlippedLeafView in subviews { leaf.reservesTrailingClearance = reservesHeaderTrailingClearance } }
    }
    var batteryRowHeight: CGFloat { hasBattery ? DS.Metrics.powerBatteryRowHeight + DS.Metrics.powerBatteryRowGap : 0 }

    init(card: Card, preferredRingSide: CGFloat? = nil) {
        containsBattery = card.layout.leaves.contains(.battery)
        var views: [NSView] = [], updaters: [(AppSnapshot, ModulePanelSettings?) -> Void] = []
        func add<V: NSView>(_ node: CardNode, _ view: V, _ update: @escaping (V, AppSnapshot, ModulePanelSettings?) -> Void) -> Shape {
            views.append(view)
            updaters.append { update(view, $0, $1) }
            return .leaf(node, view)
        }
        func leaf<V: NSView>(_ node: CardNode, _ view: V, _ update: @escaping (V, AppSnapshot) -> Void) -> Shape { add(node, view) { v, s, _ in update(v, s) } }
        func build(_ node: CardNode) -> Shape {
            switch node {
            case .row(let children, let weights): .row(children.map(build), weights)
            case .column(let children, let weights): .column(children.map(build), weights)
            case .grid(let columns, let children): .grid(columns: columns, children.map(build))
            case .chart(let binding, _):
                if let plotKind = PlotChartView.Kind(binding.chart) {
                    leaf(node, PlotChartView(kind: plotKind)) { plot, s in
                        let reading = s.reading(for: binding.metrics), resolved = plotKind == .line ? Self.disambiguatedLinePlot(reading) : (reading, [])
                        plot.reasonText = ReadingText.reason(for: reading)
                        if plotKind == .value { plot.qualifierText = ReadingText.qualifier(for: reading, now: s.generatedAt) }
                        if plotKind == .line { plot.legendLabels = resolved.1 }
                        plot.reading = resolved.0
                    }
                } else if binding.chart == .ringGroup {
                    leaf(node, RingGroupLeafView(count: binding.metrics.count, preferredSide: preferredRingSide)) { $0.update($1.reading(for: binding.metrics), descriptors: $1.descriptors) }
                } else {
                    leaf(node, RingChartView()) { ring, s in
                        let reading = s.reading(for: binding.metrics)
                        ring.apply(reading: reading, seriesIndex: 0, descriptors: s.descriptors, reason: ReadingText.reason(for: reading), qualifier: ReadingText.qualifier(for: reading, now: s.generatedAt))
                    }
                }
            case .reading(let ref, let label): leaf(node, ReadingLeafView(label: label)) { $0.update($1.reading(for: ref), now: $1.generatedAt) }
            case .ring(let spec): leaf(node, RingChartView()) { Self.applyRingLeaf(spec, to: $0, snapshot: $1) }
            case .header(let spec): leaf(node, HeaderLeafView()) { $0.update(spec, snapshot: $1) }
            case .legendRow(let refs): leaf(node, LegendRowView()) { $0.update(refs, snapshot: $1) }
            case .composition(let ref): leaf(node, CompositionLeafView()) { $0.update(ref, snapshot: $1) }
            case .battery: leaf(node, BatteryLeafView()) { $0.update($1.liveBattery, present: $1.battery != nil) }
            case .volumeList(let spec): add(node, VolumeListLeafView()) { $0.update(spec, snapshot: $1, settings: $2) }
            case .bandwidth(let spec): leaf(node, BandwidthLeafView()) { $0.update(spec, snapshot: $1) }
            }
        }
        (root, self.updaters) = (build(card.layout), updaters)
        super.init(frame: .zero)
        views.forEach(addSubview)
    }
    override func layout() { place(root, in: bounds) }

    func update(_ snapshot: AppSnapshot, diskSettings: ModulePanelSettings? = nil) {
        let wantsBattery = containsBattery && snapshot.battery != nil
        if wantsBattery != hasBattery { (hasBattery, needsLayout) = (wantsBattery, true) }
        updaters.forEach { $0(snapshot, diskSettings) }
    }

    // MARK: - Layout & series resolution
    private func place(_ shape: Shape, in rect: NSRect) {
        switch shape {
        case .leaf(.ring(let leaf), let view):
            let side = Self.side(of: leaf.size)
            view.frame = NSRect(x: rect.midX - side / 2, y: rect.minY + 8, width: side, height: side)
        case .leaf(.chart(let binding, _), let view) where binding.chart == .ring:
            let side = max(0, min(rect.width, rect.height, DS.Metrics.largeRing))
            view.frame = rect.centered(size: NSSize(width: side, height: side))
        case .leaf(_, let view):
            view.frame = NSRect(x: rect.minX, y: rect.minY, width: max(0, rect.width), height: max(0, rect.height))
        case .row(let children, let weights):
            if let leaves = ringRowLeaves(children) {
                let col = DS.Metrics.blockContentWidth / CGFloat(leaves.count)
                leaves.enumerated().forEach { $1.view.frame = mirror(NSRect(x: DS.Metrics.popupInset + CGFloat($0) * col + (col - $1.side) / 2, y: rect.minY + 8, width: $1.side, height: $1.side), in: rect) }
                return
            }
            var x = rect.minX
            for (child, w) in zip(children, Self.divide(count: children.count, span: rect.width, weights: weights, spacing: Self.spacing)) {
                place(child, in: mirror(NSRect(x: x, y: rect.minY, width: w, height: max(0, rect.height)), in: rect))
                x += w + Self.spacing
            }
        case .column(let children, let weights):
            var y = rect.minY
            for (child, h) in zip(children, Self.divide(count: children.count, span: rect.height, fixed: children.map(intrinsicHeight), weights: weights)) {
                place(child, in: NSRect(x: rect.minX, y: y, width: max(0, rect.width), height: h))
                y += h
            }
        case .grid(let columns, let children):
            let cols = max(columns, 1), rows = max((children.count + cols - 1) / cols, 1)
            let w = max(0, (rect.width - Self.spacing * CGFloat(cols - 1)) / CGFloat(cols)), h = max(0, (rect.height - Self.spacing * CGFloat(rows - 1)) / CGFloat(rows))
            for (i, child) in children.enumerated() {
                place(child, in: mirror(NSRect(x: rect.minX + CGFloat(i % cols) * (w + Self.spacing), y: rect.minY + CGFloat(i / cols) * (h + Self.spacing), width: w, height: h), in: rect))
            }
        }
    }
    private func ringRowLeaves(_ children: [Shape]) -> [(view: NSView, side: CGFloat)]? {
        let leaves: [(NSView, CGFloat)] = children.compactMap { if case .leaf(.ring(let leaf), let view) = $0 { (view, Self.side(of: leaf.size)) } else { nil } }
        return !leaves.isEmpty && leaves.count == children.count ? leaves : nil
    }
    private static func divide(count: Int, span: CGFloat, fixed: [CGFloat?]? = nil, weights: [Double]?, spacing: CGFloat = 0) -> [CGFloat] {
        guard count > 0 else { return [] }
        let slots = fixed ?? Array(repeating: nil, count: count)
        let available = max(0, span - spacing * CGFloat(count - 1) - slots.compactMap { $0 }.reduce(0, +))
        let shares = weights.flatMap { w -> [Double]? in
            guard w.count == count, w.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            let sum = w.reduce(0, +)
            return sum.isFinite && sum > 0 ? w : nil
        } ?? Array(repeating: 1, count: count)
        let totalShare = (0..<count).filter { slots[$0] == nil }.map { shares[$0] }.reduce(0, +)
        return (0..<count).map { i in max(0, slots[i] ?? (totalShare > 0 ? available * CGFloat(shares[i] / totalShare) : 0)) }
    }
    private func intrinsicHeight(_ shape: Shape) -> CGFloat? {
        switch shape {
        case .leaf(.ring(let leaf), _): Self.side(of: leaf.size) + 8
        case .leaf(.reading, _): 21
        case .leaf(.header, _): 24
        case .leaf(.legendRow, _): 26
        case .leaf(.composition, _): 52
        case .leaf(.battery, _): batteryRowHeight
        case .leaf(.volumeList, _): 84
        case .leaf(.bandwidth, _): 100
        case .leaf(.chart(let b, _), _) where b.chart == .stackedBars: 70
        case .leaf(.chart(let b, _), _) where b.chart == .ringGroup: DS.Metrics.sensorRing + 8
        case .row(let children, _): ringRowLeaves(children)?.map(\.side).max().map { $0 + 8 }
        default: nil
        }
    }
    private static func side(of size: RingLeaf.Size) -> CGFloat { size == .small ? DS.Metrics.sensorRing : DS.Metrics.largeRing }

    static func disambiguatedLinePlot(_ reading: ChartReading) -> (reading: ChartReading, labels: [String]) {
        let series = reading.series
        var labels = series.map { L10n.shared.text($0.display.title) }
        for (title, count) in labels.reduce(into: [String: Int](), { $0[$1, default: 0] += 1 }) where count > 1 {
            let indices = labels.indices.filter { labels[$0] == title }
            let allKeys = Set(indices.flatMap { series[$0].key.attributes.values.keys }).sorted()
            let varying = allKeys.filter { key in Set(indices.map { series[$0].key.attributes[key] }).count > 1 }
            for idx in indices {
                let parts = (varying.isEmpty ? allKeys : varying).compactMap { series[idx].key.attributes[$0] }.filter { !$0.isEmpty }
                if !parts.isEmpty { labels[idx] = "\(title) · \(parts.joined(separator: ", "))" }
            }
            let remaining = indices.reduce(into: [String: Int]()) { $0[labels[$1], default: 0] += 1 }
            for idx in indices where remaining[labels[idx], default: 0] > 1 && !series[idx].key.metric.resource.rawValue.isEmpty {
                labels[idx] = "\(labels[idx]) · \(series[idx].key.metric.resource.rawValue)"
            }
        }
        var usedRoles = Set<ColorRole>()
        let allRoles = ColorRole.allCases
        let resolved: [ChartSeries] = series.enumerated().map { index, item in
            let role = usedRoles.insert(item.display.role).inserted ? item.display.role
                : (allRoles.first { usedRoles.insert($0).inserted } ?? allRoles[index % allRoles.count])
            guard role != item.display.role else { return item }
            let d = item.display
            return ChartSeries(key: item.key, display: MetricDisplay(title: d.title, shortTitle: d.shortTitle, groupTitle: d.groupTitle, format: d.format, role: role, components: d.components),
                               points: item.points, latest: item.latest, freshness: item.freshness, expectedInterval: item.expectedInterval)
        }
        return (ChartReading(series: resolved), labels)
    }

    private static func applyRingLeaf(_ leaf: RingLeaf, to ring: RingChartView, snapshot: AppSnapshot) {
        let series = snapshot.reading(for: leaf.metric).primary, value = availableValue(series)
        let label = leaf.label.map(L10n.shared.text) ?? series.map { L10n.shared.text($0.display.shortTitle ?? $0.display.title) } ?? ""
        let (valueText, singleFraction): (String, Double?) = if let series, let value {
            switch leaf.value {
            case .metric: (MetricFormatter.shared.string(value: value, format: series.display.format), BarScale.fixedScale(for: series.display.format).map { unitClamp(value / $0) })
            case .gigahertz: (GPUFrequencyScale.text(value), GPUFrequencyScale.fraction(value))
            case .degrees: (ReadingText.degrees(value), unitClamp(value / RingScale.temperatureCeilingCelsius))
            case .fraction: (MetricFormatter.shared.string(value: value, format: .ratio(fractionDigits: 0)), unitClamp(value))
            }
        } else { (MetricFormatter.missing, nil) }
        var segments: [RingChartView.Segment] = []
        if let comp = leaf.composition, let total = availableValue(snapshot.reading(for: comp.denominator).primary), total > 0 {
            let reading = snapshot.reading(for: comp.metric)
            segments = (reading.series.first?.display.components ?? []).compactMap { c in
                availableValue(componentSeries(in: reading, key: c.key)).map { RingChartView.Segment(fraction: unitClamp($0 / total), role: c.role) }
            }
        } else if leaf.composition == nil, let series, let singleFraction {
            segments = [RingChartView.Segment(fraction: singleFraction, role: series.display.role)]
        }
        let detailText = leaf.detail.map { availableValue(snapshot.reading(for: $0.metric).primary).map(MetricFormatter.shared.gigahertz) ?? "" } ?? (leaf.labelBelow ? label : "")
        let valueFont = leaf.size == .large ? DS.Font.memoryRingValue : (valueText.contains("GHz") ? DS.Font.unitDialValue : DS.Font.sensorDialValue)
        ring.configure(valueText: valueText, caption: leaf.labelBelow ? "" : label, detail: detailText, segments: segments, valueFont: valueFont)
    }
}

@MainActor
private extension RingChartView {
    func apply(reading: ChartReading, seriesIndex index: Int, descriptors: [MetricIdentity: MetricDescriptor], reason: String? = nil, qualifier: String? = nil) {
        (seriesIndex, self.descriptor, reasonText, qualifierText, self.reading) = (index, reading.series.indices.contains(index) ? descriptors[reading.series[index].key.metric] : nil, reason, qualifier, reading)
    }
}

// MARK: - Leaf views

/// Shared "— plus a reason" texts, so a leaf never invents a value.
@MainActor
enum ReadingText {
    static func degrees(_ value: Double) -> String { MetricFormatter.shared.string(value: value, format: .temperature) }
    static func reason(for reading: ChartReading) -> String? {
        reading.series.isEmpty ? L10n.shared.text(for: UnavailableReason.noData) : reading.series.first(where: { !$0.isAvailable }).flatMap { L10n.shared.text(for: $0.freshness) }
    }
    static func value(for series: ChartSeries?) -> String {
        guard let series, let value = availableValue(series) else { return MetricFormatter.missing }
        return MetricFormatter.shared.string(value: value, format: series.display.format)
    }
    static func qualifier(for reading: ChartReading, now: Date) -> String? { reading.series.first(where: { $0.isAvailable && !$0.freshness.isFresh }).flatMap { L10n.shared.text(for: $0.freshness, now: now) } }
}

/// Shared flipped base for card leaves with RTL-aware rect mirroring, text, and dot drawing.
@MainActor
class FlippedLeafView: NSView {
    override init(frame frameRect: NSRect) { super.init(frame: frameRect) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("\(Self.self) is created in code") }
    override var isFlipped: Bool { true }
    var reservesTrailingClearance = false { didSet { if reservesTrailingClearance != oldValue { needsDisplay = true } } }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        markForDisplayRecursively()
    }
    var popupContentRect: NSRect { NSRect(x: bounds.minX + DS.Metrics.popupInset, y: bounds.minY, width: max(0, bounds.width - DS.Metrics.popupInset * 2), height: max(0, bounds.height)) }
    func mirror(_ rect: NSRect, in container: NSRect? = nil) -> NSRect { TextDraw.flipRect(rect, in: container ?? bounds, isRTL: isRTL) }
    func drawText(_ string: String, in rect: NSRect, container: NSRect? = nil, font: NSFont, color: NSColor = DS.Color.label, edge: TextDraw.HorizontalEdge = .leading, verticallyCentered: Bool = false) {
        TextDraw.draw(string, in: rect, mirroredIn: container ?? bounds, isRTL: isRTL, font: font, color: color, edge: edge, verticallyCentered: verticallyCentered)
    }
    func drawPair(_ leading: String, _ trailing: String, in rect: NSRect, container: NSRect? = nil) {
        drawText(leading, in: rect, container: container, font: DS.Font.body)
        drawText(trailing, in: rect, container: container, font: DS.Font.blockLegendValue, edge: .trailing)
    }
    func drawDot(color: NSColor, x: CGFloat, y: CGFloat, size: CGFloat = DS.Metrics.legendDot, container: NSRect? = nil) {
        Schematic.dot(in: mirror(NSRect(x: x, y: y, width: size, height: size), in: container), color: color)
    }
    func drawLegendEntry(dot: NSRect, labelRect: NSRect, valueRect: NSRect, color: NSColor, label: String, value: String, labelColor: NSColor = DS.Color.label, verticallyCentered: Bool = false) {
        Schematic.dot(in: dot, color: color)
        TextDraw.draw(label, in: labelRect, font: DS.Font.body, color: labelColor, alignment: TextDraw.leadingAlignment(isRTL: isRTL), verticallyCentered: verticallyCentered)
        TextDraw.draw(value, in: valueRect, font: DS.Font.blockLegendValue, color: DS.Color.label, alignment: TextDraw.trailingAlignment(isRTL: isRTL), verticallyCentered: verticallyCentered)
    }
}

/// A ring group's rings, side by side inside the leaf's rectangle.
@MainActor
final class RingGroupLeafView: FlippedLeafView {
    private let rings: [RingChartView], preferredSide: CGFloat?
    init(count: Int, preferredSide: CGFloat? = nil) {
        (rings, self.preferredSide) = ((0..<min(max(count, 1), 8)).map { _ in RingChartView() }, preferredSide)
        super.init(frame: .zero)
        rings.forEach(addSubview)
    }
    override func layout() {
        guard !rings.isEmpty else { return }
        let side = max(0, min(bounds.height, bounds.width / CGFloat(rings.count), preferredSide ?? .greatestFiniteMagnitude))
        let spacing = rings.count > 1 ? max(0, (bounds.width - side * CGFloat(rings.count)) / CGFloat(rings.count - 1)) : 0, startX = rings.count > 1 ? bounds.minX : bounds.midX - side / 2
        rings.enumerated().forEach { $1.frame = mirror(NSRect(x: startX + CGFloat($0) * (side + spacing), y: bounds.midY - side / 2, width: side, height: side)) }
    }
    func update(_ reading: ChartReading, descriptors: [MetricIdentity: MetricDescriptor] = [:]) { rings.enumerated().forEach { $1.apply(reading: reading, seriesIndex: $0, descriptors: descriptors) } }
}

/// `Name   value` outside any chart, with the reason in the value's place when there is no value.
@MainActor
final class ReadingLeafView: FlippedLeafView {
    private let label: DisplayText?
    private(set) var name = "", value = MetricFormatter.missing, note = ""
    init(label: DisplayText?) {
        self.label = label
        super.init(frame: .zero)
    }
    override func draw(_ dirtyRect: NSRect) {
        let c = popupContentRect, y = bounds.minY + 4, valW = max(0, min(72, c.width / 2)), noteW: CGFloat = note.isEmpty ? 0 : 64
        drawText(name, in: NSRect(x: c.minX, y: y, width: max(c.width - valW - noteW - 8, 0), height: 17), font: DS.Font.body)
        if !note.isEmpty { drawText(note, in: NSRect(x: c.maxX - valW - noteW, y: y, width: noteW, height: 17), font: DS.Font.caption, color: DS.Color.secondaryLabel, edge: .trailing) }
        drawText(value, in: NSRect(x: c.maxX - valW, y: y, width: valW, height: 17), font: DS.Font.blockLegendValue, edge: .trailing)
    }
    func update(_ reading: ChartReading, now: Date) {
        let series = reading.series.first
        let nextName = L10n.shared.text(label ?? series?.display.title ?? .literal(""))
        let nextValue = ReadingText.value(for: series)
        let nextNote = ReadingText.reason(for: reading) ?? ReadingText.qualifier(for: reading, now: now) ?? ""
        guard nextName != name || nextValue != value || nextNote != note else { return }
        (name, value, note, needsDisplay) = (nextName, nextValue, nextNote, true)
    }
}

/// Card title on the leading edge and one or more readings on the trailing edge.
@MainActor
final class HeaderLeafView: FlippedLeafView {
    private var leaf: HeaderLeaf?, primaryText: String?
    private(set) var detail = MetricFormatter.missing

    static func readingRect(width: CGFloat, reservesTrailingClearance: Bool) -> NSRect {
        let inset = DS.Metrics.popupInset, trailing = reservesTrailingClearance ? DS.Metrics.popupRemoveBadgeSize + 6 : 0
        return NSRect(x: inset, y: 0, width: max(1, width - inset * 2 - trailing), height: 17)
    }
    static func layoutRects(width: CGFloat, y: CGFloat = 0, title: String, primaryText: String? = nil, detail: String, reservesTrailingClearance: Bool) -> (title: NSRect, primary: NSRect?, detail: NSRect) {
        let rect = readingRect(width: width, reservesTrailingClearance: reservesTrailingClearance)
        let refAscender = (primaryText != nil ? DS.Font.headerReading : DS.Font.body).ascender
        let titleY = y + max(0, refAscender - DS.Font.body.ascender)
        let detailY = y + max(0, refAscender - DS.Font.headerDetail.ascender)
        let detailW = min(rect.width, TextDraw.width(detail, font: DS.Font.headerDetail)), leadingW = max(0, rect.width - detailW - 6)
        let detailRect = NSRect(x: rect.maxX - detailW, y: detailY, width: detailW, height: 15)
        guard primaryText != nil else { return (NSRect(x: rect.minX, y: titleY, width: leadingW, height: 17), nil, detailRect) }
        let titleW = min(TextDraw.width(title, font: DS.Font.body), leadingW), primaryX = rect.minX + titleW + 8
        return (NSRect(x: rect.minX, y: titleY, width: titleW, height: 17), NSRect(x: primaryX, y: y, width: max(0, rect.minX + leadingW - primaryX), height: 18), detailRect)
    }
    func update(_ leaf: HeaderLeaf, snapshot: AppSnapshot) {
        let parts: [String] = leaf.readings.compactMap { r in
            guard let s = snapshot.reading(for: r.metric).primary, let v = availableValue(s) else { return nil }
            return r.value == .degrees ? ReadingText.degrees(v) : MetricFormatter.shared.string(value: v, format: s.display.format)
        }
        let nextDetail = parts.isEmpty ? MetricFormatter.missing : parts.joined(separator: " · ")
        let nextPrimary = leaf.primary.map { ReadingText.value(for: snapshot.reading(for: $0).primary) }
        guard self.leaf != leaf || detail != nextDetail || primaryText != nextPrimary else { return }
        (self.leaf, detail, primaryText, needsDisplay) = (leaf, nextDetail, nextPrimary, true)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let leaf else { return }
        let topY: CGFloat = primaryText != nil ? 6 : (leaf.kind == .detail ? 7 : 8)
        let title = L10n.shared.text(leaf.title ?? .literal("")), rects = Self.layoutRects(width: bounds.width, y: topY, title: title, primaryText: primaryText, detail: detail, reservesTrailingClearance: reservesTrailingClearance)
        if rects.title.width > 0 { drawText(title, in: rects.title, font: DS.Font.body) }
        if let primaryText, let primaryRect = rects.primary, primaryRect.width > 0 { drawText(primaryText, in: primaryRect, font: DS.Font.headerReading) }
        drawText(detail, in: rects.detail, font: DS.Font.headerDetail, edge: .trailing)
    }
}

/// The power card's composition bar and its 2×2 legend.
@MainActor
final class CompositionLeafView: FlippedLeafView {
    private struct Component: Equatable { let title: DisplayText, role: ColorRole, value: String, watts: Double }
    private var components: [Component] = []
    var componentReadouts: [(value: String, watts: Double)] { components.map { ($0.value, $0.watts) } }

    func update(_ ref: MetricRef, snapshot: AppSnapshot) {
        let reading = snapshot.reading(for: ref)
        let next = (reading.series.first?.display.components ?? []).map { c -> Component in
            availableValue(componentSeries(in: reading, key: c.key))
                .map { Component(title: c.title, role: c.role, value: MetricFormatter.shared.string(value: $0, format: .power), watts: max(0, $0)) }
                ?? Component(title: c.title, role: c.role, value: MetricFormatter.missing, watts: 0)
        }
        guard next != components else { return }
        (components, needsDisplay) = (next, true)
    }
    static func litRanges(watts: [Double], count: Int) -> [(index: Int, range: Range<Int>)] {
        let sum = watts.reduce(0, +)
        guard sum.isFinite, sum > 0, case let lit = SegmentedBar.litCount(total: min(1, sum / 30), count: count), lit > 0 else { return [] }
        return SegmentedBar.ranges(fractions: watts.map { $0 / sum }, count: lit)
    }
    override func draw(_ dirtyRect: NSRect) {
        let content = popupContentRect, bar = NSRect(x: content.minX, y: 4, width: content.width, height: 12), fine = DS.chartStyle == .fineTicks
        let count = fine ? 44 : 34, radius: CGFloat = fine ? 1.2 : 0.8, ticks = SegmentedBar.tickFrames(in: bar, count: count, gap: fine ? 2.7 : 3.4).map { mirror($0, in: bar) }
        ticks.forEach { fillRounded($0, radius: radius, color: DS.Color.ink(0.10)) }
        for item in Self.litRanges(watts: components.map(\.watts), count: count) {
            let color = DS.Color.data(components[item.index].role)
            for i in item.range where i < ticks.count { fillRounded(ticks[i], radius: radius, color: color) }
        }
        let gap: CGFloat = 15, colW = max(0, (content.width - gap) / 2)
        for (i, c) in components.enumerated() {
            let x = content.minX + CGFloat(i % 2) * (colW + gap), y = 22 + CGFloat(i / 2) * 14
            drawDot(color: DS.Color.data(c.role), x: x, y: y + 4, container: content)
            drawPair(L10n.shared.text(c.title), c.value, in: NSRect(x: x + 13, y: y, width: max(0, colW - 13), height: 17), container: content)
        }
    }
}

/// The energy card's bottom battery row.
@MainActor
final class BatteryLeafView: FlippedLeafView {
    private(set) var battery: BatteryStatus?, showsUnavailable = false
    func update(_ battery: BatteryStatus?, present: Bool = false) {
        let nextUnavailable = battery == nil && present
        guard self.battery != battery || showsUnavailable != nextUnavailable else { return }
        (self.battery, showsUnavailable, needsDisplay) = (battery, nextUnavailable, true)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard battery != nil || showsUnavailable else { return }
        let content = popupContentRect, m = DS.Metrics.self
        drawHairline(x: content.minX, y: 0, width: content.width, height: 0.5)
        let row = NSRect(x: content.minX, y: 0.5 + m.powerBatteryRowGap, width: content.width, height: m.powerBatteryRowHeight - m.powerBatteryRowGap - 0.5)
        let glyph = NSRect(x: row.minX, y: row.midY - 4, width: m.batteryGlyphWidth, height: 8)
        Schematic.rounded(mirror(glyph, in: content), radius: 2.5, stroke: DS.Color.secondaryLabel)
        Schematic.fillRect(mirror(NSRect(x: glyph.maxX + 1, y: row.midY - 2, width: 1.5, height: 4), in: content), color: DS.Color.secondaryLabel)
        guard let battery else {
            return drawText(MetricFormatter.missing, in: NSRect(x: glyph.maxX + 4, y: row.minY, width: max(0, content.maxX - glyph.maxX - 4), height: row.height), container: content, font: DS.Font.blockLegendValue, color: DS.Color.secondaryLabel, verticallyCentered: true)
        }
        let innerW = Self.fillWidth(for: battery.percent), w = Self.finiteWatts(battery) ?? 0
        if innerW > 0 { fillRounded(mirror(NSRect(x: glyph.minX + 1.5, y: glyph.minY + 1.5, width: innerW, height: glyph.height - 3), in: content), radius: 1.5, color: DS.Color.data(.accent)) }
        let arrow = battery.state == .charging || (battery.state == .pluggedIn && w > 0.05) ? "↑" : (battery.state == .discharging || (battery.state == .pluggedIn && w < -0.05) ? "↓" : nil)
        if let arrow { drawText(arrow, in: NSRect(x: glyph.maxX + 4, y: row.minY, width: 10, height: row.height), container: content, font: DS.Font.body, color: DS.Color.data(.accent), verticallyCentered: true) }
        let textX = glyph.maxX + (arrow == nil ? 4 : 14), align = TextDraw.leadingAlignment(isRTL: isRTL)
        let text = [(Self.percentText(battery.percent), DS.Color.label), (" · ", DS.Color.tertiaryLabel), (Self.detail(battery), DS.Color.secondaryLabel)]
            .reduce(into: NSMutableAttributedString()) { $0.append(TextDraw.attributed($1.0, attributes: [.font: DS.Font.blockLegendValue, .foregroundColor: $1.1], alignment: align)) }
        let size = text.size()
        text.draw(with: mirror(NSRect(x: textX, y: row.midY - size.height / 2, width: max(0, content.maxX - textX), height: size.height), in: content), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }
    private static func finiteWatts(_ battery: BatteryStatus) -> Double? { battery.watts.flatMap { $0.isFinite ? $0 : nil } }
    static func fillWidth(for percent: Int?, glyphWidth: CGFloat = DS.Metrics.batteryGlyphWidth) -> CGFloat { percent.map { max(0, glyphWidth - 3) * unitClamp(CGFloat($0) / 100) } ?? 0 }
    static func percentText(_ percent: Int?) -> String { percent.map { "\($0)%" } ?? MetricFormatter.missing }
    static func rowText(_ battery: BatteryStatus) -> String { "\(percentText(battery.percent)) · \(detail(battery))" }
    static func watts(_ watts: Double) -> String { watts.isFinite ? "\(MetricFormatter.shared.string(value: abs(watts), format: .number(fractionDigits: 0))) W" : MetricFormatter.missing }
    static func detail(_ battery: BatteryStatus) -> String {
        let l10n = L10n.shared, time = BatteryStatus.timeText(battery.minutesRemaining), w = finiteWatts(battery)
        switch battery.state {
        case .charging, .discharging:
            let c = battery.state == .charging, head = w.map { l10n.text(c ? "battery.charging" : "battery.discharging", watts($0)) } ?? l10n.text(c ? "battery.charging.short" : "battery.discharging.short")
            return time.map { "\(head) · \(l10n.text(c ? "battery.time.toFull" : "battery.time.remaining", $0))" } ?? head
        case .charged: return l10n.text("battery.charged")
        case .pluggedIn: return w.flatMap { abs($0) > 0.05 ? l10n.text($0 > 0 ? "battery.pluggedIn.charging" : "battery.pluggedIn.discharging", watts($0)) : nil } ?? l10n.text("battery.pluggedIn")
        case .unknown: return w.map { l10n.text("battery.powerOnly", watts($0)) } ?? l10n.text("battery.unknown")
        }
    }
}

/// A single-line legend: earlier groups run leading-to-trailing, the last sits flush trailing.
@MainActor
final class LegendRowView: FlippedLeafView {
    private struct Group: Equatable { let label: String, value: String, role: ColorRole, labelW: CGFloat, valueW: CGFloat }
    private var groups: [Group] = []
    var entries: [(label: String, value: String, role: ColorRole)] { groups.map { ($0.label, $0.value, $0.role) } }

    func update(_ refs: [MetricRef], snapshot: AppSnapshot) {
        let raw = refs.map { ref -> (label: String, value: String, role: ColorRole) in
            let series = snapshot.reading(for: ref).primary, display = series?.display ?? BuiltinMetrics.display(for: ref.name) ?? MetricDisplay(title: .literal(ref.name.rawValue), format: .number(fractionDigits: 1), role: .primary)
            return (L10n.shared.text(display.shortTitle ?? display.title), ReadingText.value(for: series), display.role)
        }
        guard raw.count != groups.count || zip(raw, groups).contains(where: { $0.0.label != $0.1.label || $0.0.value != $0.1.value || $0.0.role != $0.1.role }) else { return }
        groups = raw.map { Group(label: $0.label, value: $0.value, role: $0.role, labelW: TextDraw.size($0.label, font: DS.Font.body).width, valueW: TextDraw.size($0.value, font: DS.Font.blockLegendValue).width) }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        zip(groups, groupFrames()).forEach { drawLegendEntry(dot: $1.dot, labelRect: $1.label, valueRect: $1.value, color: DS.Color.data($0.role), label: $0.label, value: $0.value, labelColor: DS.Color.secondaryLabel) }
    }
    func groupFrames() -> [(dot: NSRect, label: NSRect, value: NSRect)] {
        let content = popupContentRect, dot = DS.Metrics.legendDot, gap: CGFloat = 4
        guard !groups.isEmpty, content.width > 0 else { return [] }
        let count = groups.count, gaps = CGFloat(max(0, count - 1))
        let baseGap: CGFloat = count <= 2 ? 16 : 8
        let effectiveGap = gaps > 0 ? min(baseGap, content.width * 0.25 / gaps) : 0
        let colW = max(0, (content.width - effectiveGap * gaps) / CGFloat(count))
        return groups.enumerated().map { i, g in
            let x = content.minX + CGFloat(i) * (colW + effectiveGap)
            let valW = max(0, min(ceil(g.valueW), colW - dot - gap))
            let valX = x + colW - valW
            let labelX = x + dot + gap
            let labelW = max(0, valX - gap - labelX)
            return (mirror(NSRect(x: x, y: 6, width: dot, height: dot)),
                    mirror(NSRect(x: labelX, y: 2, width: labelW, height: 17)),
                    mirror(NSRect(x: valX, y: 2, width: valW, height: 17)))
        }
    }
}

/// One row per mounted volume: capacity ring, name, available space and read/write dots.
@MainActor
final class VolumeListLeafView: FlippedLeafView {
    private struct Row: Equatable { let mount: String, name: String, used: Double?, available: String, activity: VolumeActivity? }
    private var rows: [Row] = []
    var rowNames: [String] { rows.map(\.name) }
    var rowActivities: [VolumeActivity?] { rows.map(\.activity) }

    static func activityDotX(leading: CGFloat = DS.Metrics.popupInset, width: CGFloat? = nil, reservesTrailingClearance: Bool) -> CGFloat {
        let contentW = width.map { max(0, $0 - leading * 2) } ?? DS.Metrics.blockContentWidth
        return max(leading, leading + contentW - DS.Metrics.activityDot - (reservesTrailingClearance ? DS.Metrics.popupRemoveBadgeSize + DS.Metrics.popupRemoveBadgeInset : 0))
    }
    func update(_ leaf: VolumeListLeaf, snapshot: AppSnapshot, settings: ModulePanelSettings? = nil) {
        var order: [String] = [], info: [String: (name: String, used: Double?, free: String?)] = [:]
        for series in snapshot.reading(for: [leaf.utilization, leaf.available]).series {
            guard let volume = series.key.attributes["volume"] else { continue }
            let mount = series.key.attributes["mount"] ?? volume
            if info[mount] == nil { order.append(mount) }
            var entry = info[mount] ?? (volume, nil, nil)
            if let value = availableValue(series) {
                if series.key.metric.name == BuiltinMetrics.diskVolumeUtilization.name { entry.used = unitClamp(value) }
                else if series.key.metric.name == BuiltinMetrics.diskVolumeAvailable.name { entry.free = MetricFormatter.shared.string(value: value, format: .bytes) }
            }
            info[mount] = entry
        }
        let next = CatalogFilter.apply(order, order: settings?.volumeOrder ?? [], hidden: settings?.hiddenVolumes ?? [], id: \.self).compactMap { m in
            info[m].map { Row(mount: m, name: $0.name, used: $0.used, available: $0.free.map { L10n.shared.text("panel.disk.available", $0) } ?? MetricFormatter.missing, activity: snapshot.liveVolumeActivity[m]) }
        }
        guard next != rows else { return }
        (rows, needsDisplay) = (next, true)
    }
    override func draw(_ dirtyRect: NSRect) {
        let leading = DS.Metrics.popupInset, textX = leading + DS.Metrics.diskRing + 6
        let activityX = Self.activityDotX(leading: leading, width: bounds.width, reservesTrailingClearance: reservesTrailingClearance), textW = max(0, activityX - 6 - textX)
        for (index, row) in rows.prefix(2).enumerated() {
            let top = 8 + CGFloat(index) * 34
            drawVolumeRow(ring: NSRect(x: leading, y: top + 4, width: DS.Metrics.diskRing, height: DS.Metrics.diskRing), ringInset: 1, fraction: row.used, name: row.name, detail: row.available, textX: textX, textWidth: textW, titleY: top, detailY: top + 15, activity: row.activity, activityX: activityX, dotY: (top + 6, top + 18))
        }
    }
}

/// The network card's two large readings over one shared mirrored bar pair.
@MainActor
final class BandwidthLeafView: FlippedLeafView {
    private(set) var upload = MetricFormatter.missing, download = MetricFormatter.missing, up: [ChartPoint] = [], down: [ChartPoint] = []
    func update(_ leaf: BandwidthLeaf, snapshot: AppSnapshot) {
        let tx = snapshot.reading(for: leaf.transmit).primary, rx = snapshot.reading(for: leaf.receive).primary
        let plotted: (ChartSeries?) -> [ChartPoint] = { $0.flatMap { availableValue($0) != nil ? $0.points.filter(\.value.isFinite) : nil } ?? [] }
        let nextUpload = ReadingText.value(for: tx), nextDownload = ReadingText.value(for: rx)
        let nextUp = plotted(tx), nextDown = plotted(rx)
        guard nextUpload != upload || nextDownload != download || nextUp != up || nextDown != down else { return }
        (upload, download, up, down, needsDisplay) = (nextUpload, nextDownload, nextUp, nextDown, true)
    }
    override func draw(_ dirtyRect: NSRect) {
        let content = popupContentRect, bars = NSRect(x: content.minX, y: 46, width: content.width, height: 46)
        drawMirroredActivity(left: (upload, L10n.shared.text("metric.network.transmit"), .secondary), right: (download, L10n.shared.text("metric.network.receive"), .primary), in: content, headerY: 6, valueHeight: 22, labelOffset: (24, 19), dotSize: DS.Metrics.legendDot, barsRect: bars, up: up, down: down, columns: max(1, Int(bars.width / DS.Metrics.barPitch)), rule: .dashed)
    }
}
