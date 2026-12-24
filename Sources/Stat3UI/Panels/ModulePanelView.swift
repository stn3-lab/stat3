import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

extension FlippedLeafView {
    /// Shared capacity-ring + title/available + read/write activity row for `VolumeListLeafView` and `ModulePanelView`.
    func drawVolumeRow(ring ltrRing: NSRect, ringInset: CGFloat = 0, fraction: Double?, name: String, detail: String, textX: CGFloat, textWidth: CGFloat, titleY: CGFloat, detailY: CGFloat, activity: VolumeActivity?, activityX: CGFloat, dotY: (read: CGFloat, write: CGFloat), container: NSRect? = nil) {
        let ring = mirror(ltrRing, in: container), pct = ModulePanelView.volumePercentText(for: fraction), pctH: CGFloat = ringInset > 0 ? 14 : 16
        drawSingleDial(in: ring.insetBy(dx: ringInset, dy: ringInset), fraction: fraction, role: .primary)
        TextDraw.draw(pct, in: NSRect(x: ring.minX, y: ring.midY - pctH / 2, width: ring.width, height: pctH), font: DS.Font.diskRingValue(digits: pct.count), color: DS.Color.label, alignment: .center)
        drawText(name, in: NSRect(x: textX, y: titleY, width: textWidth, height: 17), container: container, font: DS.Font.body)
        drawText(detail, in: NSRect(x: textX, y: detailY, width: textWidth, height: 16), container: container, font: DS.Font.body)
        for (active, role, y) in [(activity?.isReading == true, ColorRole.secondary, dotY.read), (activity?.isWriting == true, .primary, dotY.write)] {
            drawDot(color: active ? DS.Color.data(role) : DS.Color.ink(0.25), x: activityX, y: y, size: DS.Metrics.activityDot, container: container)
        }
    }

    /// Shared mirrored or stacked paired-bar plot for `BandwidthLeafView`, `ModulePanelView`, and `HistoryPanelView`.
    func drawMirroredPair(up: [ChartPoint], down: [ChartPoint], columns: Int, cadence: TimeInterval? = nil, end: Date? = nil, style: MirroredGraphStyle = .centered, upScale: Double? = nil, downScale: Double? = nil, stackedScale: Double? = nil, upColor: NSColor?, downColor: NSColor?, rule: BarPlotDraw.CenterRule, in rect: NSRect, stackedRect: NSRect? = nil, appearance: ChartAppearance = .default) {
        let layout = BarColumns.make(points: [up, down], columns: columns, cadence: cadence, end: end)
        if style == .stacked {
            let entries = [(1, downColor), (0, upColor)].compactMap { idx, c in c.map { (idx, $0) } }, fallback = layout.stackedPeak()
            BarPlotDraw.drawStacked(layout: layout, series: entries, scale: stackedScale ?? max(1, fallback > 0 ? fallback : layout.peak()), in: stackedRect ?? rect, isFlipped: isFlipped, appearance: appearance)
        } else {
            let fallback = (upScale == nil || downScale == nil) ? max(1, layout.peak()) : 1
            BarPlotDraw.drawMirrored(layout: layout, in: rect, upScale: upScale ?? fallback, downScale: downScale ?? fallback, upColor: upColor ?? .clear, downColor: downColor ?? .clear, rule: rule, isFlipped: isFlipped, appearance: appearance)
        }
    }

    /// Shared two-column large-value header + paired-bar plot for `BandwidthLeafView` and `ModulePanelView`.
    func drawMirroredActivity(left: (value: String, title: String, role: ColorRole), right: (value: String, title: String, role: ColorRole), in content: NSRect, headerY: CGFloat, valueHeight: CGFloat = 20, labelOffset: (dotY: CGFloat, textY: CGFloat) = (25, 19), dotSize: CGFloat = 6, barsRect: NSRect, up: [ChartPoint], down: [ChartPoint], columns: Int, style: MirroredGraphStyle = .centered, rule: BarPlotDraw.CenterRule, skipEmptyBars: Bool = false, useRawPairScale: Bool = false) {
        guard content.width > 0 else { return }
        let half = content.width / 2
        for (x, slot) in [(content.minX, left), (content.midX, right)] {
            let rect = mirror(NSRect(x: x, y: headerY, width: half, height: 33), in: content), nameW = TextDraw.width(slot.title, font: DS.Font.body), dotX = rect.midX - (dotSize + 4 + nameW) / 2
            TextDraw.draw(slot.value, in: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: valueHeight), font: DS.Font.largeValue, color: DS.Color.label, alignment: .center)
            drawDot(color: DS.Color.data(slot.role), x: dotX, y: rect.minY + labelOffset.dotY, size: dotSize, container: rect)
            drawText(slot.title, in: NSRect(x: dotX + dotSize + 4, y: rect.minY + labelOffset.textY, width: nameW + 1, height: 17), container: rect, font: DS.Font.body)
        }
        guard barsRect.width > 0, barsRect.height > 0, !skipEmptyBars || !up.isEmpty || !down.isEmpty else { return }
        let appearance = ChartAppearance.default, scale = useRawPairScale ? BarScale.pair(up: up, down: down) : nil
        drawMirroredPair(up: up, down: down, columns: columns, style: style, upScale: scale.map { style == .centered ? $0.combined : $0.up }, downScale: scale.map { style == .centered ? $0.combined : $0.down }, stackedScale: scale?.combined, upColor: appearance.data(left.role), downColor: appearance.data(right.role), rule: rule, in: barsRect, appearance: appearance)
    }
}

enum HistoryChartKind: Equatable { case bars, stackedBars, mirroredBars(MirroredGraphStyle) }

struct PanelDetailTarget: Equatable {
    var title: String
    let refs: [MetricRef], scaleMaximum: Double?
    var usage: VolumeUsage?, mountPoint: String?, interface: NetworkInterfaceInfo?
    var isUptime = false, showsDiskTotals = false, chart: HistoryChartKind = .bars, scaleHeader = false

    /// Identity ignores live `usage` and mutable interface fields so moving along one row doesn't rebuild its card.
    static func == (lhs: PanelDetailTarget, rhs: PanelDetailTarget) -> Bool {
        lhs.title == rhs.title && lhs.refs == rhs.refs && lhs.scaleMaximum == rhs.scaleMaximum && lhs.mountPoint == rhs.mountPoint
            && lhs.interface?.name == rhs.interface?.name && lhs.isUptime == rhs.isUptime && lhs.showsDiskTotals == rhs.showsDiskTotals && lhs.chart == rhs.chart && lhs.scaleHeader == rhs.scaleHeader
    }
}

final class PanelRowAccessibilityElement: NSAccessibilityElement {
    var onPress, onRemove: (@MainActor @Sendable () -> Void)?
    private func perform(_ action: (@MainActor @Sendable () -> Void)?) -> Bool {
        guard let action else { return false }
        MainActor.assumeIsolated { action() }
        return true
    }
    override func accessibilityPerformPress() -> Bool { perform(onPress) }
    override func accessibilityPerformDelete() -> Bool { perform(onRemove) }
}

@MainActor
final class ModulePanelView: FlippedLeafView {
    let model: PopupPanelModel, processFormat: ProcessFormat, settings: ModulePanelSettings?
    let combineProcesses: Bool, showsTrendViewport: Bool
    let inset: CGFloat = 8, rowHeight: CGFloat = 22, singleRowHeight: CGFloat = 25, sideInset: CGFloat = 8, contentInset: CGFloat = 16

    var snapshot: AppSnapshot { didSet { invalidateRows() } }
    var processes: [ProcessSample]?
    var expandedSensorGroups: Set<String> = [] { didSet { if expandedSensorGroups != oldValue { invalidateRowFrames() } } }
    var hoveredRow: Int?, hoveredLine: Int?
    var trendViewport: HistoryPanelView?, trendTarget: PanelDetailTarget?, lockedTrend: PanelDetailTarget?, lockedRow: Int?
    var trendWindow: HistoryWindow
    let trendFetcher = HistoryFetchScheduler()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var historyProvider: (([MetricRef], HistoryWindow) async -> ChartReading)?, historyWindowAvailability: ((HistoryWindow) -> Bool)?
    var onTrendWindowChange: ((HistoryWindow) -> Void)?
    var onOpenProcess, onOpenNetworkSettings, onPointerEntered, onPointerExited, onSizeChange: (() -> Void)?
    var onPanelRowsChange: (([String], [String]) -> Void)?
    var inlineCard: NSView? { didSet { if inlineCard !== oldValue { invalidateRowFrames() } } }
    var inlineTarget: PanelDetailTarget?, inlineRow: Int?
    var inlineHeight: CGFloat = 0 { didSet { if inlineHeight != oldValue { invalidateRowFrames() } } }
    var isEditing = false { didSet { if isEditing != oldValue { invalidateRows() } } }
    var editingOrder: [String] = [] { didSet { if editingOrder != oldValue { invalidateRows() } } }
    var editingHidden = Set<String>() { didSet { if editingHidden != oldValue { invalidateRows() } } }
    var pressRow: Int?, pressPoint: NSPoint = .zero, draggingGroup: String?, libraryDropInsertion: Int?
    /// Rebuilt only when bounds change so AppKit doesn't emit a synthetic `mouseEntered`.
    var tracking: NSTrackingArea?, trackingBounds: NSRect = .null
    var accessibilityRows: [PanelRowAccessibilityElement] = []
    /// Snapshot- and layout-scoped caches invalidated on state or width changes.
    private var cachedGroups: [(row: PanelRow, groupID: String)]?, cachedRows: [PanelRow]?, cachedRowFrames: [NSRect] = []
    var cachedCoreReadings: [CoreReading]?, cachedSensorLines: [SensorLine]?
    var rowFramesValid = false, rowFramesWidth: CGFloat = .nan
    private var lastUnits = MetricFormatter.currentUnits
    private(set) var resolvedGroupsBuildCount = 0, rowFramesBuildCount = 0

    init(
        model: PopupPanelModel, snapshot: AppSnapshot, processes: [ProcessSample]? = nil,
        processFormat: ProcessFormat = .percentPerCore, settings: ModulePanelSettings? = nil,
        combineProcesses: Bool = false, showsTrendViewport: Bool = false, historyWindow: HistoryWindow = .hour
    ) {
        (self.model, self.snapshot, self.processes, self.processFormat) = (model, snapshot, processes, processFormat)
        (self.settings, self.combineProcesses, self.showsTrendViewport, self.trendWindow) = (settings, combineProcesses, showsTrendViewport, historyWindow)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        registerForDraggedTypes([ControlLibraryPasteboard.type])
        if showsTrendViewport { buildTrendViewport() }
    }
    deinit { trendFetcher.task?.cancel() }
    override var isHidden: Bool { didSet { if isHidden { cancelTrend() } } }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelTrend()
            resetArrangementDragState()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private var topInset: CGFloat { model.module == .cpu || model.module == .power ? 0 : 8 }
    var preferredSize: NSSize { NSSize(width: DS.Metrics.modulePanelWidth(model.module), height: (rowFrames.last?.maxY ?? (trendBottom + topInset)) + inset) }
    var trendViewportHeight: CGFloat { trendViewport?.intrinsicContentSize.height ?? DS.Metrics.moduleTrendViewportHeight }
    var trendRegionHeight: CGFloat { showsTrendViewport ? (inlineCard == nil ? trendViewportHeight : inlineHeight) : 0 }
    var trendBottom: CGFloat { showsTrendViewport ? trendRegionHeight + DS.Metrics.moduleTrendViewportGap : 0 }
    var hasProcessRows: Bool { rows.contains(where: \.isProcessTable) }

    func invalidateRows() {
        (cachedGroups, cachedRows, cachedCoreReadings, cachedSensorLines) = (nil, nil, nil, nil)
        invalidateRowFrames()
    }
    func invalidateRowFrames() { rowFramesValid = false }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { invalidateRowFrames() }
    }
    override func setBoundsSize(_ newSize: NSSize) {
        let changed = newSize.width != bounds.width
        super.setBoundsSize(newSize)
        if changed { invalidateRowFrames() }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateRowFrames()
        markForDisplayRecursively()
    }
    override func layout() {
        super.layout()
        if rowFramesWidth != bounds.width { invalidateRowFrames() }
        guard showsTrendViewport else { return }
        if let card = inlineCard { card.frame = NSRect(x: 0, y: 0, width: bounds.width, height: inlineHeight) }
        else { trendViewport?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: trendViewportHeight) }
    }

    var rows: [PanelRow] {
        if let cachedRows { return cachedRows }
        let computed = resolvedGroups.map(\.row)
        cachedRows = computed
        return computed
    }
    /// Resolved rows paired with their arrangement group ID (dynamic volume/interface groups share one ID).
    var resolvedGroups: [(row: PanelRow, groupID: String)] {
        if let cachedGroups { return cachedGroups }
        resolvedGroupsBuildCount += 1
        var result: [(row: PanelRow, groupID: String)] = []
        for row in model.rows {
            switch row.content {
            case .volumeList(let volumeClass): result += volumeRows(volumeClass: volumeClass).map { ($0, row.id) }
            case .interfaceList: result += visibleInterfaces().map { (interfaceRow($0), row.id) }
            case .interfaceListWithBandwidth(let graph):
                for iface in visibleInterfaces() {
                    result.append((interfaceRow(iface), row.id))
                    result.append((PanelRow(id: "network.interface.\(iface.name).bandwidth", title: .literal(iface.displayName), value: nil, content: .interfaceBandwidth(interface: iface.name, graph: graph)), row.id))
                }
            case .networkCard(.inactive) where inactiveNames.isEmpty: continue
            default: result.append((row, row.id))
            }
        }
        if isEditing {
            let positions = Dictionary(editingOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            result = result.enumerated().filter { !editingHidden.contains($0.element.groupID) }
                .sorted { (positions[$0.element.groupID] ?? editingOrder.count + $0.offset, $0.offset) < (positions[$1.element.groupID] ?? editingOrder.count + $1.offset, $1.offset) }
                .map(\.element)
        }
        cachedGroups = result
        return result
    }

    func update(_ snapshot: AppSnapshot) { applySnapshot(snapshot) }
    func update(_ snapshot: AppSnapshot, processes: [ProcessSample]?) {
        self.processes = combineProcesses ? processes.map(ProcessSample.combined) : processes
        applySnapshot(snapshot)
    }
    private func applySnapshot(_ snapshot: AppSnapshot) {
        let previous = preferredSize, unitsChanged = lastUnits != MetricFormatter.currentUnits
        if unitsChanged { lastUnits = MetricFormatter.currentUnits }
        self.snapshot = snapshot
        var notifiedResize = refreshInlineCard()
        if showsTrendViewport, !isEditing, inlineCard == nil {
            notifiedResize = syncTrendViewportChrome(forceRedraw: unitsChanged) || notifiedResize
            requestTrend(force: false)
        }
        if !notifiedResize, preferredSize != previous { onSizeChange?() }
        needsDisplay = true
    }
    func setHighlighted(row index: Int?, line: Int? = nil) {
        if hoveredRow != index || hoveredLine != line { (hoveredRow, hoveredLine, needsDisplay) = (index, line, true) }
    }

    func height(of row: PanelRow) -> CGFloat {
        switch row.content {
        case .value: row.id == "cpu.uptime" ? singleRowHeight : rowHeight
        case .metrics, .interfaceRow: singleRowHeight
        case .powerFlow: DS.Metrics.powerFlowSectionHeight
        case .composition: 76
        case .lines(let lines): 10 + CGFloat(max(1, lines.count)) * 16
        case .swap: 40
        case .volume: 42
        case .diskActivity: 130
        case .coreRings(let legend): DS.Metrics.coreBarSectionPadding * 2 + DS.Metrics.coreBarHeight + DS.Metrics.coreBarLabelHeight + CGFloat(legend.count) * DS.Metrics.legendLineHeight
        case .readouts(let lines): readoutsHeight(count: lines.count)
        case .sensorReadings: readoutsHeight(count: sensorLines().count)
        case .sensorGroups(let groups): readoutsHeight(count: sensorGroupLineCount(groups))
        case .processes(let sort, let limit): processCardHeight(sort: sort, count: max(1, limit))
        case .readWriteProcesses(let limit, _): processCardHeight(sort: .disk, count: max(1, limit))
        case .volumeList, .interfaceListWithBandwidth, .interfaceList: 0
        case .interfaceBandwidth: 149
        case .networkCard(.addresses): 26 + CGFloat(max(1, networkAddresses.count)) * 15
        case .networkCard(.publicIP): 26 + CGFloat(max(1, publicIPLines.count)) * 15
        case .networkCard(.location), .networkCard(.inactive): 29
        case .networkCard: singleRowHeight
        }
    }
    func measureRows() -> [NSRect] {
        var y = trendBottom + topInset
        return rows.map { row in
            let h = height(of: row)
            defer { y += h }
            return NSRect(x: 0, y: y, width: bounds.width, height: h)
        }
    }
    var rowFrames: [NSRect] {
        if !rowFramesValid || rowFramesWidth != bounds.width {
            rowFramesBuildCount += 1
            (cachedRowFrames, rowFramesWidth, rowFramesValid) = (measureRows(), bounds.width, true)
        }
        return cachedRowFrames
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let frames = rowFrames
        if showsTrendViewport, inlineCard == nil, let first = frames.first { drawSectionRule(at: first.minY - DS.Metrics.moduleTrendViewportGap / 2) }
        for (i, row) in rows.enumerated() {
            let frame = frames[i]
            if i > 0, !groupsWithPreviousRow(i) { drawSectionRule(at: frame.minY) }
            for rect in [hoverHighlight(row: i), i == lockedRow ? plateRect(for: i) : nil].compactMap({ $0 }) {
                fillRounded(rect, radius: min(DS.Metrics.cardCornerRadius, rect.height / 2), color: DS.Color.cardHoverFill)
            }
            drawRow(row, in: isEditing ? editingRowFrame(for: frame) : frame)
        }
        if isEditing { drawArrangementOverlay() }
    }
    func drawRow(_ row: PanelRow, in frame: NSRect) {
        let title = L10n.shared.text(row.title), content = contentRect(in: frame)
        switch row.content {
        case .value: drawHeader(title: title, value: row.value.map(text(for:)) ?? "", in: NSRect(x: content.minX, y: content.minY, width: content.width, height: rowHeight))
        case .metrics(let refs): drawHeader(title: title, value: refs.map(text(for:)).joined(separator: " "), in: NSRect(x: content.minX, y: content.minY, width: content.width, height: singleRowHeight))
        case .powerFlow(let total, let components): drawPowerFlow(title: title, total: total, components: components, in: frame)
        case .composition(let items): drawComposition(items, in: frame)
        case .lines(let lines): drawLines(lines, in: frame)
        case .swap(let used, let total): drawSwap(title: title, used: used, total: total, in: frame)
        case .volume(let util, let avail, _, let mount): drawVolumeRow(utilization: util, available: avail, activity: snapshot.liveVolumeActivity[mount], in: frame)
        case .volumeList, .interfaceListWithBandwidth, .interfaceList: break
        case .readWriteProcesses(let limit, let order): drawProcessTable(title: title, lines: ProcessSample.topDisk(processes ?? [], order: order, count: limit), sort: .disk, columns: .readWrite, in: frame)
        case .interfaceBandwidth(let iface, let graph):
            drawMirroredActivitySection(leftTitle: L10n.shared.text("panel.network.upload"), rightTitle: L10n.shared.text("panel.network.download"), up: interfaceIORef(iface, direction: "transmit"), down: interfaceIORef(iface, direction: "receive"), upRole: .secondary, downRole: .primary, graph: graph, headerOffset: 4, barsTop: 44, barsHeight: 79, peaksGap: 4, in: frame)
        case .interfaceRow(let name, let symbol, _): drawInterfaceRow(name: name, symbol: symbol, in: frame)
        case .networkCard(.location): drawHeader(title: title, value: snapshot.liveNetwork?.location ?? MetricFormatter.missing, in: content)
        case .networkCard(.inactive): drawHeader(title: title, value: inactiveNames.joined(separator: ", "), in: content)
        case .networkCard(.addresses): drawTitledLines(title: title, lines: networkAddresses.isEmpty ? [MetricFormatter.missing] : networkAddresses, in: frame)
        case .networkCard(.publicIP): drawTitledLines(title: title, lines: publicIPLines, in: frame)
        case .diskActivity(let read, let write, let graph):
            drawMirroredActivitySection(leftTitle: L10n.shared.text("metric.disk.read"), rightTitle: L10n.shared.text("metric.disk.write"), up: read, down: write, upRole: .tertiary, downRole: .accent, graph: graph, headerOffset: 2, barsTop: 40, barsHeight: DS.Metrics.diskBarsHeight, peaksGap: 3, in: frame)
        case .coreRings(let legend): drawCoreRings(legend, in: frame)
        case .readouts(let lines): drawReadouts(title: title, lines: lines, in: frame)
        case .sensorReadings(let scaleMaximum): drawReadouts(title: title, lines: sensorLines().map { PanelReadout(title: .literal($0.title), value: $0.ref, fraction: $0.ref, scaleMaximum: scaleMaximum) }, in: frame)
        case .sensorGroups(let groups): drawSensorGroups(title: title, groups: groups, in: frame)
        case .processes(let sort, _): drawProcessTable(title: title, lines: samples(for: row), sort: sort, columns: Self.processColumns(for: sort, format: processFormat), in: frame)
        }
    }

    // MARK: - Shared row drawing, formatting & accessibility primitives

    private var labelAttributes: [NSAttributedString.Key: Any] { [.font: DS.Font.body, .foregroundColor: DS.Color.label] }
    var sectionHeaderAttributes: [NSAttributedString.Key: Any] { [.font: DS.Font.sectionHeader, .foregroundColor: DS.Color.secondaryLabel] }
    var valueAttributes: [NSAttributedString.Key: Any] { [.font: DS.Font.blockLegendValue, .foregroundColor: DS.Color.label] }

    func drawSectionRule(at y: CGFloat) { drawHairline(x: DS.Metrics.popupInset, y: y - 0.5, width: max(0, bounds.width - DS.Metrics.popupInset * 2), color: DS.Color.popupRule) }
    func contentRect(in frame: NSRect, insetY: CGFloat = 0) -> NSRect { NSRect(x: frame.minX + contentInset, y: frame.minY + insetY, width: max(0, frame.width - contentInset * 2), height: max(0, frame.height - insetY * 2)) }
    func stackedLineRect(rowFrame: NSRect, index: Int, count: Int) -> NSRect {
        guard count > 0 else { return .null }
        let content = contentRect(in: rowFrame, insetY: 5), pitch = content.height / CGFloat(count)
        return NSRect(x: content.minX, y: content.minY + CGFloat(index) * pitch, width: content.width, height: pitch)
    }
    func drawStackedLines<T>(_ items: [T], in frame: NSRect, draw: (T, NSRect) -> Void) { items.enumerated().forEach { draw($1, stackedLineRect(rowFrame: frame, index: $0, count: items.count)) } }
    private static func splitRects(in rect: NSRect, leading: CGFloat = 0, trailing: CGFloat = 0, valueWidth: CGFloat, gap: CGFloat = 6, isRTL: Bool = false) -> (titleRect: NSRect, valueRect: NSRect) {
        let y = rect.minY + (rect.height - 16) / 2
        return (TextDraw.flipRect(NSRect(x: rect.minX + leading, y: y, width: max(0, rect.width - leading - trailing - valueWidth - gap), height: 16), in: rect, isRTL: isRTL),
                TextDraw.flipRect(NSRect(x: rect.maxX - trailing - valueWidth, y: y, width: valueWidth, height: 16), in: rect, isRTL: isRTL))
    }
    static func splitLineLayout(value: String, in rect: NSRect, leadingInset: CGFloat = 0, trailingInset: CGFloat = 0, maxValueWidth: CGFloat? = nil, titleGap: CGFloat = 6, isRTL: Bool = false) -> (titleRect: NSRect, valueRect: NSRect) {
        splitRects(in: rect, leading: leadingInset, trailing: trailingInset, valueWidth: min(max(0, maxValueWidth ?? rect.width), TextDraw.width(value, font: DS.Font.blockLegendValue)), gap: titleGap, isRTL: isRTL)
    }
    static func headerLayout(title: String, value: String, in rect: NSRect, titleAttributes: [NSAttributedString.Key: Any], valueAttributes: [NSAttributedString.Key: Any], isRTL: Bool = false) -> (titleRect: NSRect, valueRect: NSRect) {
        let titleW = ceil((title as NSString).size(withAttributes: titleAttributes).width)
        return splitRects(in: rect, valueWidth: max(0, min(rect.width - titleW - 6, ceil((value as NSString).size(withAttributes: valueAttributes).width))), isRTL: isRTL)
    }
    private func drawSplitPair(_ title: String, _ value: String, layout: (titleRect: NSRect, valueRect: NSRect), titleAttributes: [NSAttributedString.Key: Any]? = nil) {
        TextDraw.draw(title, in: layout.titleRect, attributes: titleAttributes ?? labelAttributes, alignment: TextDraw.leadingAlignment(isRTL: isRTL))
        TextDraw.draw(value, in: layout.valueRect, attributes: valueAttributes, alignment: TextDraw.trailingAlignment(isRTL: isRTL))
    }
    func drawSplitLine(title: String, value: String, in rect: NSRect, leadingInset: CGFloat = 0, trailingInset: CGFloat = 0, maxValueWidth: CGFloat? = nil, titleGap: CGFloat = 6, titleAttributes: [NSAttributedString.Key: Any]? = nil) {
        drawSplitPair(title, value, layout: Self.splitLineLayout(value: value, in: rect, leadingInset: leadingInset, trailingInset: trailingInset, maxValueWidth: maxValueWidth, titleGap: titleGap, isRTL: isRTL), titleAttributes: titleAttributes)
    }
    func drawHeader(title: String, value: String, in rect: NSRect) {
        drawSplitPair(title, value, layout: Self.headerLayout(title: title, value: value, in: rect, titleAttributes: labelAttributes, valueAttributes: valueAttributes, isRTL: isRTL))
    }
    func drawReadoutSectionHeader(_ title: String, in frame: NSRect) -> (content: NSRect, firstLineY: CGFloat) {
        let content = contentRect(in: frame), top = content.minY + DS.Metrics.readoutSectionPadding
        drawText(title, in: NSRect(x: content.minX, y: top, width: content.width, height: DS.Metrics.readoutLineHeight), container: content, font: DS.Font.sectionHeader, color: DS.Color.secondaryLabel)
        return (content, top + DS.Metrics.readoutLineHeight)
    }
    static func peakPairLayout(left: (name: String, value: String), right: (name: String, value: String), in rect: NSRect) -> [(name: NSRect, value: NSRect)] {
        let items = [left, right], gap: CGFloat = 4, colGap: CGFloat = 8
        let nameWidths = items.map { TextDraw.width($0.name, font: DS.Font.body) }
        let valueWidths = items.map { TextDraw.width($0.value, font: DS.Font.blockLegendValue) }
        let naturals = items.indices.map { nameWidths[$0] + gap + valueWidths[$0] }
        let widths: [CGFloat]
        if naturals[0] + naturals[1] + colGap <= rect.width {
            widths = naturals
        } else {
            let budget = max(0, rect.width - colGap), half = budget / 2
            widths = naturals[0] <= half ? [naturals[0], max(0, budget - naturals[0])]
                : naturals[1] <= half ? [max(0, budget - naturals[1]), naturals[1]] : [half, half]
        }
        return items.indices.map { i in
            let colX = i == 0 ? rect.minX : max(rect.minX, rect.maxX - widths[i]), colW = widths[i]
            let valW = min(valueWidths[i], max(0, colW))
            let nameW = max(0, colW - valW - gap)
            return (name: NSRect(x: colX, y: rect.minY, width: nameW, height: rect.height),
                    value: NSRect(x: colX + colW - valW, y: rect.minY, width: valW, height: rect.height))
        }
    }

    func drawMirroredActivitySection(leftTitle: String, rightTitle: String, up: MetricRef, down: MetricRef, upRole: ColorRole, downRole: ColorRole, graph: MirroredGraphStyle, headerOffset: CGFloat, barsTop: CGFloat, barsHeight: CGFloat, peaksGap: CGFloat, in frame: NSRect) {
        let content = contentRect(in: frame), bars = NSRect(x: content.minX, y: content.minY + barsTop, width: content.width, height: max(0, barsHeight))
        let points: (MetricRef) -> [ChartPoint] = { [snapshot] in snapshot.reading(for: $0).primary.flatMap { $0.isAvailable ? $0.points : nil } ?? [] }
        drawMirroredActivity(left: (text(for: up), leftTitle, upRole), right: (text(for: down), rightTitle, downRole), in: content, headerY: content.minY + headerOffset, barsRect: bars, up: points(up), down: points(down), columns: DS.Metrics.usageTimelineColumns, style: graph, rule: .solid(thickness: 1), skipEmptyBars: true, useRawPairScale: true)
        let peaksRect = NSRect(x: content.minX, y: bars.maxY + peaksGap, width: content.width, height: 16)
        let peakPrefix = L10n.shared.text("history.peak")
        let leftItem = (name: "\(peakPrefix) \(leftTitle)", value: Self.peakText(for: snapshot.reading(for: up).primary))
        let rightItem = (name: "\(peakPrefix) \(rightTitle)", value: Self.peakText(for: snapshot.reading(for: down).primary))
        for (item, layout) in zip([leftItem, rightItem], Self.peakPairLayout(left: leftItem, right: rightItem, in: peaksRect)) {
            if layout.name.width > 0 { drawText(item.name, in: layout.name, container: peaksRect, font: DS.Font.body, color: DS.Color.secondaryLabel) }
            if layout.value.width > 0 { drawText(item.value, in: layout.value, container: peaksRect, font: DS.Font.blockLegendValue, edge: .trailing) }
        }
    }
    static func peakText(for series: ChartSeries?) -> String {
        guard let series, series.isAvailable, let peak = series.points.lazy.map(\.value).filter(\.isFinite).max() else { return MetricFormatter.missing }
        return MetricFormatter.shared.string(value: peak, format: series.display.format)
    }
    func drawLegendItem(_ item: PanelLegendItem, in rect: NSRect) {
        let size = DS.Metrics.legendDot
        drawDot(color: DS.Color.data(item.role), x: rect.minX, y: rect.midY - size / 2, size: size, container: rect)
        drawSplitLine(title: L10n.shared.text(item.title), value: text(for: item.value), in: rect, leadingInset: size + 5, maxValueWidth: max(0, rect.width * 0.5))
    }

    static func latestValue(in snapshot: AppSnapshot, ref: MetricRef) -> Double? { availableValue(snapshot.reading(for: ref).primary) }
    func latestValue(_ ref: MetricRef) -> Double? { Self.latestValue(in: snapshot, ref: ref) }
    func text(for ref: MetricRef) -> String { ReadingText.value(for: snapshot.reading(for: ref).primary) }
    func formatted(_ value: Double?, as format: MetricFormat) -> String { value.map { MetricFormatter.shared.string(value: $0, format: format) } ?? MetricFormatter.missing }
    func interfaceIORef(_ interface: String, direction: String) -> MetricRef { .local(BuiltinMetrics.networkInterfaceIO.name, attributes: ["direction": direction, "interface": interface]) }
    func sensorGroupSummary(_ group: PanelSensorGroup) -> (mean: String, peak: String) {
        let readings = group.members.map(\.value).compactMap(latestValue)
        return (formatted(readings.isEmpty ? nil : readings.reduce(0, +) / Double(readings.count), as: .temperature), formatted(readings.max(), as: .temperature))
    }
    func readoutValue(_ line: PanelReadout) -> String { readoutValue(line.value) { self.readoutValueText(line) } }
    private func readoutValue(_ ref: MetricRef, fallback: (() -> String)? = nil) -> String {
        [BuiltinMetrics.memoryPageIns.name, BuiltinMetrics.memoryPageOuts.name].contains(ref.name) ? (latestValue(ref).map(MetricFormatter.pageDelta) ?? MetricFormatter.missing) : (fallback?() ?? text(for: ref))
    }
    private func readoutSummary(_ pairs: [(DisplayText, String)]) -> String { pairs.map { "\(L10n.shared.text($0.0)) \($0.1)" }.joined(separator: " · ") }
    func accessibilityReading(for row: PanelRow) -> String {
        if case .volume(_, let available, _, _) = row.content { return volumeAvailableText(for: available) }
        if let ref = row.value { return text(for: ref) }
        return switch row.content {
        case .value, .volume, .volumeList, .interfaceList, .interfaceListWithBandwidth: ""
        case .coreRings(let legend): legend.map { text(for: $0.value) }.joined(separator: " · ")
        case .powerFlow(let total, _): text(for: total)
        case .composition(let items): readoutSummary(items.map { ($0.title, readoutValue($0.value)) })
        case .lines(let lines): readoutSummary(lines.map { ($0.title, readoutValue($0.value)) })
        case .swap(let used, let total): "\(text(for: used)) / \(text(for: total))"
        case .diskActivity(let read, let write, _): readoutSummary([(.localized("metric.disk.read"), text(for: read)), (.localized("metric.disk.write"), text(for: write))])
        case .interfaceBandwidth(let iface, _): readoutSummary([(.localized("panel.network.upload"), text(for: interfaceIORef(iface, direction: "transmit"))), (.localized("panel.network.download"), text(for: interfaceIORef(iface, direction: "receive")))])
        case .interfaceRow(_, _, let bsd): liveInterface(named: bsd)?.addresses.first?.text ?? ""
        case .networkCard(.location): snapshot.liveNetwork?.location ?? MetricFormatter.missing
        case .networkCard(.inactive): inactiveNames.joined(separator: ", ")
        case .networkCard(.addresses): networkAddresses.joined(separator: " ")
        case .networkCard(.publicIP): publicIPLines.joined(separator: " ")
        case .metrics(let refs): refs.map(text(for:)).joined(separator: " ")
        case .readouts(let lines): readoutSummary(lines.map { ($0.title, readoutValue($0)) })
        case .sensorReadings: readoutSummary(sensorLines().map { (.literal($0.title), readoutValue($0.ref)) })
        case .sensorGroups(let groups):
            readoutSummary(groups.map { group in
                let s = sensorGroupSummary(group)
                return (group.title, "\(s.mean) · \(s.peak)")
            })
        case .processes(let sort, _): samples(for: row).first.map { "\(Self.processPresentation(for: $0).displayName) \(processValue($0, sort: sort))" } ?? ""
        case .readWriteProcesses(_, let order):
            ProcessSample.topDisk(processes ?? [], order: order, count: 1).first.map {
                L10n.shared.text("panel.processes.readWrite", Self.processPresentation(for: $0).displayName, formatted($0.diskReadBytesPerSecond, as: .bytesPerSecond), formatted($0.diskWrittenBytesPerSecond, as: .bytesPerSecond))
            } ?? ""
        }
    }
}
