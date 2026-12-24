import AppKit
import Stat3Model

/// Shared text measurement and drawing helpers backed by cached paragraph styles.
@MainActor
public enum TextDraw {
    public enum HorizontalEdge: Sendable { case leading, trailing, center }

    private static let paragraphs: [NSTextAlignment: NSParagraphStyle] = Dictionary(uniqueKeysWithValues: [NSTextAlignment.left, .center, .right].map { ($0, makeParagraph($0)) })
    private static func makeParagraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        (style.alignment, style.lineBreakMode) = (alignment, .byTruncatingTail)
        return style
    }

    public static func paragraph(alignment: NSTextAlignment) -> NSParagraphStyle { paragraphs[alignment] ?? makeParagraph(alignment) }
    public static func size(_ string: String, font: NSFont) -> NSSize { (string as NSString).size(withAttributes: [.font: font]) }
    public static func width(_ string: String, font: NSFont) -> CGFloat { ceil(size(string, font: font).width) }
    public static func leadingAlignment(isRTL: Bool) -> NSTextAlignment { isRTL ? .right : .left }
    public static func trailingAlignment(isRTL: Bool) -> NSTextAlignment { isRTL ? .left : .right }
    /// Mirrors `rect` horizontally inside `container` when `isRTL` is true.
    public static func flipRect(_ rect: NSRect, in container: NSRect, isRTL: Bool) -> NSRect {
        isRTL ? NSRect(x: container.minX + container.maxX - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }
    public static func attributed(_ string: String, attributes: [NSAttributedString.Key: Any], alignment: NSTextAlignment = .left) -> NSAttributedString {
        var merged = attributes
        merged[.paragraphStyle] = paragraph(alignment: alignment)
        return NSAttributedString(string: string, attributes: merged)
    }
    public static func draw(_ string: String, in rect: NSRect, attributes: [NSAttributedString.Key: Any], alignment: NSTextAlignment = .left) {
        attributed(string, attributes: attributes, alignment: alignment).draw(in: rect)
    }
    public static func draw(_ string: String, in rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left, verticallyCentered: Bool = false) {
        let target = verticallyCentered ? {
            let height = ceil(size(string, font: font).height)
            return NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        }() : rect
        draw(string, in: target, attributes: [.font: font, .foregroundColor: color], alignment: alignment)
    }
    public static func draw(_ string: String, in rect: NSRect, mirroredIn container: NSRect, isRTL: Bool, font: NSFont, color: NSColor, edge: HorizontalEdge = .leading, verticallyCentered: Bool = false) {
        let alignment: NSTextAlignment = edge == .center ? .center : (edge == .leading ? leadingAlignment(isRTL: isRTL) : trailingAlignment(isRTL: isRTL))
        draw(string, in: flipRect(rect, in: container, isRTL: isRTL), font: font, color: color, alignment: alignment, verticallyCentered: verticallyCentered)
    }
}

/// One rule for every circular gauge: a 270° arc that opens at 6 o'clock and sweeps clockwise from
/// 7:30 through 12:00 to 4:30, in both flipped and unflipped hosts.
public enum RingGeometry {
    public static let openBottomStart: CGFloat = 225, openBottomSweep: CGFloat = 270, capStyle: NSBezierPath.LineCapStyle = .round

    public static func arc(offset: CGFloat, sweep: CGFloat, isFlipped: Bool) -> (start: CGFloat, end: CGFloat, clockwise: Bool) {
        let start = isFlipped ? (-90 + offset) : (90 - offset)
        return (start, isFlipped ? (start + sweep) : (start - sweep), !isFlipped)
    }
    public static func appendArc(to path: NSBezierPath, center: NSPoint, radius: CGFloat, offset: CGFloat, sweep: CGFloat, isFlipped: Bool) {
        let a = arc(offset: offset, sweep: sweep, isFlipped: isFlipped)
        path.appendArc(withCenter: center, radius: radius, startAngle: a.start, endAngle: a.end, clockwise: a.clockwise)
    }
    public static func sweep(fraction: Double) -> CGFloat { CGFloat(min(1, max(0, fraction))) * openBottomSweep }
    public static func offset(fraction: Double) -> CGFloat { openBottomStart + sweep(fraction: fraction) }
    public static func segmentSweeps(for fractions: [Double], minimumSweep: CGFloat = 0.4) -> [(index: Int, offset: CGFloat, sweep: CGFloat)] {
        SegmentedBar.clampedSpans(for: fractions).compactMap { item in
            let span = sweep(fraction: item.piece)
            return span > minimumSweep ? (item.index, offset(fraction: item.start), span) : nil
        }
    }
    public static func track(center: NSPoint, radius: CGFloat, isFlipped: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        appendArc(to: path, center: center, radius: radius, offset: openBottomStart, sweep: openBottomSweep, isFlipped: isFlipped)
        path.lineCapStyle = capStyle
        return path
    }
}

/// Base view carrying an overridable `ChartAppearance` (defaulting to live design-system tokens).
@MainActor
public class ChartView: NSView {
    private var providedAppearance: ChartAppearance?
    var lastUnits = MetricFormatter.currentUnits
    private(set) var readingUpdateCount = 0
    public var reading: ChartReading? {
        didSet {
            let unitsChanged = lastUnits != MetricFormatter.currentUnits
            if unitsChanged { lastUnits = MetricFormatter.currentUnits }
            if reading != oldValue || unitsChanged {
                readingUpdateCount += 1
                readingDidChange()
            }
        }
    }
    public var reasonText: String? { didSet { if reasonText != oldValue { needsDisplay = true } } }
    public var chartAppearance: ChartAppearance {
        get { providedAppearance ?? .default }
        set {
            providedAppearance = newValue
            needsDisplay = true
        }
    }
    func readingDidChange() { needsDisplay = true }
    func drawMissing(appearance: ChartAppearance) { TextDraw.draw(MetricFormatter.missing, in: bounds, font: DS.Font.caption, color: appearance.mutedLabel, alignment: .center) }
}

public final class RingChartView: ChartView {
    public struct Segment: Equatable {
        public let fraction: Double, role: ColorRole
        public init(fraction: Double, role: ColorRole) { (self.fraction, self.role) = (fraction, role) }
    }

    public var seriesIndex = 0 { didSet { if seriesIndex != oldValue, reading != nil { syncFromReading() } } }
    public var descriptor: MetricDescriptor? { didSet { if descriptor != oldValue, reading != nil { syncFromReading() } } }
    /// Note drawn under the value for an aged reading; never shown beside `reasonText`.
    public var qualifierText: String? { didSet { if qualifierText != oldValue { needsDisplay = true } } }
    public var segments: [Segment] = [] { didSet { if segments != oldValue { needsDisplay = true } } }
    public var captionText = "" { didSet { if captionText != oldValue { needsDisplay = true } } }
    public var detailText = "" { didSet { if detailText != oldValue { needsDisplay = true } } }
    public var valueText: String? { didSet { if valueText != oldValue { needsDisplay = true } } }
    public var valueFont: NSFont? { didSet { if valueFont != oldValue { needsDisplay = true } } }

    private var isReadingAvailable = false
    public override var intrinsicContentSize: NSSize { NSSize(width: 72, height: 72) }
    public override var isFlipped: Bool { false }
    override func readingDidChange() { syncFromReading() }

    /// Configures a composed card ring directly, clearing any reading-driven state.
    public func configure(valueText: String, caption: String = "", detail: String = "", segments: [Segment], valueFont: NSFont? = nil) {
        (reading, descriptor, self.valueText, captionText, detailText, self.segments, self.valueFont, reasonText, qualifierText) =
            (nil, nil, valueText, caption, detail, segments, valueFont, nil, nil)
    }
    private func syncFromReading() {
        lastUnits = MetricFormatter.currentUnits
        let series = reading.flatMap { $0.series.indices.contains(seriesIndex) ? $0.series[seriesIndex] : nil }
        guard let series, series.isAvailable, let value = series.latest?.value, value.isFinite else {
            if isReadingAvailable { (isReadingAvailable, needsDisplay) = (false, true) }
            (segments, valueText) = ([], MetricFormatter.missing)
            return
        }
        if !isReadingAvailable { (isReadingAvailable, needsDisplay) = (true, true) }
        let fraction = RingScale.fraction(for: series, descriptor: descriptor) ?? 0
        segments = fraction > 0.001 ? [Segment(fraction: fraction, role: series.display.role)] : []
        valueText = MetricFormatter.shared.string(value: value, format: series.display.format)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let diameter = min(bounds.width, bounds.height)
        guard bounds.isDrawable, diameter > 2 else { return }
        let appearance = chartAppearance, center = NSPoint(x: bounds.midX, y: bounds.midY)
        DialDraw.draw(center: center, diameter: diameter - 2, fractions: segments.map { ($0.fraction, appearance.data($0.role)) }, trackColor: appearance.ringTrack, isFlipped: isFlipped, appearance: appearance)
        let fitted = Self.centreText(diameter: diameter, caption: captionText, value: valueText ?? MetricFormatter.missing, detail: detailText, color: appearance.label, style: appearance.style,
                                     valueFont: valueFont.map { DS.Font.scaled($0, to: min($0.pointSize, diameter * 0.40)) })
        fitted.text.draw(with: NSRect(x: bounds.midX - diameter * 0.46, y: bounds.midY - fitted.size.height / 2, width: diameter * 0.92, height: fitted.size.height), options: [.usesLineFragmentOrigin])
        if let note = isReadingAvailable ? qualifierText : reasonText {
            TextDraw.draw(note, in: Self.noteRect(in: bounds), font: DS.Font.caption, color: appearance.mutedLabel, alignment: .center)
        }
    }
    static func noteRect(in bounds: NSRect) -> NSRect {
        let noteHeight = min(14, max(0, bounds.height))
        return NSRect(x: bounds.minX, y: min(bounds.maxY - noteHeight, max(bounds.minY, bounds.midY - 27)), width: bounds.width, height: noteHeight)
    }
    /// Ring value type scale (`0.20 × diameter + 7`, capped at 30), shrunk to clear the tick ring.
    public static func ringValueFont(diameter: CGFloat, text: String, style: ChartStyle = DS.chartStyle) -> NSFont {
        let base = min(30, diameter * 0.20 + 7)
        let tick = style.tickCount(diameter: diameter) > 0 ? style.tickLength(diameter: diameter) + style.tickWidth(diameter: diameter) / 2 : (diameter >= 90 ? 6 : (diameter >= 60 ? 3 : 2.5))
        let available = max(8, min(diameter * 0.92, diameter - 2 * tick) * 0.96), size = text.count > 4 ? base * 0.6 : base
        let measured = TextDraw.size(text, font: DS.Font.ringValue(size: size)).width
        return DS.Font.ringValue(size: max(8, measured > available ? size * (available / measured) : size))
    }
    /// Splits a trailing `%` so it draws at 64% of the number's point size.
    public static func ringValueRuns(text: String, font: NSFont) -> [(text: String, font: NSFont)] {
        guard text.count > 1, text.hasSuffix("%") else { return [(text, font)] }
        return [(String(text.dropLast()), font), ("%", DS.Font.scaled(font, to: font.pointSize * 0.64))]
    }
    /// Fits caption, value and detail together inside the dial's inner chord.
    static func centreText(diameter: CGFloat, caption: String, value: String, detail: String, color: NSColor, style: ChartStyle, valueFont: NSFont? = nil) -> (text: NSAttributedString, size: NSSize) {
        let baseCaption: CGFloat = diameter < 40 ? 8 : 10, baseValue = valueFont ?? ringValueFont(diameter: diameter, text: value, style: style)
        let paragraph = NSMutableParagraphStyle()
        (paragraph.alignment, paragraph.lineHeightMultiple) = (.center, 0.82)

        func buildAndMeasure(_ scale: CGFloat) -> (NSAttributedString, NSSize) {
            let text = NSMutableAttributedString()
            func append(_ string: String, font: NSFont, newline: Bool) {
                guard !string.isEmpty else { return }
                if newline, text.length > 0 { text.append(NSAttributedString(string: "\n")) }
                text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
            }
            append(caption, font: DS.Font.scaled(DS.Font.sensorRingCaption, to: baseCaption * scale), newline: false)
            let scaledValueFont = DS.Font.scaled(baseValue, to: baseValue.pointSize * scale)
            for (index, run) in ringValueRuns(text: value, font: scaledValueFont).enumerated() { append(run.text, font: run.font, newline: index == 0 && !caption.isEmpty) }
            append(detail, font: DS.Font.scaled(DS.Font.caption, to: baseCaption * scale), newline: !caption.isEmpty || !value.isEmpty)
            return (text, text.boundingRect(with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).size)
        }

        let limit = DialDraw.innerRadius(diameter: diameter, style: style) - 2
        var scale: CGFloat = 1, (text, size) = buildAndMeasure(scale)
        for _ in 0..<4 {
            let halfHeight = size.height / 2
            if limit > 0, limit > halfHeight {
                let safeHalfWidth = sqrt(limit * limit - halfHeight * halfHeight)
                guard safeHalfWidth > 0, size.width / 2 > safeHalfWidth else { break }
                let next = max(0.5, scale * safeHalfWidth / (size.width / 2))
                guard next < scale - 0.001 else { break }
                scale = next
            } else { scale *= 0.8 }
            (text, size) = buildAndMeasure(scale)
        }
        return (text, size)
    }
}

/// Unified non-ring chart renderer covering value readouts, sparklines, multi-series lines, and
/// wall-clock bar/stacked/mirrored histograms.
public final class PlotChartView: ChartView {
    public enum Kind: Sendable, Equatable {
        case value, sparkline, line, bars, stackedBars, mirroredBars
        public init?(_ chartKind: ChartKind) {
            switch chartKind {
            case .value: self = .value
            case .sparkline: self = .sparkline
            case .line, .detailCard: self = .line
            case .bars: self = .bars
            case .stackedBars: self = .stackedBars
            case .mirroredBars: self = .mirroredBars
            case .ring, .ringGroup: return nil
            }
        }
    }

    public let kind: Kind
    public var qualifierText: String? { didSet { if qualifierText != oldValue { needsDisplay = true } } }
    public var legendLabels: [String] = [] { didSet { if legendLabels != oldValue { needsDisplay = true } } }

    public init(kind: Kind, frame: NSRect = .zero) {
        self.kind = kind
        super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("PlotChartView is created in code") }

    public override var isFlipped: Bool { kind == .bars || kind == .stackedBars || kind == .mirroredBars }
    public override var intrinsicContentSize: NSSize {
        switch kind {
        case .value: NSSize(width: 280, height: 56)
        case .sparkline: NSSize(width: 120, height: 32)
        case .line: NSSize(width: 280, height: 90)
        case .bars, .stackedBars, .mirroredBars: super.intrinsicContentSize
        }
    }
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let appearance = chartAppearance
        if kind == .value { drawValue(appearance: appearance) }
        else if kind == .sparkline || kind == .line { drawLines(appearance: appearance) }
        else { drawBars(appearance: appearance) }
    }

    private var isRTL: Bool { userInterfaceLayoutDirection == .rightToLeft }

    private func drawValue(appearance: ChartAppearance) {
        guard bounds.isDrawable else { return }
        let rtl = isRTL, leading = TextDraw.leadingAlignment(isRTL: rtl), trailing = TextDraw.trailingAlignment(isRTL: rtl)
        let series = reading?.primary, available = series?.isAvailable ?? false
        let text = series.flatMap { s in s.isAvailable ? s.latest.map { MetricFormatter.shared.string(value: $0.value, format: s.display.format) } : nil } ?? MetricFormatter.missing
        TextDraw.draw(text, in: NSRect(x: 0, y: bounds.height - 28, width: bounds.width, height: 28), font: DS.Font.value, color: appearance.label, alignment: leading)
        if let note: (text: String, y: CGFloat, align: NSTextAlignment) = !available ? reasonText.map({ ($0, bounds.height - 44, leading) }) : qualifierText.map({ ($0, bounds.height - 26, trailing) }) {
            TextDraw.draw(note.text, in: NSRect(x: 0, y: note.y, width: bounds.width, height: 14), font: DS.Font.caption, color: appearance.mutedLabel, alignment: note.align)
        }
        if let series, available, series.points.count > 1 {
            BarPlotDraw.drawNormalizedLine(layout: BarColumns.timeline(points: [series.points]), series: 0, in: NSRect(x: 0, y: 0, width: bounds.width, height: 20), color: appearance.data(series.display.role))
        }
    }

    private func drawLines(appearance: ChartAppearance) {
        let isSparkline = kind == .sparkline
        let plottable = (isSparkline ? reading?.primary.map { [$0] } ?? [] : reading?.series ?? []).filter { $0.isAvailable && $0.points.count > 1 }
        let seriesPoints = isSparkline ? plottable.map(\.points) : plottable.map { $0.points.filter(\.value.isFinite) }
        let allValues = isSparkline ? [] : seriesPoints.flatMap { $0.map(\.value) }
        guard !plottable.isEmpty, isSparkline || !allValues.isEmpty else { return drawMissing(appearance: appearance) }
        if !isSparkline, !legendLabels.isEmpty { drawLegend(appearance: appearance) }
        var plot = bounds.insetBy(dx: isSparkline ? 1 : 2, dy: isSparkline ? 2 : 4)
        if !isSparkline, !legendLabels.isEmpty { plot.size.height = max(1, plot.height - 16) }
        let range = isSparkline ? nil : allValues.min().flatMap { lo in allValues.max().flatMap { hi in lo < hi && (hi / 2 - lo / 2).isFinite ? lo...hi : nil } }
        let layout = BarColumns.timeline(points: seriesPoints, cadence: isSparkline ? nil : BarColumns.maxCadence(of: plottable))
        for (index, series) in plottable.enumerated() {
            BarPlotDraw.drawNormalizedLine(layout: layout, series: index, in: plot, color: appearance.data(series.display.role), range: range)
        }
    }

    private func drawBars(appearance: ChartAppearance) {
        let columnCount: (NSRect) -> Int = { max(1, Int($0.width / DS.Metrics.barPitch)) }
        if kind == .mirroredBars {
            guard let reading, reading.series.count >= 2 else { return drawMissing(appearance: appearance) }
            let (upper, lower) = (reading.series[0], reading.series[1])
            let (upPoints, downPoints) = (upper.isAvailable ? upper.points : [], lower.isAvailable ? lower.points : [])
            guard !upPoints.isEmpty || !downPoints.isEmpty else { return drawMissing(appearance: appearance) }
            guard let rect = barPlotRect() else { return }
            let active = [upper, lower].filter(\.isAvailable)
            let full = BarScale.fixedScale(for: (active.first ?? upper).display.format) ?? BarScale.pair(up: upPoints, down: downPoints).combined
            BarPlotDraw.drawMirrored(layout: BarColumns.make(points: [upPoints, downPoints], columns: columnCount(rect), cadence: BarColumns.maxCadence(of: active)),
                                     in: rect, upScale: full, downScale: full, upColor: appearance.data(upper.display.role), downColor: appearance.data(lower.display.role), rule: .solid(thickness: 0.5), isFlipped: isFlipped, appearance: appearance)
            return
        }
        let available = (kind == .bars ? reading?.primary.map { [$0] } ?? [] : Array(reading?.series.prefix(2) ?? [])).filter { $0.isAvailable && !$0.points.isEmpty }
        guard !available.isEmpty else { return drawMissing(appearance: appearance) }
        guard let rect = barPlotRect(minimum: kind == .stackedBars ? 0 : 1) else { return }
        let columns = kind == .stackedBars ? BarColumns.fittingColumns(series: available, maximum: DS.Metrics.usageTimelineColumns) : columnCount(rect)
        BarPlotDraw.drawStacked(layout: BarColumns.make(series: available, columns: columns), series: available.enumerated().map { ($0.offset, appearance.data($0.element.display.role)) },
                                scale: BarScale.fixedScale(for: available[0].display.format) ?? BarScale.stacked(available), in: rect, isFlipped: isFlipped, appearance: appearance)
    }

    static func legendLayout(labels: [String], in bounds: NSRect, font: NSFont = DS.Font.caption, isRTL: Bool = false) -> [(index: Int, swatchX: CGFloat, textRect: NSRect)] {
        let maxX = bounds.maxX - 2, y = bounds.maxY - 16
        guard bounds.isFiniteBounds, maxX > bounds.minX + 13 else { return [] }
        var x = bounds.minX + 2, items: [(index: Int, swatchX: CGFloat, textRect: NSRect)] = []
        for (index, label) in labels.enumerated() {
            let textX = x + 11, available = maxX - textX
            guard available >= 8 else { break }
            let size = TextDraw.size(label, font: font), drawWidth = min(ceil(size.width), available)
            let swatchX = TextDraw.flipRect(NSRect(x: x, y: y, width: 8, height: 1), in: bounds, isRTL: isRTL).minX
            items.append((index, swatchX, TextDraw.flipRect(NSRect(x: textX, y: y, width: drawWidth, height: ceil(size.height)), in: bounds, isRTL: isRTL)))
            x = textX + drawWidth + 12
        }
        return items
    }

    private func drawLegend(appearance: ChartAppearance) {
        let rtl = isRTL, alignment = TextDraw.leadingAlignment(isRTL: rtl)
        for item in Self.legendLayout(labels: legendLabels, in: bounds, isRTL: rtl) {
            let role = reading.flatMap { $0.series.indices.contains(item.index) ? $0.series[item.index].display.role : nil } ?? .primary
            let swatch = NSBezierPath()
            swatch.move(to: NSPoint(x: item.swatchX, y: item.textRect.minY + 5))
            swatch.line(to: NSPoint(x: item.swatchX + 8, y: item.textRect.minY + 5))
            swatch.stroke(color: appearance.data(role), width: 1.5, cap: .round)
            TextDraw.draw(legendLabels[item.index], in: item.textRect, font: DS.Font.caption, color: appearance.secondaryLabel, alignment: alignment)
        }
    }

    private func barPlotRect(minimum: CGFloat = 1) -> NSRect? {
        let rect = bounds.insetBy(dx: DS.Metrics.popupInset, dy: 0)
        return rect.isDrawable && rect.size.width > minimum && rect.size.height > minimum ? rect : nil
    }
}
