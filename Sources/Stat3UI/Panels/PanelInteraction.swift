import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

extension ModulePanelView {
    // MARK: - Line geometry, hover & activation

    private func readoutLineRect(in frame: NSRect, line: Int) -> NSRect {
        let c = contentRect(in: frame)
        return NSRect(x: c.minX, y: frame.minY + DS.Metrics.readoutSectionPadding + DS.Metrics.readoutLineHeight * CGFloat(line + 1), width: c.width, height: DS.Metrics.readoutLineHeight)
    }
    private func powerFlowLineRect(centerY: CGFloat, in frame: NSRect) -> NSRect {
        let c = contentRect(in: frame)
        return NSRect(x: c.minX, y: centerY - 8, width: c.width, height: 16)
    }
    private func powerFlowCenters(for components: [PanelLegendItem], in frame: NSRect) -> [CGFloat] {
        Self.powerFlowLabelCenters(values: components.map { max(0, latestValue($0.value) ?? 0) }, top: frame.minY + 44, height: DS.Metrics.powerFlowHeight, gap: DS.Metrics.powerFlowGap)
    }
    func lineRect(row index: Int, line: Int) -> NSRect {
        let frames = rowFrames
        guard frames.indices.contains(index) else { return .null }
        let frame = frames[index]
        switch rows[index].content {
        case .coreRings: return coreBarHitRect(index: line) ?? .null
        case .composition(let items): return stackedLineRect(rowFrame: frame, index: line, count: items.count)
        case .powerFlow(_, let components) where !components.isEmpty:
            let centers = powerFlowCenters(for: components, in: frame)
            return centers.indices.contains(line) ? powerFlowLineRect(centerY: centers[line], in: frame) : .null
        default: return readoutLineRect(in: frame, line: line)
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        syncHoverTrackingArea(&tracking, cachedBounds: &trackingBounds)
    }
    override func accessibilityChildren() -> [Any]? {
        rebuildAccessibilityRows()
        return accessibilityRows
    }
    func rebuildAccessibilityRows() {
        let frames = rowFrames
        guard let window else {
            accessibilityRows = []
            return
        }
        if accessibilityRows.count != rows.count {
            accessibilityRows = rows.indices.map { _ in
                let el = PanelRowAccessibilityElement()
                el.setAccessibilityRole(.button)
                el.setAccessibilityParent(self)
                return el
            }
        }
        let groups = resolvedGroups, removeTitle = (isEditing && groupFrames.count > 1) ? L10n.shared.text("settings.modules.hide") : nil
        for (index, row) in rows.enumerated() {
            let el = accessibilityRows[index], label = L10n.shared.text(row.title)
            el.setAccessibilityLabel(label)
            el.setAccessibilityValue(accessibilityReading(for: row))
            el.setAccessibilityHelp(isEditing ? nil : L10n.shared.text(row.opensCard ? "panel.row.openHelp" : "panel.row.noDetailHelp", label))
            el.setAccessibilityFrame(window.convertToScreen(convert(frames.indices.contains(index) ? frames[index] : .zero, to: nil)))
            if isEditing { el.onPress = nil }
            else { el.onPress = { [weak self] in self?.activateRow(index) } }
            if let removeTitle, groups.indices.contains(index) {
                let groupID = groups[index].groupID
                let remove: @MainActor @Sendable () -> Void = { [weak self] in self?.removeGroup(groupID) }
                el.onRemove = remove
                el.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: removeTitle) {
                    MainActor.assumeIsolated { remove() }
                    return true
                }])
            } else {
                el.onRemove = nil
                el.setAccessibilityCustomActions(nil)
            }
        }
    }

    override func mouseEntered(with event: NSEvent) { onPointerEntered?() }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = rowIndex(at: point) else {
            setHighlighted(row: nil)
            return previewTrend(nil)
        }
        if isEditing { return setHighlighted(row: index) }
        if let line = lineIndex(at: point, row: index) {
            setHighlighted(row: (model.module != .sensors || rows[index].id == "sensors.temperature") ? index : nil, line: line)
            return previewTrend(detailTarget(row: index, line: line))
        }
        let perLine: Bool = switch rows[index].content {
        case .readouts, .sensorReadings, .sensorGroups, .coreRings, .composition: true
        default: false
        }
        if perLine || model.module == .sensors {
            setHighlighted(row: nil)
            return previewTrend(nil)
        }
        setHighlighted(row: index)
        previewTrend(rows[index].opensCard ? detailTarget(row: index, line: nil) : nil)
    }
    func hoverHighlight(row index: Int) -> NSRect? {
        guard index == hoveredRow, rowFrames.indices.contains(index) else { return nil }
        guard let line = hoveredLine else { return model.module == .sensors ? nil : plateRect(for: index) }
        let box = lineRect(row: index, line: line)
        guard !box.isNull else { return nil }
        if case .coreRings = rows[index].content { return box }
        let isComp = if case .composition = rows[index].content { true } else { false }
        let pad: CGFloat = isComp ? 1 : 4
        return NSRect(x: sideInset, y: box.minY + pad, width: max(0, bounds.width - sideInset * 2), height: max(isComp ? 1 : 0, box.height - pad * 2))
    }
    func plateRect(for index: Int) -> NSRect {
        let frames = rowFrames
        guard frames.indices.contains(index) else { return .zero }
        let frame = frames[index], dx = DS.Metrics.popupCardGap, dy = DS.Metrics.popupCardGap / 2
        return NSRect(x: frame.minX + dx, y: frame.minY + dy, width: max(0, frame.width - dx * 2), height: max(0, frame.height - dy * 2))
    }
    func lineIndex(at point: NSPoint, row index: Int) -> Int? {
        let frames = rowFrames
        guard frames.indices.contains(index) else { return nil }
        let frame = frames[index], count: Int
        switch rows[index].content {
        case .coreRings:
            let bars = coreBarLayout()
            return bars.indices.first { Self.coreBarHitRect(at: $0, in: bars).contains(point) }.map { bars[$0].index }
        case .composition(let items): return items.indices.first { stackedLineRect(rowFrame: frame, index: $0, count: items.count).contains(point) }
        case .powerFlow(_, let components) where !components.isEmpty:
            let centers = powerFlowCenters(for: components, in: frame)
            return centers.indices.first { powerFlowLineRect(centerY: centers[$0], in: frame).contains(point) }
        case .readouts(let lines): count = lines.count
        case .sensorReadings: count = sensorLines().count
        case .sensorGroups(let groups): count = sensorGroupLineCount(groups)
        default: return nil
        }
        return (0..<count).first { readoutLineRect(in: frame, line: $0).contains(point) }
    }
    func rowFrame(_ index: Int) -> NSRect { rowFrames[index] }
    func rowIndex(at point: NSPoint) -> Int? { rowFrames.firstIndex { $0.contains(point) } }
    func detailTarget(row index: Int, line: Int?) -> PanelDetailTarget? {
        let row = rows[index]
        if let line { return lineDetailTarget(row: row, line: line) }
        if row.isInterfaceRow { return PanelDetailTarget(title: L10n.shared.text(row.title), refs: row.detail, scaleMaximum: row.scaleMaximum, interface: interfaceInfo(of: row)) }
        guard row.hasDetail || row.isUptimeRow else { return nil }
        let chart: HistoryChartKind = if case .diskActivity(_, _, let graph) = row.content { .mirroredBars(graph) } else { row.detail.count > 1 ? .stackedBars : .bars }
        let limitMetric: MetricName? = row.id == "memory.composition" ? BuiltinMetrics.memoryLimit.name : row.id == "memory.swap" ? BuiltinMetrics.memorySwapLimit.name : nil
        let dynamicScale = limitMetric.flatMap { latestValue(.local($0)) }.flatMap { $0 > 0 ? $0 : nil }
        return PanelDetailTarget(
            title: row.id == "memory.composition" ? L10n.shared.text("popup.memory") : L10n.shared.text(row.title), refs: row.detail,
            scaleMaximum: dynamicScale ?? row.scaleMaximum, usage: Self.volumeUsage(of: row), mountPoint: Self.mountPoint(of: row),
            isUptime: row.isUptimeRow, showsDiskTotals: row.id == "disk.activity", chart: chart, scaleHeader: row.id == "sensors.temperature"
        )
    }
    private func lineDetailTarget(row: PanelRow, line: Int) -> PanelDetailTarget? {
        func make(_ title: String, _ refs: [MetricRef], max: Double? = nil, scaleHeader: Bool = false) -> PanelDetailTarget {
            PanelDetailTarget(title: title, refs: refs, scaleMaximum: max, chart: .bars, scaleHeader: scaleHeader)
        }
        switch row.content {
        case .readouts(let lines) where lines.indices.contains(line):
            return make(L10n.shared.text(lines[line].title), lines[line].detail, max: lines[line].scaleMaximum, scaleHeader: row.id == "sensors.temperature")
        case .sensorReadings(let scaleMaximum):
            let lines = sensorLines()
            return lines.indices.contains(line) ? make(lines[line].title, [lines[line].ref], max: scaleMaximum, scaleHeader: true) : nil
        case .sensorGroups(let groups):
            let lines = sensorGroupLines(groups)
            guard lines.indices.contains(line), let m = lines[line].member else { return nil }
            return make(L10n.shared.text(m.title), m.detail, max: m.scaleMaximum, scaleHeader: true)
        case .powerFlow(_, let items) where items.indices.contains(line): return make(L10n.shared.text(items[line].title), [items[line].value])
        case .coreRings where coreReadings.indices.contains(line):
            let r = coreReadings[line]
            var attrs: MetricAttributes = ["cpu": String(r.index)]
            if let cluster = r.cluster { attrs["cluster"] = cluster.rawValue }
            return make(L10n.shared.text("panel.core.numbered", count: r.index + 1), [.local(BuiltinMetrics.cpuCoreUtilization.name, attributes: attrs)], max: 1)
        case .composition(let items) where items.indices.contains(line): return make(L10n.shared.text(items[line].title), [items[line].value])
        default: return nil
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard !pointerIsInside else { return }
        setHighlighted(row: nil)
        guard !isEditing else { return }
        previewTrend(nil)
        onPointerExited?()
    }
    func activateRow(_ index: Int, line: Int? = nil) {
        guard !isEditing, rows.indices.contains(index) else { return }
        let row = rows[index]
        if row.isProcessTable { return onOpenProcess?() ?? () }
        if case .networkCard(.publicIP) = row.content, !publicIPEnabled { return onOpenNetworkSettings?() ?? () }
        if toggleSensorGroupIfHeader(row: index, line: line, toggleFocusedWhenNil: false) { return }
        if row.opensCard || line != nil { activateDetail(row: index, line: line) }
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditing {
            if let id = badgeGroup(at: point) { return removeGroup(id) }
            if let index = rowIndex(at: point) { (pressRow, pressPoint, draggingGroup) = (index, point, nil) }
            return
        }
        if let index = rowIndex(at: point) { activateRow(index, line: lineIndex(at: point, row: index)) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard isEditing, let index = pressRow else { return }
        let point = convert(event.locationInWindow, from: nil)
        if draggingGroup == nil {
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 4 else { return }
            let groups = resolvedGroups
            guard groups.indices.contains(index) else { return pressRow = nil }
            (draggingGroup, hoveredRow, hoveredLine) = (groups[index].groupID, nil, nil)
        }
        moveDraggedGroup(to: insertionIndex(atY: point.y))
    }
    override func mouseUp(with event: NSEvent) {
        guard isEditing, pressRow != nil else { return }
        let dragged = draggingGroup != nil
        (pressRow, draggingGroup) = (nil, nil)
        guard dragged else { return }
        onPanelRowsChange?(editingOrder, Array(editingHidden))
        needsDisplay = true
    }

    // MARK: - In-place row arrangement & library drops

    private var catalogRowIDs: [String] { PanelCatalog.rows(for: model.module, sensorModel: Sysctl.modelIdentifier()).map(\.id) }
    private var producibleRowIDs: Set<String> { Set(model.rows.map(\.id)) }

    func beginEditing(order: [String], hidden: Set<String>) {
        let known = catalogRowIDs
        (editingOrder, editingHidden, isEditing, hoveredRow, hoveredLine) = (CatalogFilter.sanitized(order, known: known), hidden.intersection(known), true, nil, nil)
        resetArrangementDragState(forceRedraw: true)
    }
    func endEditing() {
        guard isEditing else { return resetArrangementDragState() }
        (isEditing, editingOrder, editingHidden, hoveredRow, hoveredLine) = (false, [], [], nil, nil)
        resetArrangementDragState(forceRedraw: true)
    }
    func resetArrangementDragState(forceRedraw: Bool = false) {
        let hadState = pressRow != nil || draggingGroup != nil || libraryDropInsertion != nil
        (pressRow, pressPoint, draggingGroup, libraryDropInsertion) = (nil, .zero, nil, nil)
        if hadState || forceRedraw { needsDisplay = true }
    }
    private func clearLibraryDropInsertion() {
        if libraryDropInsertion != nil { (libraryDropInsertion, needsDisplay) = (nil, true) }
    }
    private func canAcceptLibraryRow(_ payload: ControlLibraryDragPayload) -> Bool {
        isEditing && payload.kind == .row && producibleRowIDs.contains(payload.id)
    }
    var groupFrames: [(id: String, rect: NSRect)] {
        let frames = rowFrames, groups = resolvedGroups
        guard frames.count == groups.count else { return [] }
        var result: [(id: String, rect: NSRect)] = [], byID: [String: Int] = [:]
        for (frame, group) in zip(frames, groups) {
            if let slot = byID[group.groupID] { result[slot].rect = result[slot].rect.union(frame) }
            else {
                byID[group.groupID] = result.count
                result.append((group.groupID, frame))
            }
        }
        return result
    }
    func editingRowFrame(for frame: NSRect) -> NSRect { mirror(NSRect(x: frame.minX, y: frame.minY, width: max(1, frame.width - 24), height: frame.height), in: frame) }
    func badgeRect(for rect: NSRect) -> NSRect { mirror(NSRect(x: rect.maxX - 23, y: rect.minY + 5, width: 17, height: 17), in: rect) }
    func drawArrangementOverlay() {
        let groups = groupFrames
        if let insertion = libraryDropInsertion {
            let y = groups.indices.contains(insertion) ? groups[insertion].rect.minY : (groups.last?.rect.maxY ?? 0)
            drawHairline(x: sideInset, y: max(0, y - 1), width: bounds.width - sideInset * 2, height: 2, color: DS.Color.data(.primary))
        }
        if let draggingGroup, let group = groups.first(where: { $0.id == draggingGroup }) {
            fillRounded(group.rect.insetBy(dx: 3, dy: 1), radius: 5, color: DS.Color.ink(0.098))
        }
        guard groups.count > 1 else { return }
        for group in groups {
            let rect = badgeRect(for: group.rect)
            Schematic.dot(in: rect, color: DS.Color.ink(0.55))
            drawHairline(x: rect.minX + 4.5, y: rect.midY - 0.75, width: rect.width - 9, height: 1.5, color: DS.Color.onDarkInk)
        }
    }
    func badgeGroup(at point: NSPoint) -> String? {
        let groups = groupFrames
        return isEditing && groups.count > 1 ? groups.first { badgeRect(for: $0.rect).contains(point) }?.id : nil
    }
    func removeGroup(_ id: String) {
        let groups = groupFrames
        guard isEditing, groups.count > 1, groups.contains(where: { $0.id == id }) else { return }
        editingHidden.insert(id)
        (hoveredRow, hoveredLine) = (nil, nil)
        commitRowEdit()
    }
    func insertionIndex(atY y: CGFloat) -> Int { groupFrames.firstIndex { y < $0.rect.midY } ?? groupFrames.count }
    func moveDraggedGroup(to insertion: Int) {
        guard let id = draggingGroup else { return }
        reorderVisible(id, to: insertion, allowInsert: false)
        needsDisplay = true
    }
    func insertLibraryRow(_ id: String, at insertion: Int?) {
        guard isEditing, producibleRowIDs.contains(id) else { return }
        let preDropVisible = groupFrames.map(\.id)
        editingHidden.remove(id)
        if let insertion { reorderVisible(id, to: insertion, allowInsert: true, visible: preDropVisible) }
        commitRowEdit()
    }
    /// Rewrites drawn order into `editingOrder` while preserving slots of hidden/empty groups.
    private func reorderVisible(_ id: String, to insertion: Int, allowInsert: Bool, visible initialVisible: [String]? = nil) {
        var visible = initialVisible ?? groupFrames.map(\.id)
        let target: Int
        if let current = visible.firstIndex(of: id) {
            visible.remove(at: current)
            target = insertion > current ? insertion - 1 : insertion
        } else if allowInsert { target = insertion } else { return }
        visible.insert(id, at: clamp(target, 0, visible.count))
        let updated = CatalogFilter.splicing(visibleOrder: visible, into: editingOrder)
        if updated != editingOrder { editingOrder = updated }
    }
    private func commitRowEdit() {
        needsDisplay = true
        onPanelRowsChange?(editingOrder, Array(editingHidden))
        onSizeChange?()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let payload = ControlLibraryPasteboard.payload(from: sender), canAcceptLibraryRow(payload) else {
            clearLibraryDropInsertion()
            return []
        }
        (libraryDropInsertion, needsDisplay) = (insertionIndex(atY: convert(sender.draggingLocation, from: nil).y), true)
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearLibraryDropInsertion() }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { clearLibraryDropInsertion() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        ControlLibraryPasteboard.payload(from: sender).map { acceptLibraryRowDrop($0, at: convert(sender.draggingLocation, from: nil)) } ?? {
            clearLibraryDropInsertion()
            return false
        }()
    }
    @discardableResult
    func acceptLibraryRowDrop(_ payload: ControlLibraryDragPayload, at point: NSPoint) -> Bool {
        defer { clearLibraryDropInsertion() }
        guard canAcceptLibraryRow(payload) else { return false }
        insertLibraryRow(payload.id, at: insertionIndex(atY: point.y))
        return true
    }
}
