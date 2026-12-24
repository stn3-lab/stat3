import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

/// The card's top-right `1 Hour ⌃⌄` selector: a borderless `NSButton` popping up `rangeMenu`.
@MainActor
final class HistoryRangeControl: NSButton {
    var selectedWindow: HistoryWindow = .hour { didSet { syncTitleAndSelection() } }
    var availability: (HistoryWindow) -> Bool = { _ in true } { didSet { rebuildMenu() } }
    var onSelect: ((HistoryWindow) -> Void)?
    private(set) var rangeMenu = NSMenu()

    override init(frame: NSRect) {
        super.init(frame: frame)
        (isBordered, font, contentTintColor, imagePosition, target, action, rangeMenu.autoenablesItems) =
            (false, DS.Font.body, DS.Color.label, .imageTrailing, self, #selector(openMenu), false)
        image = .sfSymbol("chevron.up.chevron.down", pointSize: 8, weight: .semibold)
        rebuildMenu()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("HistoryRangeControl is created in code") }

    override func accessibilityRole() -> NSAccessibility.Role? { .popUpButton }
    override func accessibilityValue() -> Any? { L10n.shared.text(selectedWindow.selectorKey) }
    var fittedWidth: CGFloat { ceil(fittingSize.width) }

    private func syncTitleAndSelection() {
        attributedTitle = NSAttributedString(string: L10n.shared.text(selectedWindow.selectorKey), attributes: [.font: DS.Font.body, .foregroundColor: DS.Color.label])
        setAccessibilityLabel(L10n.shared.text("history.range.label"))
        rangeMenu.items.forEach { $0.state = $0.representedObject as? String == selectedWindow.rawValue ? .on : .off }
        needsLayout = true
    }
    func rebuildMenu() {
        rangeMenu.items = HistoryWindow.allCases.map { candidate in
            let available = availability(candidate), name = L10n.shared.text(candidate.selectorKey)
            let item = NSMenuItem(title: available ? name : L10n.shared.text("history.window.unavailableTitle", name, L10n.shared.text("history.window.unavailable")), action: #selector(choose(_:)), keyEquivalent: "")
            (item.target, item.representedObject, item.isEnabled) = (self, candidate.rawValue, available)
            return item
        }
        syncTitleAndSelection()
    }
    @objc private func openMenu() {
        rebuildMenu()
        rangeMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height), in: self)
    }
    @objc private func choose(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let chosen = HistoryWindow(rawValue: raw) else { return }
        selectedWindow = chosen
        onSelect?(chosen)
    }
}

/// Hover readout geometry: hanging on the plot's top edge, 7pt to the pointer's right and
/// flipping to its left when the box would leave the plot.
struct HistoryHoverLayout {
    let box: NSRect, ruleX: CGFloat

    init(plot: NSRect, cursor: NSPoint, boxWidth: CGFloat, boxHeight: CGFloat, minY: CGFloat? = nil, maxY: CGFloat? = nil) {
        let safeW = max(0, boxWidth), safeH = max(0, boxHeight), inset = DS.Metrics.hoverBoxInset, gap: CGFloat = 7
        let p = NSRect(x: plot.minX, y: plot.minY, width: max(0, plot.width), height: max(0, plot.height))
        ruleX = min(p.maxX, max(p.minX, cursor.x))
        let candidateX = ruleX + gap + safeW > p.maxX - inset ? ruleX - gap - safeW : ruleX + gap
        let originX = min(max(candidateX, p.minX + inset), max(p.minX + inset, p.maxX - inset - safeW))
        let originY = maxY.map { p.minY + safeH > $0 ? max(minY ?? 0, $0 - safeH) : p.minY } ?? p.minY
        box = NSRect(x: originX, y: originY, width: safeW, height: safeH)
    }
}

@MainActor
final class HistoryPanelView: FlippedLeafView {
    struct PairedSeries: Equatable {
        let up, down: ChartSeries?
        var isEmpty: Bool { up == nil && down == nil }
        var present: [ChartSeries] { [up, down].compactMap { $0 } }
    }
    struct ResolvedScales: Equatable { let axis, up, down: Double, format: MetricFormat }
    struct LegendColumn { let column, dot, name, value: NSRect }

    private static let defaultCardHeight: CGFloat = 216, cardInset: CGFloat = 8, headerHeight: CGFloat = 22, scaleLabelBand: CGFloat = 14
    private static let hoverTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var lastReadingUnits = MetricFormatter.currentUnits, lastTotalsUnits = MetricFormatter.currentUnits

    var reading: ChartReading {
        didSet {
            let unitsChanged = lastReadingUnits != MetricFormatter.currentUnits
            if unitsChanged { lastReadingUnits = MetricFormatter.currentUnits }
            if reading != oldValue || unitsChanged { refreshContent() }
        }
    }
    var title: String { didSet { if title != oldValue { refreshContent() } } }
    var scaleMaximum: Double? { didSet { if scaleMaximum != oldValue { needsDisplay = true } } }
    var scaleHeaderText: String? { didSet { if scaleHeaderText != oldValue { needsDisplay = true } } }
    var historyWindow: HistoryWindow {
        didSet {
            rangeButton.selectedWindow = historyWindow
            refreshAccessibilitySummary()
            if historyWindow != oldValue { (needsLayout, needsDisplay) = (true, true) }
        }
    }
    var onWindowChange: ((HistoryWindow) -> Void)?
    var unavailableReasonText: String? { didSet { if unavailableReasonText != oldValue { needsDisplay = true } } }
    var showsHeaderReading = false { didSet { if showsHeaderReading != oldValue { needsDisplay = true } } }
    var chart: HistoryChartKind { didSet { if chart != oldValue { needsDisplay = true } } }
    var showsDiskTotals: Bool {
        didSet {
            guard showsDiskTotals != oldValue else { return }
            syncTotalsAccessibility()
            invalidateIntrinsicContentSize()
            (needsLayout, needsDisplay) = (true, true)
        }
    }
    let cardHeight: CGFloat, honorsFreshness: Bool
    var byteTotals: DiskByteTotals? {
        didSet {
            let unitsChanged = lastTotalsUnits != MetricFormatter.currentUnits
            if unitsChanged { lastTotalsUnits = MetricFormatter.currentUnits }
            if byteTotals != oldValue || unitsChanged { syncTotalsAccessibility(redraw: true) }
        }
    }

    private let rangeButton = HistoryRangeControl(frame: .zero)
    private var tracking: NSTrackingArea?, trackingBounds: NSRect = .null
    private(set) var hoverPoint: NSPoint?, hoverRepaintCount = 0, contentRefreshCount = 0, totalsRefreshCount = 0

    init(
        title: String, reading: ChartReading, window: HistoryWindow, scaleMaximum: Double?, scaleHeaderText: String? = nil,
        showsDiskTotals: Bool = false, chart: HistoryChartKind = .bars, cardHeight: CGFloat = HistoryPanelView.defaultCardHeight,
        honorsFreshness: Bool = false, rangeAvailability: @escaping (HistoryWindow) -> Bool = { _ in true }
    ) {
        (self.title, self.reading, self.historyWindow, self.scaleMaximum, self.scaleHeaderText, self.showsDiskTotals, self.chart, self.cardHeight, self.honorsFreshness) =
            (title, reading, window, scaleMaximum, scaleHeaderText, showsDiskTotals, chart, cardHeight, honorsFreshness)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        refreshAccessibilitySummary()
        (rangeButton.selectedWindow, rangeButton.availability) = (window, rangeAvailability)
        rangeButton.onSelect = { [weak self] chosen in
            guard let self, chosen != self.historyWindow else { return }
            self.historyWindow = chosen
            self.onWindowChange?(chosen)
        }
        addSubview(rangeButton)
    }

    static var preferredSize: NSSize { preferredSize(showsDiskTotals: false) }
    var headerText: String { scaleHeaderText ?? title }
    var headerColor: NSColor { DS.Color.label }
    var headerReadingText: String? { showsHeaderReading && scaleHeaderText == nil && !isPaired ? ReadingText.value(for: reading.series.first) : nil }
    static func preferredSize(showsDiskTotals: Bool) -> NSSize { NSSize(width: 391, height: defaultCardHeight + (showsDiskTotals ? DS.Metrics.historyTotalsHeight : 0)) }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: cardHeight + (showsDiskTotals ? DS.Metrics.historyTotalsHeight : 0)) }
    private func refreshContent() {
        contentRefreshCount += 1
        needsDisplay = true
        refreshAccessibilitySummary()
    }
    private func syncTotalsAccessibility(redraw: Bool = false) {
        if redraw {
            totalsRefreshCount += 1
            needsDisplay = true
        }
        setAccessibilityValue(showsDiskTotals ? byteTotals.map {
            let t = Self.totalsText($0)
            return "\(L10n.shared.text("history.totals.read")) \(t.read), \(L10n.shared.text("history.totals.written")) \(t.written)"
        } : nil)
    }
    func refreshRangeAvailability() {
        rangeButton.rebuildMenu()
        needsLayout = true
    }
    func rangeItem(_ window: HistoryWindow) -> NSMenuItem? {
        HistoryWindow.allCases.firstIndex(of: window).flatMap { rangeButton.rangeMenu.items.indices.contains($0) ? rangeButton.rangeMenu.items[$0] : nil }
    }
    private func refreshAccessibilitySummary() {
        let series = reading.series
        let names = series.isEmpty ? title : series.map { L10n.shared.text($0.display.title) }.joined(separator: " / ")
        let readings = series.map { "\(L10n.shared.text($0.display.title)) \(ReadingText.value(for: $0))" }
        setAccessibilityLabel(String(format: L10n.shared.text("history.accessibility.summary"), names, L10n.shared.text(historyWindow.titleKey), readings.isEmpty ? MetricFormatter.missing : readings.joined(separator: " · ")))
    }

    override func layout() {
        super.layout()
        let header = headerRect, fitted = max(0, min(rangeButton.fittedWidth, header.width))
        rangeButton.frame = mirror(NSRect(x: header.maxX - fitted, y: header.minY, width: fitted, height: header.height), in: header)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let header = headerRect, titleW = max(0, header.width - rangeButton.fittedWidth - 8)
        let readingText = headerReadingText
        let topY = header.minY + (readingText != nil ? 5 : 6)
        let titleY = topY + (readingText != nil ? max(0, DS.Font.headerReading.ascender - DS.Font.body.ascender) : 0)
        drawText(headerText, in: NSRect(x: header.minX, y: titleY, width: titleW, height: 16), container: header, font: DS.Font.body, color: headerColor)
        if let readingText {
            let dx = TextDraw.size(headerText, font: DS.Font.body).width + 8
            drawText(readingText, in: NSRect(x: header.minX + dx, y: topY, width: max(0, titleW - dx), height: 18), container: header, font: DS.Font.headerReading)
        }
        drawTotals()
        if isPaired { drawLegend() }
        let pair = isPaired ? Self.pairedSeries(reading, honorsFreshness: honorsFreshness) : nil
        let activeSeries = pair?.present ?? Self.drawable(reading, honorsFreshness: honorsFreshness)
        let scales = resolvedScales(pair: pair, series: activeSeries), plot = plotBounds, chart = chartBounds
        if chart.width > 2, chart.height > 2 {
            for f: CGFloat in [0.25, 0.5, 0.75] { drawHairline(x: chart.minX, y: (chart.minY + chart.height * f).rounded(), width: chart.width, height: 0.5, color: DS.Color.ink(0.12)) }
            TextDraw.draw(MetricFormatter.shared.string(value: scales.axis, format: scales.format), in: Self.scaleLabelRect(in: plot), font: DS.Font.caption, color: DS.Color.axisLabel, alignment: TextDraw.leadingAlignment(isRTL: isRTL), verticallyCentered: true)
            let anchors = Self.timeAnchors(for: historyWindow)
            for ((rect, label), align) in zip(zip(Self.timeAnchorRects(in: chart), [anchors.start, anchors.mid, L10n.shared.text("history.axis.now")]), [NSTextAlignment.left, .center, .right]) {
                TextDraw.draw(label, in: rect, font: DS.Font.caption, color: DS.Color.axisLabel, alignment: align, verticallyCentered: true)
            }
        }
        guard !activeSeries.isEmpty else {
            guard chart.width > 0, chart.height > 0 else { return }
            let reason = Self.withholds(reading, honorsFreshness: honorsFreshness) ? ReadingText.reason(for: reading) : unavailableReasonText
            TextDraw.draw(MetricFormatter.missing, in: NSRect(x: chart.minX, y: chart.midY - 8 - (reason == nil ? 0 : 7), width: chart.width, height: 16), font: DS.Font.caption, color: DS.Color.tertiaryLabel, alignment: .center)
            if let reason { TextDraw.draw(reason, in: NSRect(x: chart.minX, y: chart.midY + 8, width: chart.width, height: 16), font: DS.Font.caption, color: DS.Color.tertiaryLabel, alignment: .center) }
            return
        }
        let end = Date(), start = end.addingTimeInterval(-historyWindow.seconds)
        drawChart(in: chart, start: start, end: end, pair: pair, series: activeSeries, scales: scales)
        drawHover(in: chart, start: start, end: end, series: activeSeries)
    }

    static func timeAnchorRects(in chart: NSRect) -> [NSRect] {
        let w = max(0, chart.width) / 3
        return [chart.minX, chart.midX - w / 2, chart.maxX - w].map { NSRect(x: $0, y: chart.maxY, width: w, height: DS.Metrics.historyTimeGutter) }
    }
    static func scaleLabelRect(in plot: NSRect) -> NSRect { NSRect(x: plot.minX, y: plot.minY, width: max(0, plot.width), height: scaleLabelBand) }

    func resolvedScales(pair drawnPair: PairedSeries? = nil, series drawn: [ChartSeries]? = nil) -> ResolvedScales {
        let activePair = drawnPair ?? (isPaired ? Self.pairedSeries(reading, honorsFreshness: honorsFreshness) : nil)
        let activeSeries = drawn ?? activePair?.present ?? Self.drawable(reading, honorsFreshness: honorsFreshness)
        func clampScale(_ format: MetricFormat, _ fallback: @autoclosure () -> Double) -> Double { max(scaleMaximum ?? BarScale.fixedScale(for: format) ?? fallback(), 0.0001) }
        func uniform(_ peak: Double, _ format: MetricFormat) -> ResolvedScales { ResolvedScales(axis: peak, up: peak, down: peak, format: format) }
        func stacked(_ basis: [ChartSeries]) -> ResolvedScales {
            let format = basis.first?.display.format ?? .number(fractionDigits: 0)
            return uniform(clampScale(format, basis.isEmpty ? 1 : BarScale.stacked(basis, window: historyWindow.seconds)), format)
        }
        guard case .mirroredBars(let style) = chart, var pair = activePair else {
            let visible = reading.series.filter { Self.matches($0, honorsFreshness: honorsFreshness, requirePoints: false) }
            return stacked(activeSeries.isEmpty ? (visible.isEmpty ? reading.series : visible) : activeSeries)
        }
        if pair.isEmpty { pair = Self.pairedSeries(reading, honorsFreshness: honorsFreshness, requirePoints: false) }
        if pair.isEmpty { pair = Self.pairedSeries(reading, honorsFreshness: false, requirePoints: false) }
        if style == .stacked { return stacked(pair.present) }
        let measured = BarScale.pair(up: pair.up?.points ?? [], down: pair.down?.points ?? [], window: historyWindow.seconds)
        let upFmt = (pair.up ?? pair.down)?.display.format ?? .number(fractionDigits: 0), downFmt = (pair.down ?? pair.up)?.display.format ?? .number(fractionDigits: 0)
        if style == .centered { return uniform(clampScale(upFmt, measured.combined), upFmt) }
        let upScale = clampScale(upFmt, measured.up), downScale = clampScale(downFmt, measured.down)
        let (axis, format): (Double, MetricFormat) = (pair.up != nil && (pair.down == nil || upScale >= downScale)) ? (upScale, upFmt) : (pair.down != nil ? (downScale, downFmt) : (clampScale(upFmt, 1), upFmt))
        return ResolvedScales(axis: axis, up: upScale, down: downScale, format: format)
    }

    static func timeAnchors(for window: HistoryWindow) -> (start: String, mid: String) {
        let (sk, sc, mk, mc): (LocalizationKey, Int, LocalizationKey, Int) = switch window {
        case .minute: ("history.axis.ago.minutes", 1, "history.axis.ago.seconds", 30)
        case .fiveMinutes: ("history.axis.ago.minutes", 5, "history.axis.ago.minutes", 2)
        case .hour: ("history.axis.ago.hours", 1, "history.axis.ago.minutes", 30)
        case .day: ("history.axis.ago.hours", 24, "history.axis.ago.hours", 12)
        case .week: ("history.axis.ago.days", 7, "history.axis.ago.days", 3)
        }
        return (L10n.shared.text(sk, count: sc), L10n.shared.text(mk, count: mc))
    }

    private func display(for series: ChartSeries) -> MetricDisplay {
        guard let base = BuiltinMetrics.display(for: series.key.metric.name), !base.components.isEmpty else { return series.display }
        let resolved = SnapshotBuilder.display(for: base, attributes: series.key.attributes)
        return resolved == base ? series.display : MetricDisplay(title: resolved.title, format: series.display.format, role: resolved.role)
    }

    private func drawChart(in plot: NSRect, start: Date, end: Date, pair: PairedSeries?, series: [ChartSeries], scales: ResolvedScales) {
        guard !series.isEmpty, plot.width > 1, plot.height > 1 else { return }
        let columns = max(1, Int(plot.width / DS.Metrics.barPitch)), cadence = max(1, historyWindow.seconds) / Double(columns)
        let barRect = NSRect(x: plot.minX, y: plot.minY, width: plot.width, height: max(0, plot.height - 3))
        let windowed: (ChartSeries?) -> [ChartPoint] = { $0?.points.filter { $0.timestamp >= start && $0.timestamp <= end } ?? [] }, color: (ChartSeries) -> NSColor = { DS.Color.data(self.display(for: $0).role) }
        if case .mirroredBars(let style) = chart, let pair {
            drawMirroredPair(up: windowed(pair.up), down: windowed(pair.down), columns: columns, cadence: cadence, end: end, style: style, upScale: scales.up, downScale: scales.down, stackedScale: scales.axis, upColor: pair.up.map(color), downColor: pair.down.map(color), rule: .dashed, in: plot, stackedRect: barRect)
        } else {
            let entries = chart == .bars ? [(0, color(series[0]))] : series.indices.map { ($0, color(series[$0])) }
            BarPlotDraw.drawStacked(layout: BarColumns.make(points: series.map(windowed), columns: columns, cadence: cadence, end: end), series: entries, scale: scales.axis, in: barRect, isFlipped: isFlipped)
        }
    }

    var legendReadouts: [(name: String, value: String, color: NSColor)] {
        (0..<2).map { index in
            guard reading.series.indices.contains(index) else { return (MetricFormatter.missing, MetricFormatter.missing, DS.Color.tertiaryLabel) }
            let series = reading.series[index], info = display(for: series)
            let value = Self.matches(series, honorsFreshness: honorsFreshness, requirePoints: false)
                ? ReadingText.value(for: series) : MetricFormatter.missing
            return (L10n.shared.text(info.title), value, DS.Color.data(info.role))
        }
    }

    static func legendColumns(names: [String], values: [String], in rect: NSRect, isRTL: Bool = false) -> [LegendColumn] {
        guard !names.isEmpty, names.count == values.count else { return [] }
        let dot = DS.Metrics.legendDot, dotGap: CGFloat = 6, colGap: CGFloat = 8
        let valWidths = values.map { TextDraw.width($0, font: DS.Font.blockLegendValue) }
        let naturals = names.indices.map { dot + dotGap + TextDraw.width(names[$0], font: DS.Font.body) + 4 + valWidths[$0] }
        let widths: [CGFloat]
        if names.count == 1 { widths = [min(naturals[0], max(0, rect.width))] }
        else if naturals[0] + naturals[1] + colGap <= rect.width { widths = naturals }
        else {
            let budget = max(0, rect.width - colGap), half = budget / 2
            widths = naturals[0] <= half ? [naturals[0], max(0, budget - naturals[0])]
                : naturals[1] <= half ? [max(0, budget - naturals[1]), naturals[1]] : [half, half]
        }
        return names.indices.map { i in
            let col = NSRect(x: i == 0 ? rect.minX : rect.maxX - widths[i], y: rect.minY, width: widths[i], height: rect.height)
            let dotRect = NSRect(x: col.minX, y: col.midY - dot / 2, width: dot, height: dot)
            let valW = min(valWidths[i], max(0, col.width - dot - dotGap - 2))
            let valRect = NSRect(x: col.maxX - valW, y: col.minY, width: valW, height: col.height)
            let nameRect = NSRect(x: dotRect.maxX + dotGap, y: col.minY, width: max(0, valRect.minX - dotRect.maxX - dotGap - 2), height: col.height)
            let flip: (NSRect) -> NSRect = { TextDraw.flipRect($0, in: rect, isRTL: isRTL) }
            return LegendColumn(column: flip(col), dot: flip(dotRect), name: flip(nameRect), value: flip(valRect))
        }
    }

    private func drawLegend() {
        let rect = legendRect
        guard rect.width > 1 else { return }
        let items = legendReadouts
        for (item, col) in zip(items, Self.legendColumns(names: items.map(\.name), values: items.map(\.value), in: rect, isRTL: isRTL)) {
            drawLegendEntry(dot: col.dot, labelRect: col.name, valueRect: col.value, color: item.color, label: item.name, value: item.value, verticallyCentered: true)
        }
    }

    static func hoverTolerance(for series: [ChartSeries], window: HistoryWindow) -> TimeInterval {
        let declared = series.compactMap(\.expectedInterval).filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let observed = series.map { BarScale.cadence($0.points) }.filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let rawInterval = max(declared, observed)
        return rawInterval.isFinite ? max(2, min(rawInterval, window.seconds) * 1.5) : 2
    }

    static let hoverValueFont = DS.Font.blockLegendValue

    private func drawHover(in plot: NSRect, start: Date, end: Date, series: [ChartSeries]) {
        guard plot.width > 0, plot.height > 0, let cursor = hoverPoint, plot.contains(cursor) else { return }
        let range = start...end, wanted = start.addingTimeInterval(Double(unitClamp((cursor.x - plot.minX) / plot.width)) * historyWindow.seconds)
        let drawRule: (CGFloat) -> Void = { self.drawHairline(x: $0 - 1, y: plot.minY, width: 2, height: plot.height, color: DS.Color.hoverRule) }
        guard let anchor = Self.nearestPoint(in: series, to: wanted, within: range) else { return drawRule(cursor.x) }
        let tolerance = Self.hoverTolerance(for: series, window: historyWindow)
        var rows = series.compactMap { line -> (label: String, value: String, color: NSColor)? in
            guard let pt = Self.nearestPoint(in: [line], to: wanted, within: range), let d = Self.hoverDistance(pt.timestamp, to: wanted), d <= tolerance else { return nil }
            let info = display(for: line)
            return (L10n.shared.text(info.shortTitle ?? info.title), MetricFormatter.shared.string(value: pt.value, format: info.format), DS.Color.data(info.role))
        }
        guard !rows.isEmpty else { return drawRule(cursor.x) }
        if case .stackedBars = chart { rows.reverse() }
        if Self.hoverTimeFormatter.locale != MetricFormatter.currentLocale { Self.hoverTimeFormatter.locale = MetricFormatter.currentLocale }
        let time = Self.hoverTimeFormatter.string(from: anchor.timestamp), (timeFont, labelFont, valueFont) = (Self.hoverValueFont, DS.Font.body, Self.hoverValueFont)
        let timeSize = TextDraw.size(time, font: timeFont), (timeW, timeH) = (ceil(timeSize.width), ceil(timeSize.height))
        let pad: CGFloat = 8, dot: CGFloat = 9, dotStep: CGFloat = 12, timeGap: CGFloat = 6, rowGap: CGFloat = 2, valueGap: CGFloat = 10
        let maxRowW = rows.map { dotStep + TextDraw.width($0.label, font: labelFont) + valueGap + TextDraw.width($0.value, font: valueFont) }.max() ?? 0
        let width = min(max(timeW, maxRowW) + pad * 2, max(1, plot.width - DS.Metrics.hoverBoxInset * 2))
        let rowH = max(dot, ceil(TextDraw.size("0", font: labelFont).height), ceil(TextDraw.size("0", font: valueFont).height)), minTop = headerRect.maxY + 2, maxBottom = isPaired ? legendRect.minY - 2 : plotBounds.maxY
        let naturalH = pad * 2 + timeH + timeGap + rowH * CGFloat(rows.count) + rowGap * CGFloat(max(0, rows.count - 1))
        let layout = HistoryHoverLayout(plot: plot, cursor: cursor, boxWidth: width, boxHeight: min(naturalH, max(pad * 2 + timeH, max(0, maxBottom - minTop))), minY: minTop, maxY: maxBottom)
        let box = layout.box, innerW = max(0, box.width - pad * 2), drawTimeW = min(timeW, innerW)
        drawRule(layout.ruleX)
        Schematic.rounded(box.insetBy(dx: 0.5, dy: 0.5), radius: 7, fill: DS.Color.black, stroke: DS.Color.hoverBoxRim, lineWidth: 1)
        TextDraw.draw(time, in: NSRect(x: box.midX - drawTimeW / 2, y: box.minY + pad, width: drawTimeW, height: timeH), font: timeFont, color: DS.Color.onDarkInk)
        var rowY = box.minY + pad + timeH + timeGap
        for row in rows where rowY + rowH <= box.maxY - pad + 0.5 {
            let valW = min(TextDraw.width(row.value, font: valueFont), max(0, innerW - dotStep))
            drawDot(color: row.color, x: box.minX + pad, y: rowY + (rowH - dot) / 2, size: dot, container: box)
            drawText(row.label, in: NSRect(x: box.minX + pad + dotStep, y: rowY, width: max(0, innerW - dotStep - valW - valueGap), height: rowH), container: box, font: labelFont, color: DS.Color.onDarkInk)
            drawText(row.value, in: NSRect(x: box.maxX - pad - valW, y: rowY, width: valW, height: rowH), container: box, font: valueFont, color: DS.Color.onDarkInk, edge: .trailing)
            rowY += rowH + rowGap
        }
    }

    static func hoverDistance(_ timestamp: Date, to date: Date) -> TimeInterval? {
        let delta = abs(timestamp.timeIntervalSince(date))
        return delta.isFinite ? delta : nil
    }
    static func nearestPoint(in series: [ChartSeries], to date: Date, within range: ClosedRange<Date>? = nil) -> ChartPoint? {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        var best: (point: ChartPoint, distance: TimeInterval)?
        func consider(_ point: ChartPoint) {
            guard let distance = hoverDistance(point.timestamp, to: date) else { return }
            if best.map({ distance < $0.distance }) ?? true { best = (point, distance) }
        }
        for line in series {
            let points = line.points
            guard !points.isEmpty else { continue }
            if points.count <= 8 {
                for pt in points where range?.contains(pt.timestamp) ?? true { consider(pt) }
                continue
            }
            var lowBound = 0, highBound = points.count
            if let range {
                var lo = 0, hi = points.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    if points[mid].timestamp < range.lowerBound { lo = mid + 1 } else { hi = mid }
                }
                lowBound = lo
                hi = points.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    if points[mid].timestamp <= range.upperBound { lo = mid + 1 } else { hi = mid }
                }
                highBound = lo
                guard lowBound < highBound else { continue }
            }
            var lo = lowBound, hi = highBound
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if points[mid].timestamp < date { lo = mid + 1 } else { hi = mid }
            }
            if lo > lowBound {
                var prev = lo - 1
                while prev > lowBound && points[prev - 1].timestamp == points[prev].timestamp { prev -= 1 }
                consider(points[prev])
            }
            if lo < highBound { consider(points[lo]) }
        }
        return best?.point
    }
    private static func matches(_ series: ChartSeries, honorsFreshness: Bool, requirePoints: Bool = true) -> Bool { (!honorsFreshness || series.isAvailable) && (!requirePoints || !series.points.isEmpty) }
    static func withholds(_ reading: ChartReading, honorsFreshness: Bool) -> Bool { honorsFreshness && !reading.series.isEmpty && reading.series.allSatisfy { !matches($0, honorsFreshness: true) } }
    static func drawable(_ reading: ChartReading, honorsFreshness: Bool) -> [ChartSeries] { reading.series.filter { matches($0, honorsFreshness: honorsFreshness) } }
    static func pairedSeries(_ reading: ChartReading, honorsFreshness: Bool, requirePoints: Bool = true) -> PairedSeries {
        let slot: (Int) -> ChartSeries? = { reading.series.indices.contains($0) && matches(reading.series[$0], honorsFreshness: honorsFreshness, requirePoints: requirePoints) ? reading.series[$0] : nil }
        return PairedSeries(up: slot(0), down: slot(1))
    }
    static func totalsText(_ totals: DiskByteTotals?) -> (read: String, written: String) { (MetricFormatter.decimalBytes(totals?.read), MetricFormatter.decimalBytes(totals?.write)) }

    private func drawTotals() {
        guard showsDiskTotals else { return }
        let top = mainBottom, inset = DS.Metrics.historyPlotInset, gap: CGFloat = 16.5, width = max(0, bounds.width - inset * 2)
        guard width > 0 else { return }
        drawHairline(x: inset, y: top, width: width, color: DS.Color.ink(0.12))
        let totalsRect = NSRect(x: inset, y: top + 6, width: width, height: 16), colW = max(0, (width - gap) / 2), text = Self.totalsText(byteTotals)
        for (x, key, value) in [(inset, LocalizationKey("history.totals.read"), text.read), (inset + colW + gap, "history.totals.written", text.written)] {
            drawPair(L10n.shared.text(key), value, in: NSRect(x: x, y: top + 6, width: colW, height: 16), container: totalsRect)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        syncHoverTrackingArea(&tracking, cachedBounds: &trackingBounds)
    }
    private func setHoverPoint(_ next: NSPoint?) {
        guard next != hoverPoint else { return }
        (hoverPoint, needsDisplay) = (next, true)
        hoverRepaintCount += 1
    }
    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        setHoverPoint(chartBounds.contains(pt) ? pt : nil)
    }
    override func mouseExited(with event: NSEvent) { setHoverPoint(nil) }

    private var mainBottom: CGFloat { showsDiskTotals ? max(0, bounds.height - DS.Metrics.historyTotalsHeight - DS.Metrics.historyTotalsBottomMargin) : max(0, bounds.height) }
    private func insetRect(y: CGFloat, height: CGFloat) -> NSRect { NSRect(x: DS.Metrics.historyPlotInset, y: y, width: max(0, bounds.width - DS.Metrics.historyPlotInset * 2), height: max(0, height)) }
    private var headerRect: NSRect { insetRect(y: Self.cardInset + 1.5, height: Self.headerHeight) }
    var plotBounds: NSRect {
        let header = headerRect, spacing: CGFloat = 8.5, bottomPad: CGFloat = 5, y = header.maxY + (isPaired ? 1.5 : spacing)
        let h = isPaired ? max(20, 147.5 - (Self.defaultCardHeight - cardHeight)) : cardHeight - Self.cardInset * 2 - 1.5 - Self.headerHeight - spacing - bottomPad
        let legendReserve = isPaired ? DS.Metrics.historyLegendGap + DS.Metrics.historyLegendHeight : 0
        return insetRect(y: y, height: max(0, min(h, mainBottom - y - bottomPad - legendReserve)))
    }
    var chartBounds: NSRect {
        let p = plotBounds
        return NSRect(x: p.minX, y: p.minY + Self.scaleLabelBand, width: max(0, p.width), height: max(0, p.height - DS.Metrics.historyTimeGutter - Self.scaleLabelBand))
    }
    private var legendRect: NSRect { insetRect(y: plotBounds.maxY + DS.Metrics.historyLegendGap, height: DS.Metrics.historyLegendHeight) }
    private var isPaired: Bool { if case .mirroredBars = chart { true } else { false } }
}
