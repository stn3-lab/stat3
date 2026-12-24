import AppKit
import Stat3Charts
import Stat3Model

/// The Dock tile: reading on top, optical bars or history area below, never overlapping.
/// Measured from the 128pt canvas so shelf-sized settings previews preserve exact proportions.
@MainActor
final class DockTileView: NSView {
    private static let contentInset: CGFloat = 13, baseline: CGFloat = 1, barColumns = 10, areaColumns = 60
    struct CachedPlot: Equatable { let columns: BarColumns, scale: Double }

    private var suppressAccessibilityUpdates = false
    private var lastDisplayedFingerprint: VisualFingerprint?, cachedPlot: CachedPlot?
    private(set) var displayCount = 0, barPlotComputeCount = 0
    var displayHandler: () -> Void = { NSApp.dockTile.display() }
    var reading: ChartReading? { didSet { didChangeVisual(accessibility: true) } }
    var descriptor: MetricDescriptor? { didSet { needsDisplay = true } }
    var title: String = "CPU" { didSet { didChangeVisual(accessibility: true) } }
    var style: DockIconStyle = .bars { didSet { didChangeVisual(accessibility: true) } }
    var role: ColorRole = .primary { didSet { needsDisplay = true } }
    /// The second reading drawn by the `dual` style; ignored by other styles.
    var secondaryReading: ChartReading? { didSet { didChangeVisual(accessibility: true) } }
    var secondaryTitle: String = "" { didSet { didChangeVisual(accessibility: true) } }
    var secondaryRole: ColorRole = .secondary { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.valueIndicator)
        updateAccessibility()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("DockTileView is created in code") }

    private func didChangeVisual(accessibility: Bool) {
        cachedPlot = nil
        if accessibility, !suppressAccessibilityUpdates { updateAccessibility() }
        needsDisplay = true
    }

    private func updateAccessibility() {
        let primaryValue = ReadingText.value(for: reading?.primary)
        guard style == .dual else {
            setAccessibilityLabel(title)
            return setAccessibilityValue(primaryValue)
        }
        let secondaryValue = ReadingText.value(for: secondaryReading?.primary)
        setAccessibilityLabel(secondaryTitle.isEmpty ? title : "\(title) · \(secondaryTitle)")
        setAccessibilityValue("\(title) \(primaryValue) · \(secondaryTitle.isEmpty ? secondaryValue : "\(secondaryTitle) \(secondaryValue)")")
    }

    struct VisualFingerprint: Equatable {
        enum Plot: Equatable {
            case bars(CachedPlot), history(CachedPlot), ring(fraction: Double?)
            case dual(secondaryTitle: String, secondaryValueText: String, secondaryRole: ColorRole, secondaryAvailable: Bool)
            fileprivate var cachedBarPlot: CachedPlot? { if case .bars(let p) = self { p } else if case .history(let p) = self { p } else { nil } }
        }
        let style: DockIconStyle, title: String, valueText: String, role: ColorRole, primaryAvailable: Bool
        let plot: Plot, environment: SurfaceRenderKey, canvasSize: NSSize, isRTL: Bool
    }

    func apply(_ state: DockPreviewState) {
        suppressAccessibilityUpdates = true
        (style, reading, secondaryReading, descriptor) = (state.style, state.reading, state.secondaryReading, state.descriptor)
        (title, secondaryTitle, role, secondaryRole) = (state.title, state.secondaryTitle, state.role, state.secondaryRole)
        suppressAccessibilityUpdates = false
        updateAccessibility()
    }

    /// Applies `state` and composites the Dock tile only when the rendered visual state changed.
    @discardableResult
    func updateDockTile(_ state: DockPreviewState) -> Bool {
        let fingerprint = visualFingerprint(for: state)
        guard fingerprint != lastDisplayedFingerprint else { return false }
        apply(state)
        (cachedPlot, lastDisplayedFingerprint, displayCount) = (fingerprint.plot.cachedBarPlot, fingerprint, displayCount + 1)
        displayHandler()
        return true
    }

    func invalidateDisplayCache() { (lastDisplayedFingerprint, cachedPlot) = (nil, nil) }

    func visualFingerprint(for state: DockPreviewState) -> VisualFingerprint {
        let primary = state.reading.primary
        let plot: VisualFingerprint.Plot = switch state.style {
        case .bars: .bars(makeBarPlot(columns: Self.barColumns, primary: primary))
        case .history: .history(makeBarPlot(columns: Self.areaColumns, primary: primary))
        case .ring: .ring(fraction: primary.flatMap { RingScale.fraction(for: $0, descriptor: state.descriptor) }.flatMap { $0.isFinite ? $0 : nil })
        case .dual: .dual(secondaryTitle: state.secondaryTitle, secondaryValueText: ReadingText.value(for: state.secondaryReading.primary),
                          secondaryRole: state.secondaryRole, secondaryAvailable: state.secondaryReading.primary?.isAvailable == true)
        }
        return VisualFingerprint(style: state.style, title: state.title, valueText: ReadingText.value(for: primary), role: state.role,
                                 primaryAvailable: primary?.isAvailable == true, plot: plot, environment: SurfaceRenderKey.current(for: self),
                                 canvasSize: bounds.size, isRTL: isRTL)
    }

    private func makeBarPlot(columns: Int, primary: ChartSeries?) -> CachedPlot {
        barPlotComputeCount += 1
        let layout = BarColumns.make(points: [(primary?.isAvailable == true ? primary?.points : nil) ?? []], columns: columns)
        return CachedPlot(columns: layout, scale: primary.flatMap { BarScale.fixedScale(for: $0.display.format) } ?? max(0.0001, ChartScale.niceCeiling(layout.peak())))
    }
    private func resolvedBarPlot(columns: Int) -> CachedPlot {
        if let cachedPlot, cachedPlot.columns.columns == columns { return cachedPlot }
        let computed = makeBarPlot(columns: columns, primary: reading?.primary)
        cachedPlot = computed
        return computed
    }
    var canvasScale: CGFloat { bounds.size.width.isFinite ? max(0.01, bounds.size.width / DS.Metrics.dockTileSize) : 0.01 }
    private var plateRect: NSRect {
        guard !bounds.isNull, bounds.size.width.isFinite, bounds.size.height.isFinite, bounds.width > 0, bounds.height > 0 else { return .zero }
        let rect = bounds.insetBy(dx: DS.Metrics.dockIconPlateInset * canvasScale, dy: DS.Metrics.dockIconPlateInset * canvasScale)
        return !rect.isNull && rect.width > 0 && rect.height > 0 ? rect : .zero
    }
    var plotRect: NSRect {
        let plate = plateRect, inset = Self.contentInset * canvasScale
        let width = plate.width - inset * 2, height = min(DS.Metrics.dockIconBarAreaHeight * canvasScale, plate.height - inset * 2)
        return plate.width > 0 && plate.height > 0 && width > 0 && height > 0 ? NSRect(x: plate.minX + inset, y: plate.minY + inset, width: width, height: height) : .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        let plate = plateRect
        guard plate.width > 0, plate.height > 0 else { return }
        Schematic.rounded(plate, radius: plate.width * 0.225, gradient: (DS.Color.dockTileFillTop, DS.Color.dockTileFillBottom),
                          stroke: DS.Color.dockTileRim, lineWidth: max(0.5, canvasScale))
        switch style {
        case .bars, .history:
            let plot = plotRect
            if plot.width > 0, plot.height > 0 {
                fillRounded(plot, radius: 3 * canvasScale, color: DS.Color.dockTileBed)
                style == .bars ? drawBars(in: plot) : drawArea(in: plot)
                drawHairline(x: plot.minX, y: plot.minY, width: plot.width, height: Self.baseline * canvasScale, color: DS.Color.dockTileTrack)
            }
            drawValue(in: plate)
        case .ring: drawRing(in: plate)
        case .dual: drawDual(in: plate)
        }
    }

    /// Ten optical bars sharing the menu bar's small-size rules: gap floor, half-point
    /// heights, no bar for zero, and wall-clock time slots that leave missing ticks empty.
    private func drawBars(in rect: NSRect) {
        let plot = resolvedBarPlot(columns: Self.barColumns), layout = plot.columns, fullScale = plot.scale
        guard rect.width > 0, rect.height > 0, layout.columns > 0 else { return }
        let pitch = rect.width / CGFloat(layout.columns), gap = max(0, min(pitch - 1, max(3 * canvasScale, pitch * 0.3))), bar = max(0, pitch - gap)
        guard bar > 0 else { return }
        let drawable = max(0, rect.height - Self.baseline * canvasScale), color = DS.Color.data(role)
        for column in 0..<layout.columns where layout.isFilled(series: 0, at: column) {
            guard let value = layout.value(0, at: column), value.isFinite, value > 0 else { continue }
            let height = (max(0.5, drawable * CGFloat(unitClamp(value / fullScale))) * 2).rounded() / 2
            let filled = NSRect(x: rect.maxX - CGFloat(layout.columns - column) * pitch + gap / 2, y: rect.minY, width: bar, height: height)
            BarFill.draw(filled, color: color, baseline: rect.minY, direction: .up, isFlipped: isFlipped)
        }
    }

    /// History area: metric-tinted vertical gradient under a 2pt contour, leaving missing runs open.
    private func drawArea(in rect: NSRect) {
        guard reading?.primary?.isAvailable == true, reading?.primary?.points.isEmpty == false else { return }
        let plot = resolvedBarPlot(columns: Self.areaColumns), drawable = max(0, rect.height - Self.baseline * canvasScale), color = DS.Color.data(role)
        BarPlotDraw.drawArea(layout: plot.columns, series: 0, in: rect, baseline: rect.minY,
                             fill: .verticalGradient(top: color.withAlphaComponent(0.55), bottom: color.withAlphaComponent(0.06)),
                             strokeColor: color, lineWidth: 2 * canvasScale, lineJoin: .round) { rect.minY + drawable * CGFloat(unitClamp($0 / plot.scale)) }
    }

    /// 270° instrument dial sharing `DS.chartStyle` with every other gauge.
    private func drawRing(in plate: NSRect) {
        let inset = Self.contentInset * canvasScale, labelFont = DS.Font.dockTileLabel(height: plate.height), diameter = min(plate.width, plate.height) * 0.76
        guard diameter > 0 else { return }
        let center = NSPoint(x: plate.midX, y: plate.midY + labelFont.pointSize * 0.35)
        drawSingleDial(center: center, diameter: diameter, fraction: reading?.primary.flatMap { RingScale.fraction(for: $0, descriptor: descriptor) },
                       color: DS.Color.data(role), track: DS.Color.dockTileTrack)
        let text = ReadingText.value(for: reading?.primary), line = NSMutableAttributedString()
        for run in RingChartView.ringValueRuns(text: text, font: RingChartView.ringValueFont(diameter: diameter, text: text)) {
            line.append(NSAttributedString(string: run.text, attributes: [.font: run.font, .foregroundColor: DS.Color.label]))
        }
        let size = line.size()
        line.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        if plate.width - inset * 2 > 0 {
            TextDraw.draw(title, in: NSRect(x: plate.minX + inset, y: plate.minY + inset, width: plate.width - inset * 2, height: labelFont.pointSize * 1.5),
                          font: labelFont, color: DS.Color.secondaryLabel, alignment: .center)
        }
    }

    /// Non-overlapping title (above) and value (below) rectangles in unflipped row coordinates.
    static func dualTextRects(in rect: NSRect, textX: CGFloat, textW: CGFloat, labelFont: NSFont, valueFont: NSFont) -> (title: NSRect, value: NSRect) {
        let naturalLabelH = max(ceil(TextDraw.size("Ag", font: labelFont).height), ceil(labelFont.ascender - labelFont.descender))
        let naturalValueH = max(ceil(TextDraw.size("88%", font: valueFont).height), ceil(valueFont.ascender - valueFont.descender))
        let gap: CGFloat = rect.height >= naturalLabelH + naturalValueH + 2 ? 1 : 0
        let sum = naturalLabelH + naturalValueH
        let (labelH, valueH): (CGFloat, CGFloat) = sum + gap <= rect.height
            ? (naturalLabelH, naturalValueH)
            : {
                let scale = sum > 0 ? max(0, rect.height - gap) / sum : 0
                return (naturalLabelH * scale, naturalValueH * scale)
            }()
        let blockH = labelH + gap + valueH
        let valueMinY = rect.minY + max(0, (rect.height - blockH) / 2)
        return (
            title: NSRect(x: textX, y: valueMinY + valueH + gap, width: textW, height: labelH),
            value: NSRect(x: textX, y: valueMinY, width: textW, height: valueH)
        )
    }

    /// Two live readings separated by a hairline, each marked with its theme role.
    private func drawDual(in plate: NSRect) {
        let inset = Self.contentInset * canvasScale, content = plate.insetBy(dx: inset, dy: inset)
        guard content.width > 0, content.height > 0 else { return }
        let rowHeight = content.height / 2, sepH = max(0.5, canvasScale * 0.5)
        drawHairline(x: content.minX, y: content.midY, width: content.width, height: sepH, color: DS.Color.dockTileTrack)
        let labelFont = DS.Font.dockTileDualLabel(height: plate.height), valueFont = DS.Font.dockTileDualValue(height: plate.height)
        let markerWidth = max(1.5, 2 * canvasScale), gap = max(3, 4 * canvasScale)
        for (itemReading, itemTitle, itemRole, rect) in [
            (reading, title, role, NSRect(x: content.minX, y: content.midY + sepH, width: content.width, height: max(0, rowHeight - sepH))),
            (secondaryReading, secondaryTitle, secondaryRole, NSRect(x: content.minX, y: content.minY, width: content.width, height: rowHeight)),
        ] {
            Schematic.fillRect(TextDraw.flipRect(NSRect(x: rect.minX, y: rect.minY + rect.height * 0.22, width: markerWidth, height: rect.height * 0.56), in: rect, isRTL: isRTL), color: DS.Color.data(itemRole))
            let textX = rect.minX + markerWidth + gap, textW = max(8, rect.maxX - textX)
            let rects = Self.dualTextRects(in: rect, textX: textX, textW: textW, labelFont: labelFont, valueFont: valueFont)
            TextDraw.draw(itemTitle, in: rects.title, mirroredIn: rect, isRTL: isRTL, font: labelFont, color: DS.Color.secondaryLabel, edge: .leading)
            TextDraw.draw(ReadingText.value(for: itemReading?.primary), in: rects.value, mirroredIn: rect, isRTL: isRTL, font: valueFont, color: DS.Color.label, edge: .leading)
        }
    }

    /// Centred large number and smaller unit on one baseline, scaled together to fit `plate`.
    private func drawValue(in plate: NSRect) {
        let maxWidth = plate.width - Self.contentInset * canvasScale * 2
        guard maxWidth > 0 else { return }
        let (number, unit) = ReadingText.splitValueAndUnit(ReadingText.value(for: reading?.primary))
        let baseNum = DS.Font.dockTileValue(height: plate.height), baseUnit = DS.Font.dockTileUnit(height: plate.height)
        func attributed(_ scale: CGFloat) -> NSAttributedString {
            let line = NSMutableAttributedString(string: number, attributes: [.font: scale < 1 ? DS.Font.scaled(baseNum, to: baseNum.pointSize * scale) : baseNum, .foregroundColor: DS.Color.label])
            if !unit.isEmpty { line.append(NSAttributedString(string: unit, attributes: [.font: scale < 1 ? DS.Font.scaled(baseUnit, to: baseUnit.pointSize * scale) : baseUnit, .foregroundColor: DS.Color.secondaryLabel])) }
            return line
        }
        var line = attributed(1)
        if line.size().width > maxWidth { line = attributed(max(0.45, maxWidth / line.size().width)) }
        let size = line.size()
        line.draw(at: NSPoint(x: plate.midX - size.width / 2, y: plate.maxY - DS.Metrics.dockIconValueTopInset * canvasScale - size.height))
    }
}

extension ReadingText {
    /// Splits a formatted reading into its leading numeric run (preserving grouping/decimal separators) and trailing unit.
    static func splitValueAndUnit(_ text: String) -> (number: String, unit: String) {
        var index = text.startIndex, hasDigit = false
        if index < text.endIndex, "-+\u{2212}".contains(text[index]) {
            let next = text.index(after: index)
            if next < text.endIndex, text[next].isNumber { index = next }
        }
        while index < text.endIndex {
            let ch = text[index], next = text.index(after: index)
            if ch.isNumber { hasDigit = true }
            else if !(hasDigit && "., \u{00A0}\u{202F}".contains(ch) && next < text.endIndex && text[next].isNumber) { break }
            index = next
        }
        return hasDigit ? (String(text[..<index]), String(text[index...])) : (text, "")
    }
}
