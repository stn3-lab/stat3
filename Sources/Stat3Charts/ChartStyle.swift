import AppKit
import Stat3Model

extension NSRect {
    var isFiniteBounds: Bool { minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }
    var isDrawable: Bool { isFiniteBounds && size.width > 0 && size.height > 0 }
}

extension NSBezierPath {
    @MainActor
    func stroke(color: NSColor, width: CGFloat, cap: LineCapStyle? = nil, join: LineJoinStyle? = nil) {
        lineWidth = width
        if let cap { lineCapStyle = cap }
        if let join { lineJoinStyle = join }
        color.setStroke()
        stroke()
    }
}

/// How every instrument draws its marks: `fineTicks` (thin) or `pixelMatrix` (block).
public enum ChartStyle: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case fineTicks, pixelMatrix

    public static let titleKeyPrefix = "settings.chartStyle"

    private func dialMetrics(diameter: CGFloat) -> (count: Int, width: CGFloat) {
        let fine = self == .fineTicks
        return switch diameter {
        case 60...: (fine ? 36 : 24, fine ? 1.9 : 3.4)
        case 28..<60: (fine ? 22 : 16, fine ? 1.7 : 2.9)
        case 16..<28: (fine ? 18 : 14, fine ? 1.4 : 2.2)
        default: (0, fine ? 1.4 : 2.2)
        }
    }
    /// Ticks on a dial's 270° groove. Zero below 16pt means "fall back to the continuous arc".
    public func tickCount(diameter: CGFloat) -> Int { dialMetrics(diameter: diameter).count }
    /// Radial stroke width of one tick.
    public func tickWidth(diameter: CGFloat) -> CGFloat { dialMetrics(diameter: diameter).width }
    /// Inward reach of one tick from the groove, capped to keep centre typography clear.
    public func tickLength(diameter: CGFloat) -> CGFloat {
        let (ratio, cap): (CGFloat, CGFloat) = self == .fineTicks ? (0.10, 12) : (0.12, 14)
        return max(3, min(cap, diameter * ratio))
    }
}

/// Colours and mark language one chart draws with; `.default` resolves live design-system tokens.
@MainActor
public struct ChartAppearance {
    public var style: ChartStyle, theme: ColorTheme
    public var label, secondaryLabel, tertiaryLabel, axisLabel, mutedLabel: NSColor
    public var popupRule, ringTrack: NSColor

    public init(style: ChartStyle, theme: ColorTheme, label: NSColor, secondaryLabel: NSColor, tertiaryLabel: NSColor,
                axisLabel: NSColor, mutedLabel: NSColor, popupRule: NSColor, ringTrack: NSColor) {
        (self.style, self.theme, self.label, self.secondaryLabel, self.tertiaryLabel) = (style, theme, label, secondaryLabel, tertiaryLabel)
        (self.axisLabel, self.mutedLabel, self.popupRule, self.ringTrack) = (axisLabel, mutedLabel, popupRule, ringTrack)
    }

    public static var `default`: ChartAppearance {
        ChartAppearance(style: DS.chartStyle, theme: DS.theme, label: DS.Color.label, secondaryLabel: DS.Color.secondaryLabel,
                        tertiaryLabel: DS.Color.tertiaryLabel, axisLabel: DS.Color.axisLabel, mutedLabel: DS.Color.mutedLabel,
                        popupRule: DS.Color.popupRule, ringTrack: DS.Color.ringTrack)
    }

    public func data(_ role: ColorRole) -> NSColor { theme.color(for: role) }
}

/// Pure tick geometry for one 270° dial.
public struct DialTicks: Sendable {
    public let count: Int
    public init(count: Int) { self.count = max(2, count) }

    private func offset(at index: Int) -> CGFloat { RingGeometry.openBottomStart + RingGeometry.openBottomSweep * CGFloat(index) / CGFloat(count - 1) }
    /// Clockwise offsets from 12 o'clock: 225° (7:30) through 360° (12:00) to 495° (4:30).
    public var offsets: [CGFloat] { (0..<count).map(offset(at:)) }
    /// One tick's point in host coordinates (matching `RingGeometry.arc` orientation).
    public func point(index: Int, center: NSPoint, radius: CGFloat, isFlipped: Bool) -> NSPoint {
        let radians = RingGeometry.arc(offset: offset(at: index), sweep: 0, isFlipped: isFlipped).start * .pi / 180
        return NSPoint(x: center.x + cos(radians) * radius, y: center.y + sin(radians) * radius)
    }
    public func ranges(fractions: [Double]) -> [(index: Int, range: Range<Int>)] { SegmentedBar.ranges(fractions: fractions, count: count) }
}

/// Shared 270° instrument dial renderer.
public enum DialDraw {
    private static func arcWidth(diameter: CGFloat) -> CGFloat { max(1.4, diameter * 0.16) }
    private static func ringRadius(diameter: CGFloat, strokeWidth: CGFloat) -> CGFloat { max(0, diameter / 2 - strokeWidth / 2) }

    /// Inner radius of the dial's radial ticks (or continuous arc below 16pt).
    public static func innerRadius(diameter: CGFloat, style: ChartStyle) -> CGFloat {
        guard diameter.isFinite, diameter > 0 else { return 0 }
        guard style.tickCount(diameter: diameter) > 0 else { return max(0, diameter / 2 - arcWidth(diameter: diameter)) }
        let radius = ringRadius(diameter: diameter, strokeWidth: style.tickWidth(diameter: diameter))
        return max(0, radius - min(style.tickLength(diameter: diameter), radius * 0.45))
    }

    @MainActor
    public static func draw(center: NSPoint, diameter: CGFloat, fractions: [(fraction: Double, color: NSColor)],
                            trackColor: NSColor, isFlipped: Bool, appearance: ChartAppearance = .default) {
        guard center.x.isFinite, center.y.isFinite, diameter.isFinite, diameter > 0 else { return }
        let style = appearance.style, count = style.tickCount(diameter: diameter)
        let width = count == 0 ? arcWidth(diameter: diameter) : style.tickWidth(diameter: diameter), radius = ringRadius(diameter: diameter, strokeWidth: width)
        if count == 0 {
            RingGeometry.track(center: center, radius: radius, isFlipped: isFlipped).stroke(color: trackColor, width: width, cap: RingGeometry.capStyle)
            for item in RingGeometry.segmentSweeps(for: fractions.map(\.fraction)) {
                let arc = NSBezierPath()
                RingGeometry.appendArc(to: arc, center: center, radius: radius, offset: item.offset, sweep: item.sweep, isFlipped: isFlipped)
                arc.stroke(color: fractions[item.index].color, width: width, cap: RingGeometry.capStyle)
            }
            return
        }
        let inner = innerRadius(diameter: diameter, style: style), ticks = DialTicks(count: count), cap: NSBezierPath.LineCapStyle = style == .fineTicks ? .round : .butt
        func strokeTicks(_ range: Range<Int>, color: NSColor) {
            guard !range.isEmpty else { return }
            let path = NSBezierPath()
            for index in range {
                path.move(to: ticks.point(index: index, center: center, radius: radius, isFlipped: isFlipped))
                path.line(to: ticks.point(index: index, center: center, radius: inner, isFlipped: isFlipped))
            }
            path.stroke(color: color, width: width, cap: cap)
        }
        strokeTicks(0..<count, color: trackColor)
        for item in ticks.ranges(fractions: fractions.map(\.fraction)) { strokeTicks(item.range, color: fractions[item.index].color) }
    }
}

/// Column fill shared by every bar surface, anchored at the column's baseline.
public enum BarFill {
    public enum Direction: Sendable {
        case up, down
        func decreasesY(isFlipped: Bool) -> Bool { (self == .up) == isFlipped }
    }
    public static let blockHeight: CGFloat = 3, blockGap: CGFloat = 1.25, maxPixelBlocks = 4_096

    /// Brick rectangles for a pixel-matrix column anchored at `baseline`.
    public static func pixelBlocks(filled: NSRect, baseline: CGFloat, direction: Direction = .up, isFlipped: Bool) -> [NSRect] {
        guard filled.isDrawable, baseline.isFinite else { return [] }
        let pitch = blockHeight + blockGap, decreasesY = direction.decreasesY(isFlipped: isFlipped), rawSteps = ceil(filled.height / pitch)
        guard rawSteps.isFinite, rawSteps <= CGFloat(maxPixelBlocks) else { return [] }
        var result: [NSRect] = []
        for step in 0...(Int(rawSteps) + 2) where result.count < maxPixelBlocks {
            let originY = decreasesY ? baseline - CGFloat(step) * pitch - blockHeight : baseline + CGFloat(step) * pitch
            if decreasesY ? (originY + blockHeight <= filled.minY) : (originY >= filled.maxY) { break }
            let clipped = NSRect(x: filled.minX, y: originY, width: filled.width, height: blockHeight).intersection(filled)
            if !clipped.isNull, clipped.height > 0.05 { result.append(clipped) }
        }
        return result
    }

    private static func appendRoundedRect(_ rect: NSRect, radius: CGFloat, to path: CGMutablePath) {
        let r = min(radius, rect.width / 2, rect.height / 2)
        if r > 0 { path.addRoundedRect(in: rect, cornerWidth: r, cornerHeight: r) }
        else { path.addRect(rect) }
    }

    static func append(
        to path: CGMutablePath, filled: NSRect, baseline: CGFloat, direction: Direction = .up,
        isFlipped: Bool, style: ChartStyle
    ) {
        guard filled.isDrawable, baseline.isFinite else { return }
        if style == .fineTicks {
            appendRoundedRect(filled, radius: 1.2, to: path)
            return
        }
        for rect in pixelBlocks(filled: filled, baseline: baseline, direction: direction, isFlipped: isFlipped) {
            appendRoundedRect(rect, radius: 0.7, to: path)
        }
    }

    @MainActor
    static func fillPath(_ path: CGMutablePath, color: NSColor) {
        guard !path.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        color.setFill()
        ctx.addPath(path)
        ctx.fillPath()
    }

    @MainActor
    public static func draw(_ filled: NSRect, color: NSColor, baseline: CGFloat, direction: Direction = .up,
                            isFlipped: Bool, appearance: ChartAppearance = .default) {
        guard filled.isDrawable, baseline.isFinite else { return }
        let path = CGMutablePath()
        append(to: path, filled: filled, baseline: baseline, direction: direction, isFlipped: isFlipped, style: appearance.style)
        fillPath(path, color: color)
    }
}

/// Shared stacked and mirrored bar-plot renderers.
public enum BarPlotDraw {
    public enum CenterRule: Sendable { case solid(thickness: CGFloat = 0.5), dashed }
    public enum ColumnAnchor: Sendable { case center, edge }
    public enum AreaFill { case solid(NSColor), verticalGradient(top: NSColor, bottom: NSColor) }

    @MainActor
    private static func forEachColumn(layout: BarColumns, in rect: NSRect, barWidthRatio: CGFloat, _ body: (Int, CGFloat, CGFloat) -> Void) {
        guard layout.columns > 0, rect.isDrawable else { return }
        let pitch = rect.width / CGFloat(layout.columns), barWidth = min(pitch, max(1, pitch * barWidthRatio))
        for column in 0..<layout.columns { body(column, rect.minX + CGFloat(column) * pitch + (pitch - barWidth) / 2, barWidth) }
    }
    private static func appendBar(to path: CGMutablePath, x: CGFloat, width: CGFloat, baseline: CGFloat, height: CGFloat,
                                  direction: BarFill.Direction = .up, isFlipped: Bool, style: ChartStyle) {
        let goesUp = direction.decreasesY(isFlipped: isFlipped)
        BarFill.append(to: path, filled: NSRect(x: x, y: goesUp ? baseline - height : baseline, width: width, height: height),
                       baseline: baseline, direction: direction, isFlipped: isFlipped, style: style)
    }
    private static func appendCap(to path: CGMutablePath, x: CGFloat, width: CGFloat, in rect: NSRect, atTop: Bool) {
        path.addRect(NSRect(x: x, y: atTop ? rect.minY : rect.maxY - BarCap.thickness, width: width, height: BarCap.thickness))
    }

    @MainActor
    public static func drawMirrored(
        layout: BarColumns, in rect: NSRect, upScale: Double, downScale: Double,
        upColor: NSColor, downColor: NSColor, rule: CenterRule = .solid(),
        barWidthRatio: CGFloat = DS.Metrics.barWidthRatio, isFlipped: Bool = true, appearance: ChartAppearance = .default
    ) {
        guard layout.columns > 0, rect.isDrawable, rect.size.height > 1 else { return }
        let middle = rect.midY, lowerOffset: CGFloat
        switch rule {
        case .solid(let thickness):
            appearance.popupRule.setFill()
            NSRect(x: rect.minX, y: isFlipped ? middle : middle - thickness / 2, width: rect.width, height: thickness).fill()
            lowerOffset = isFlipped ? thickness : thickness / 2
        case .dashed:
            let line = makePath([NSPoint(x: rect.minX, y: middle), NSPoint(x: rect.maxX, y: middle)])
            line.setLineDash([2, 3], count: 2, phase: 0)
            line.stroke(color: appearance.popupRule, width: 1)
            lowerOffset = 0
        }

        let half = max(0, (rect.height - (isFlipped ? 1 : max(1, lowerOffset * 2))) / 2)
        let paths = [CGMutablePath(), CGMutablePath()]
        let arms: [(Int, Double, NSColor, BarFill.Direction)] = [(0, upScale, upColor, .up), (1, downScale, downColor, .down)]
        forEachColumn(layout: layout, in: rect, barWidthRatio: barWidthRatio) { column, x, barWidth in
            guard layout.isFilled(column) else { return }
            for (seriesIndex, scale, _, direction) in arms {
                guard let raw = layout.value(seriesIndex, at: column), raw.isFinite else { continue }
                let value = max(0, raw), up = direction == .up
                let base = isFlipped ? (up ? middle : middle + lowerOffset) : (up ? middle + lowerOffset : middle - lowerOffset)
                appendBar(to: paths[seriesIndex], x: x, width: barWidth, baseline: base, height: BarCap.bodyHeight(span: half, value: value, scale: scale),
                          direction: direction, isFlipped: isFlipped, style: appearance.style)
                if BarCap.isClipped(value: value, scale: scale) { appendCap(to: paths[seriesIndex], x: x, width: barWidth, in: rect, atTop: up == isFlipped) }
            }
        }
        BarFill.fillPath(paths[0], color: upColor)
        BarFill.fillPath(paths[1], color: downColor)
    }

    /// Draws one or more stacked series bottom-to-top; columns missing any series stay empty.
    @MainActor
    public static func drawStacked(
        layout: BarColumns, series: [(index: Int, color: NSColor)], scale: Double, in rect: NSRect,
        barWidthRatio: CGFloat = DS.Metrics.barWidthRatio, isFlipped: Bool = true, appearance: ChartAppearance = .default
    ) {
        guard !series.isEmpty, scale.isFinite, scale > 0 else { return }
        let safeScale = max(0.0001, scale)
        let paths = (0..<series.count).map { _ in CGMutablePath() }
        forEachColumn(layout: layout, in: rect, barWidthRatio: barWidthRatio) { column, x, barWidth in
            let values = series.compactMap { layout.value($0.index, at: column) }.filter(\.isFinite).map { max(0, $0) }
            guard values.count == series.count else { return }
            let total = values.reduce(0, +), clipped = !total.isFinite || BarCap.isClipped(value: total, scale: safeScale)
            let room = clipped ? max(0, rect.height - BarCap.inset) : rect.height
            var heights = values.map { room * BarCap.clampedFraction(value: $0, scale: safeScale) }
            let sum = heights.reduce(0, +)
            if sum > room, sum.isFinite { heights = heights.map { $0 * room / sum } }

            var cursor = isFlipped ? rect.maxY : rect.minY, capOffset = series.count - 1
            for (offset, height) in heights.enumerated() where height.isFinite && height > 0 {
                appendBar(to: paths[offset], x: x, width: barWidth, baseline: cursor, height: height, isFlipped: isFlipped, style: appearance.style)
                cursor += isFlipped ? -height : height
                capOffset = offset
            }
            if clipped { appendCap(to: paths[capOffset], x: x, width: barWidth, in: rect, atTop: isFlipped) }
        }
        for (offset, entry) in series.enumerated() { BarFill.fillPath(paths[offset], color: entry.color) }
    }

    public static func columnX(_ column: Int, columns: Int, in rect: NSRect, anchor: ColumnAnchor) -> CGFloat {
        switch anchor {
        case .center: rect.minX + (CGFloat(column) + 0.5) * (rect.width / CGFloat(max(1, columns)))
        case .edge: columns > 1 ? rect.minX + CGFloat(column) * (rect.width / CGFloat(columns - 1)) : rect.minX
        }
    }

    /// Contiguous point runs for one series; gaps in `layout` or `nil` mapped values split runs rather than bridging.
    public static func runPoints(
        layout: BarColumns, series: Int, in rect: NSRect, anchor: ColumnAnchor = .center, yForValue: (Double) -> CGFloat?
    ) -> [[NSPoint]] {
        guard layout.columns > 0, rect.isDrawable else { return [] }
        var result: [[NSPoint]] = [], current: [NSPoint] = []
        func flush() {
            if current.count >= 2 { result.append(current) }
            current.removeAll(keepingCapacity: true)
        }
        for run in layout.runs(series: series) where run.count >= 2 {
            for column in run {
                if let value = layout.value(series, at: column), let y = yForValue(value), y.isFinite {
                    current.append(NSPoint(x: columnX(column, columns: layout.columns, in: rect, anchor: anchor), y: y))
                } else {
                    flush()
                }
            }
            flush()
        }
        return result
    }

    @MainActor
    private static func makePath(_ points: [NSPoint], closed: Bool = false) -> NSBezierPath {
        let path = NSBezierPath()
        guard let first = points.first else { return path }
        path.move(to: first)
        points.dropFirst().forEach(path.line(to:))
        if closed { path.close() }
        return path
    }
    @MainActor
    private static func fillClosedPath(_ points: [NSPoint], fill: AreaFill) {
        let area = makePath(points, closed: true)
        switch fill {
        case .solid(let color):
            color.setFill()
            area.fill()
        case .verticalGradient(let top, let bottom): NSGradient(starting: top, ending: bottom)?.draw(in: area, angle: -90)
        }
    }
    @MainActor
    public static func drawLine(layout: BarColumns, series: Int, in rect: NSRect, color: NSColor, lineWidth: CGFloat = 1.2,
                                lineJoin: NSBezierPath.LineJoinStyle = .round, anchor: ColumnAnchor = .edge, yForValue: (Double) -> CGFloat?) {
        for points in runPoints(layout: layout, series: series, in: rect, anchor: anchor, yForValue: yForValue) {
            makePath(points).stroke(color: color, width: lineWidth, join: lineJoin)
        }
    }
    /// Linearly normalizes `value` within `range` into `0...1` (0.5 when flat), falling back to
    /// half-scaled arithmetic when `hi - lo` overflows `Double`.
    public static func normalizedFraction(for value: Double, in range: ClosedRange<Double>) -> Double? {
        guard value.isFinite, range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
        let (lo, hi) = (range.lowerBound, range.upperBound)
        guard hi > lo else { return 0.5 }
        if value <= lo { return 0 }
        if value >= hi { return 1 }
        let span = hi - lo, fraction = span.isFinite ? (value - lo) / span : (value / 2 - lo / 2) / (hi / 2 - lo / 2)
        return fraction.isFinite ? min(1, max(0, fraction)) : nil
    }
    /// Draws one series normalized linearly into `rect`'s vertical span (or centred if flat).
    @MainActor
    public static func drawNormalizedLine(layout: BarColumns, series: Int, in rect: NSRect, color: NSColor, range: ClosedRange<Double>? = nil,
                                          lineWidth: CGFloat = 1.2, lineJoin: NSBezierPath.LineJoinStyle = .round, anchor: ColumnAnchor = .edge) {
        guard rect.isDrawable, rect.size.width > 1, rect.size.height > 1 else { return }
        let filled = range == nil ? (0..<layout.columns).compactMap { layout.value(series, at: $0) }.filter(\.isFinite) : []
        guard let boundsRange = range ?? filled.min().flatMap({ lo in filled.max().map { lo...$0 } }) else { return }
        drawLine(layout: layout, series: series, in: rect, color: color, lineWidth: lineWidth, lineJoin: lineJoin, anchor: anchor) { value in
            Self.normalizedFraction(for: value, in: boundsRange).map { rect.minY + CGFloat($0) * rect.height }
        }
    }
    @MainActor
    public static func drawArea(layout: BarColumns, series: Int, in rect: NSRect, baseline: CGFloat, fill: AreaFill, strokeColor: NSColor? = nil,
                                lineWidth: CGFloat = 1, lineJoin: NSBezierPath.LineJoinStyle = .miter, anchor: ColumnAnchor = .center, yForValue: (Double) -> CGFloat?) {
        for points in runPoints(layout: layout, series: series, in: rect, anchor: anchor, yForValue: yForValue) {
            fillClosedPath([NSPoint(x: points[0].x, y: baseline)] + points + [NSPoint(x: points[points.count - 1].x, y: baseline)], fill: fill)
            if let strokeColor { makePath(points).stroke(color: strokeColor, width: lineWidth, join: lineJoin) }
        }
    }
    @MainActor
    public static func drawStackedArea(layout: BarColumns, in rect: NSRect, layers: [(color: NSColor, normalize: (Double) -> CGFloat?)]) {
        guard layout.columns > 0, !layers.isEmpty, rect.isDrawable else { return }
        func point(_ column: Int, _ fraction: Double) -> NSPoint {
            NSPoint(x: columnX(column, columns: layout.columns, in: rect, anchor: .center), y: rect.minY + rect.height * CGFloat(fraction))
        }
        for run in layout.commonRuns() where run.count >= 2 {
            var lower = [Double](repeating: 0, count: layout.columns)
            for (index, layer) in layers.enumerated() {
                var upper = lower
                for column in run {
                    if let value = layout.value(index, at: column), value.isFinite,
                       let ratio = layer.normalize(value), ratio.isFinite, ratio > 0 {
                        upper[column] = min(1, lower[column] + Double(ratio))
                    }
                }
                fillClosedPath(run.map { point($0, lower[$0]) } + run.reversed().map { point($0, upper[$0]) }, fill: .solid(layer.color))
                lower = upper
            }
        }
    }
}

/// Pure geometry for segmented tick bars (and shared tick-range clamping for `DialTicks`).
public enum SegmentedBar {
    static func cellPitch(span: CGFloat, count: Int, gap: CGFloat) -> CGFloat? {
        guard count > 0, span.isFinite, span > 0, gap.isFinite, gap >= 0 else { return nil }
        let pitch = (span + gap) / CGFloat(count)
        return pitch.isFinite && pitch > 0 ? pitch : nil
    }

    private static func tickIndex(for fraction: Double, count: Int) -> Int {
        guard count > 0, fraction.isFinite, fraction > 0 else { return 0 }
        if fraction >= 1 { return count }
        let scaled = (fraction * Double(count)).rounded()
        return scaled.isFinite && scaled < Double(count) ? min(count, max(0, Int(scaled))) : count
    }

    public static func tickFrames(in rect: NSRect, count: Int, gap: CGFloat, widthRatio: CGFloat = 1) -> [NSRect] {
        guard rect.isFiniteBounds, rect.size.height >= 0, widthRatio.isFinite, widthRatio > 0,
              let pitch = cellPitch(span: rect.width, count: count, gap: gap) else { return [] }
        let width = max(1, (pitch - gap) * widthRatio)
        guard width.isFinite else { return [] }
        return (0..<count).map { index in
            let x = rect.minX + CGFloat(index) * pitch
            return NSRect(x: x, y: rect.minY, width: max(0, min(width, rect.maxX - x)), height: rect.height)
        }
    }

    /// Lit tick count for a 0…1 total; zero lights nothing.
    public static func litCount(total: Double, count: Int) -> Int {
        let clamped = min(1, max(0, total))
        return clamped > 0 && count > 0 ? tickIndex(for: clamped, count: count) : 0
    }
    /// Sequential clamped `(index, start, piece)` spans inside `0...1` shared by bars and dials.
    static func clampedSpans(for fractions: [Double]) -> [(index: Int, start: Double, piece: Double)] {
        var consumed = 0.0, result: [(index: Int, start: Double, piece: Double)] = []
        for (index, fraction) in fractions.enumerated() where consumed < 1 {
            let piece = min(max(0, fraction), max(0, 1 - consumed))
            result.append((index, consumed, piece))
            consumed += piece
        }
        return result
    }
    /// Each segment's lit tick range, clamped to `0..<count`.
    public static func ranges(fractions: [Double], count: Int) -> [(index: Int, range: Range<Int>)] {
        guard count > 0 else { return [] }
        return clampedSpans(for: fractions).compactMap { item in
            let start = tickIndex(for: item.start, count: count)
            let end = tickIndex(for: item.start + item.piece, count: count)
            return end > start ? (item.index, start..<end) : nil
        }
    }
}

/// One core bar and its label frame in the CPU panel's single-row core meter.
public struct CoreBar: Equatable, Sendable {
    public let index: Int, bar: NSRect, label: NSRect, cluster: String?
    public init(index: Int, bar: NSRect, label: NSRect, cluster: String?) {
        (self.index, self.bar, self.label, self.cluster) = (index, bar, label, cluster)
    }
}

/// Layout of the CPU panel's single-row core meter (efficiency, unclustered, then performance).
public enum CoreBarLayout {
    public static let maxLabelledCores = 12

    public static func segmentRects(in rect: NSRect, style: ChartStyle) -> [NSRect] {
        guard rect.isDrawable else { return [] }
        let (count, gap): (Int, CGFloat) = style == .fineTicks ? (12, 1.5) : (8, 1.2)
        guard let pitch = SegmentedBar.cellPitch(span: rect.height, count: count, gap: gap) else { return [] }
        let segment = max(1, pitch - gap)
        return (0..<count).map { index in
            NSRect(x: rect.minX, y: rect.maxY - CGFloat(index + 1) * pitch + gap / 2, width: rect.width, height: segment)
        }
    }
    public static func label(index: Int, cluster: CoreCluster?, ordinal: Int, total: Int) -> String {
        if let cluster, total <= maxLabelledCores { "\(cluster.rawValue)\(ordinal)" } else { String(index + 1) }
    }
    public static func order(_ clusters: [CoreCluster?]) -> [Int] {
        let rank: (CoreCluster?) -> Int = { $0 == .efficiency ? 0 : ($0 == nil ? 1 : 2) }
        return clusters.indices.sorted { (rank(clusters[$0]), $0) < (rank(clusters[$1]), $1) }
    }

    public static func bars(
        in content: NSRect, clusters: [CoreCluster?], height: CGFloat = DS.Metrics.coreBarHeight,
        gap: CGFloat = DS.Metrics.coreBarGap, clusterGap: CGFloat = DS.Metrics.coreClusterGap
    ) -> [CoreBar] {
        guard !clusters.isEmpty, content.isFiniteBounds, content.size.width > 0,
              height.isFinite, gap.isFinite, clusterGap.isFinite, gap >= 0, clusterGap >= 0 else { return [] }
        let order = order(clusters), clustersPresent = Set(clusters.compactMap { $0 }).count > 1
        let channelCount = CGFloat(clustersPresent ? order.indices.dropFirst().filter { clusters[order[$0]] != clusters[order[$0 - 1]] }.count : 0)
        let count = CGFloat(order.count), regularGaps = CGFloat(max(0, order.count - 1)) - channelCount
        let nominalGaps = regularGaps * gap + channelCount * clusterGap, nominalMinTotal = count * 6 + nominalGaps
        guard nominalGaps.isFinite, nominalMinTotal.isFinite else { return [] }
        let scale = min(1, content.width / max(nominalMinTotal, 1))
        let (barGap, groupGap) = (gap * scale, clusterGap * scale), gaps = regularGaps * barGap + channelCount * groupGap
        var width = max(0, min(22, (content.width - gaps) / count))
        guard gaps.isFinite, gaps < content.width, width > 0 else { return [] }
        let startX = content.minX + max(0, (content.width - (width * count + gaps)) / 2)
        func rightEdge(_ barWidth: CGFloat) -> CGFloat { startX + CGFloat(order.count - 1) * barWidth + gaps + barWidth }
        for _ in 0..<8 where width > 0 && rightEdge(width) > content.maxX { width = width.nextDown }
        guard width > 0, rightEdge(width) <= content.maxX else { return [] }
        var regularIndex = 0, channelIndex = 0, previous: CoreCluster?
        return order.enumerated().map { column, index in
            let cluster = clusters[index]
            if column > 0 { if cluster != previous && clustersPresent { channelIndex += 1 } else { regularIndex += 1 } }
            let x = startX + CGFloat(column) * width + CGFloat(regularIndex) * barGap + CGFloat(channelIndex) * groupGap
            let bar = NSRect(x: x, y: content.minY, width: width, height: height)
            previous = cluster
            return CoreBar(index: index, bar: bar,
                           label: NSRect(x: bar.minX, y: bar.maxY + 1, width: bar.width, height: DS.Metrics.coreBarLabelHeight),
                           cluster: cluster?.rawValue)
        }
    }
}
