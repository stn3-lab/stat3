import AppKit
import Stat3Charts
import Stat3Model
import Stat3Sources

extension ModulePanelView {
    // MARK: - CPU

    struct CoreReading { let index: Int, value: Double, cluster: CoreCluster?, isAvailable: Bool }

    private static let coreLabelParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        (style.alignment, style.lineBreakMode) = (.center, .byClipping)
        return style
    }()

    var coreReadings: [CoreReading] {
        if let cachedCoreReadings { return cachedCoreReadings }
        let readings = snapshot.series.compactMap { s -> CoreReading? in
            guard s.key.metric.source == "local", s.key.metric.name == BuiltinMetrics.cpuCoreUtilization.name,
                  let index = s.key.attributes["cpu"].flatMap(Int.init), let latest = s.latest else { return nil }
            return CoreReading(index: index, value: latest.value,
                               cluster: s.key.attributes["cluster"].flatMap(CoreCluster.init(rawValue:)), isAvailable: s.isAvailable)
        }.sorted { $0.index < $1.index }
        cachedCoreReadings = readings
        return readings
    }
    /// The share one core's bar lights. Stale cores stay unlit (R5).
    func coreRingFraction(index: Int) -> Double? {
        coreReadings.indices.contains(index) ? (coreReadings[index].isAvailable ? coreReadings[index].value : 0) : nil
    }
    func groupsWithPreviousRow(_ index: Int) -> Bool { index > 0 && rows[index].id == "cpu.uptime" && rows[index - 1].id == "cpu.load" }
    private func coreBars(in frame: NSRect, readings: [CoreReading]) -> (content: NSRect, top: CGFloat, bars: [CoreBar]) {
        let content = contentRect(in: frame), top = content.minY + DS.Metrics.coreBarSectionPadding
        return (content, top, CoreBarLayout.bars(in: NSRect(x: content.minX, y: top, width: content.width, height: DS.Metrics.coreBarHeight), clusters: readings.map(\.cluster)))
    }
    func coreBarLayout() -> [CoreBar] {
        let frames = rowFrames
        guard let rowIndex = rows.firstIndex(where: { if case .coreRings = $0.content { true } else { false } }),
              frames.indices.contains(rowIndex) else { return [] }
        return coreBars(in: frames[rowIndex], readings: coreReadings).bars
    }
    static func coreBarHitRect(at pos: Int, in bars: [CoreBar]) -> NSRect {
        let bar = bars[pos].bar, left = pos > 0 ? max(0, bar.minX - bars[pos - 1].bar.maxX) : nil
        let right = pos + 1 < bars.count ? max(0, bars[pos + 1].bar.minX - bar.maxX) : nil
        let fallback = left ?? right ?? DS.Metrics.coreBarGap
        let padL = min(DS.Metrics.coreBarGap, left ?? fallback) / 2, padR = min(DS.Metrics.coreBarGap, right ?? fallback) / 2
        return NSRect(x: bar.minX - padL, y: bar.minY, width: bar.width + padL + padR, height: bar.height + DS.Metrics.coreBarLabelHeight)
    }
    func coreBarHitRect(index: Int) -> NSRect? {
        let bars = coreBarLayout()
        return bars.firstIndex { $0.index == index }.map { Self.coreBarHitRect(at: $0, in: bars) }
    }
    static func shouldDrawCoreLabels(barWidth: CGFloat, labels: [String]) -> Bool {
        barWidth > 0 && !labels.isEmpty && labels.allSatisfy { TextDraw.size($0, font: DS.Font.coreBarLabel).width <= barWidth }
    }
    func drawCoreRings(_ legend: [PanelLegendItem], in frame: NSRect) {
        let readings = coreReadings, (content, top, bars) = coreBars(in: frame, readings: readings)
        var ordinals: [CoreCluster: Int] = [:]
        let labels: [String] = bars.map { item in
            let reading = readings[item.index]
            drawCoreBar(item.bar, value: reading.isAvailable ? reading.value : 0, role: role(for: reading.cluster))
            if let cluster = reading.cluster { ordinals[cluster, default: 0] += 1 }
            return CoreBarLayout.label(index: item.index, cluster: reading.cluster, ordinal: reading.cluster.flatMap { ordinals[$0] } ?? 0, total: readings.count)
        }
        if let first = bars.first, Self.shouldDrawCoreLabels(barWidth: first.label.width, labels: labels) {
            let attrs: [NSAttributedString.Key: Any] = [.font: DS.Font.coreBarLabel, .foregroundColor: DS.Color.tertiaryLabel, .paragraphStyle: Self.coreLabelParagraph]
            for (item, label) in zip(bars, labels) { (label as NSString).draw(in: item.label, withAttributes: attrs) }
        }
        var y = top + DS.Metrics.coreBarHeight + DS.Metrics.coreBarLabelHeight
        for item in legend {
            drawLegendItem(item, in: NSRect(x: content.minX, y: y, width: content.width, height: DS.Metrics.legendLineHeight))
            y += DS.Metrics.legendLineHeight
        }
        if readings.isEmpty {
            drawText(MetricFormatter.missing, in: NSRect(x: content.minX, y: content.minY + 8, width: 60, height: 16), container: content, font: DS.Font.blockLegendValue)
        }
    }
    func drawCoreBar(_ rect: NSRect, value: Double, role: ColorRole) {
        let fraction = unitClamp(value), style = DS.chartStyle, radius: CGFloat = style == .fineTicks ? 1 : 0.7
        let segments = CoreBarLayout.segmentRects(in: rect, style: style)
        segments.forEach { fillRounded($0, radius: radius, color: DS.Color.ink(0.10)) }
        guard fraction > 0 else { return }
        segments.prefix(max(1, min(segments.count, Int((fraction * Double(segments.count)).rounded()))))
            .forEach { fillRounded($0, radius: radius, color: DS.Color.data(role)) }
    }
    func role(for cluster: CoreCluster?) -> ColorRole { cluster == .efficiency ? .secondary : .primary }

    // MARK: - Memory

    func drawComposition(_ items: [PanelCompositionItem], in frame: NSRect) {
        drawStackedLines(items, in: frame) { item, rect in
            drawDot(color: item.role.map(DS.Color.data) ?? DS.Color.ink(0.35), x: rect.minX + 2, y: rect.midY - 3, size: 6, container: rect)
            drawSplitLine(title: L10n.shared.text(item.title), value: text(for: item.value), in: rect, leadingInset: 12, maxValueWidth: rect.width * 0.5, titleGap: 4)
        }
    }
    func drawLines(_ lines: [PanelReadout], in frame: NSRect) {
        drawStackedLines(lines, in: frame) { line, rect in
            drawSplitLine(title: L10n.shared.text(line.title), value: readoutValue(line), in: rect, maxValueWidth: rect.width * 0.6)
        }
    }
    @discardableResult
    func drawSwap(title: String, used: MetricRef, total: MetricRef, in frame: NSRect) -> Bool {
        let content = contentRect(in: frame), bar = NSRect(x: content.minX, y: content.minY + 24, width: content.width, height: 6)
        let pair = latestValue(used).flatMap { u in latestValue(total).flatMap { $0 > 0 ? (used: u, total: $0) : nil } }
        let reading = pair.map { "\(formatted($0.used, as: .bytes)) / \(formatted($0.total, as: .bytes))" } ?? MetricFormatter.missing
        drawSplitLine(title: title, value: reading, in: NSRect(x: content.minX, y: content.minY + 4, width: content.width, height: 16), maxValueWidth: 140)
        fillRounded(bar, radius: 3, color: DS.Color.ringTrack)
        guard let pair, case let fraction = unitClamp(pair.used / pair.total), fraction > 0 else { return false }
        fillRounded(mirror(NSRect(x: bar.minX, y: bar.minY, width: bar.width * fraction, height: bar.height), in: bar), radius: 3, color: DS.Color.data(.accent))
        return true
    }

    // MARK: - Disk

    func volumeRows(volumeClass: VolumeClass) -> [PanelRow] {
        var seen = Set<String>(), result: [(row: PanelRow, mount: String)] = []
        for series in snapshot.series where series.key.metric.source == "local" && series.key.metric.name == BuiltinMetrics.diskVolumeUtilization.name {
            guard let mount = series.key.attributes["mount"], seen.insert(mount).inserted,
                  (snapshot.volumeClasses[mount] ?? .local) == volumeClass else { continue }
            let volume = series.key.attributes["volume"] ?? mount, attrs: MetricAttributes = ["volume": volume, "mount": mount]
            let util = MetricRef.local(BuiltinMetrics.diskVolumeUtilization.name, attributes: attrs)
            let avail = MetricRef.local(BuiltinMetrics.diskVolumeAvailable.name, attributes: attrs)
            result.append((PanelRow(id: "disk.volume.\(mount)", title: .literal(volume), value: util, detail: [util],
                                    content: .volume(utilization: util, available: avail, usage: Self.volumeUsage(in: snapshot, mount: mount), mountPoint: mount)), mount))
        }
        let bootFirst = result.enumerated()
            .sorted { ($0.element.mount == "/") == ($1.element.mount == "/") ? $0.offset < $1.offset : $0.element.mount == "/" }
            .map(\.element)
        return CatalogFilter.apply(bootFirst, order: settings?.volumeOrder ?? [], hidden: settings?.hiddenVolumes ?? [], id: \.mount).map(\.row)
    }
    static func volumeUsage(in snapshot: AppSnapshot, mount: String) -> VolumeUsage? {
        let latest: (BuiltinMetric) -> Double? = { latestValue(in: snapshot, ref: .local($0.name, attributes: ["mount": mount])) }
        let bytes: (Double) -> UInt64 = { $0.isFinite && $0 > 0 ? UInt64(min($0, Double(UInt64.max).nextDown).rounded()) : 0 }
        guard let used = latest(BuiltinMetrics.diskVolumeUsed), let avail = latest(BuiltinMetrics.diskVolumeAvailable),
              used.isFinite, avail.isFinite, used >= 0, avail >= 0, (used + avail).isFinite, used + avail > 0 else { return nil }
        let availBytes = bytes(avail)
        let purgeable = latest(BuiltinMetrics.diskVolumePurgeable).flatMap { $0.isFinite && $0 >= 0 ? min(bytes($0), availBytes) : nil }
        return VolumeUsage(totalBytes: bytes(used + avail), purgeableBytes: purgeable, availableBytes: availBytes - (purgeable ?? 0))
    }
    static func volumePercentText(for fraction: Double?) -> String { fraction.map { String(format: "%.0f", $0 * 100) } ?? MetricFormatter.missing }
    static func volumeUsage(of row: PanelRow) -> VolumeUsage? { if case .volume(_, _, let usage, _) = row.content { usage } else { nil } }
    static func mountPoint(of row: PanelRow) -> String? { if case .volume(_, _, _, let mount) = row.content { mount } else { nil } }
    func volumeAvailableText(for ref: MetricRef) -> String {
        let reading = text(for: ref)
        return reading == MetricFormatter.missing ? reading : L10n.shared.text("panel.disk.available", reading)
    }
    func drawVolumeRow(utilization: MetricRef, available: MetricRef, activity: VolumeActivity?, in frame: NSRect) {
        let content = contentRect(in: frame), size = DS.Metrics.diskRing, dot = DS.Metrics.activityDot
        let ltrRing = NSRect(x: content.minX, y: content.midY - size / 2, width: size, height: size)
        let series = snapshot.reading(for: utilization).primary, textX = ltrRing.maxX + 10
        let name = utilization.attributes?["mount"] != nil ? (series?.key.attributes["volume"] ?? MetricFormatter.missing) : MetricFormatter.missing
        drawVolumeRow(
            ring: ltrRing, fraction: series.flatMap { RingScale.fraction(for: $0) }, name: name, detail: volumeAvailableText(for: available),
            textX: textX, textWidth: max(0, content.maxX - dot - 6 - textX), titleY: content.minY + 1,
            detailY: content.minY + 16, activity: activity, activityX: content.maxX - dot, dotY: (content.midY - dot - 2, content.midY + 2), container: content
        )
    }

    // MARK: - Network

    func interfaceRow(_ interface: NetworkInterfaceInfo) -> PanelRow {
        PanelRow(id: "network.interface.\(interface.name)", title: .literal(interface.displayName), value: nil,
                 content: .interfaceRow(name: interface.displayName, symbol: Self.symbol(for: interface), bsdName: interface.name))
    }
    func liveInterface(named bsdName: String) -> NetworkInterfaceInfo? { snapshot.liveNetwork?.interfaces.first { $0.name == bsdName } }
    func interfaceInfo(of row: PanelRow) -> NetworkInterfaceInfo? {
        if case .interfaceRow(_, _, let bsdName) = row.content { liveInterface(named: bsdName) } else { nil }
    }
    private func filteredInterfaces(_ list: [NetworkInterfaceInfo]) -> [NetworkInterfaceInfo] {
        CatalogFilter.apply(list, order: settings?.interfaceOrder ?? [], hidden: settings?.hiddenInterfaces ?? [], id: \.name)
    }
    func visibleInterfaces() -> [NetworkInterfaceInfo] { filteredInterfaces(snapshot.liveNetwork?.connected ?? []) }
    var inactiveNames: [String] { filteredInterfaces(snapshot.liveNetwork?.inactive ?? []).map(\.displayName) }
    var publicIPEnabled: Bool { settings?.showsPublicIP == true }
    var networkAddresses: [String] {
        let filter = settings?.addressFilter ?? .default
        return visibleInterfaces().flatMap { $0.addresses.filter { filter.shows($0.kind) }.map(\.text) }
    }
    var publicIPLines: [String] {
        guard publicIPEnabled else { return [L10n.shared.text("panel.network.publicIP.disabled")] }
        guard let addresses = snapshot.publicIP else { return [MetricFormatter.missing] }
        let filter = settings?.addressFilter ?? .default
        let found = [filter.publicIPv4 ? addresses.ipv4 : nil, filter.publicIPv6 ? addresses.ipv6 : nil].compactMap { $0 }
        return found.isEmpty ? [L10n.shared.text(addresses.isEmpty ? "panel.network.publicIP.failed" : "panel.network.publicIP.hidden")] : found
    }
    static func symbol(for interface: NetworkInterfaceInfo) -> NetworkInterfaceSymbol {
        if interface.isWiFi { return .wifi }
        if interface.isVPN { return .other }
        let name = interface.displayName.lowercased()
        return ["ethernet", "thunderbolt", "lan"].contains(where: name.contains) ? .ethernet : .other
    }
    func drawInterfaceRow(name: String, symbol: NetworkInterfaceSymbol, in frame: NSRect) {
        let content = contentRect(in: frame), size: CGFloat = 11, gap: CGFloat = 5
        let symbolName = switch symbol {
        case .wifi: "wifi"
        case .ethernet: "cable.connector.horizontal"
        case .other: "network"
        }
        Self.drawSymbol(symbolName, in: mirror(NSRect(x: content.minX, y: content.midY - size / 2, width: size, height: size), in: content),
                        color: DS.Color.label, pointSize: size, fitAspect: true)
        drawText(name, in: NSRect(x: content.minX + size + gap, y: content.midY - 8, width: content.width - size - gap, height: 16), container: content, font: DS.Font.body)
    }
    func drawTitledLines(title: String, lines: [String], in frame: NSRect) {
        let content = contentRect(in: frame)
        drawText(title, in: NSRect(x: content.minX, y: content.minY + 4, width: content.width, height: 16), container: content, font: DS.Font.body)
        for (index, line) in lines.enumerated() {
            drawText(line, in: NSRect(x: content.minX, y: content.minY + 22 + CGFloat(index) * 14.5, width: content.width, height: 15),
                     container: content, font: DS.Font.blockLegendValue)
        }
    }

    // MARK: - Sensors & Power

    struct SensorLine { let ref: MetricRef, title: String }

    func readoutsHeight(count: Int) -> CGFloat { DS.Metrics.readoutSectionPadding * 2 + CGFloat(count + 1) * DS.Metrics.readoutLineHeight }
    func sensorLines() -> [SensorLine] {
        if let cachedSensorLines { return cachedSensorLines }
        let sorted: [SensorLine] = snapshot.series.compactMap { s in
            guard s.key.metric.source == "local", s.key.metric.name == BuiltinMetrics.temperature.name, let key = s.key.attributes["sensor"] else { return nil }
            return SensorLine(ref: .local(BuiltinMetrics.temperature.name, attributes: ["sensor": key]), title: key)
        }.sorted { $0.title < $1.title }
        let filtered = CatalogFilter.apply(sorted, order: settings?.sensorOrder ?? [], hidden: settings?.hiddenSensors ?? [], id: \.title)
        let cap = settings?.temperatureRows ?? 0, lines = cap > 0 ? Array(filtered.prefix(cap)) : filtered
        cachedSensorLines = lines
        return lines
    }

    /// Shared vertical centres for power-flow branch labels (used by both drawing and hover hit-testing).
    static func powerFlowLabelCenters(values: [Double], top: CGFloat, height: CGFloat, gap: CGFloat) -> [CGFloat] {
        guard !values.isEmpty else { return [] }
        let sum = values.reduce(0, +)
        var centers: [CGFloat] = [], y = top
        for value in values {
            let segment = max(0, height * (sum > 0 ? max(0, value) / sum : 0))
            centers.append(segment > 0 ? y + segment / 2 : y)
            if segment > 0 { y += segment + gap }
        }
        let totalGap = gap * CGFloat(max(0, values.count - 1))
        let lowest = top + height + totalGap - 7, highest = top + 7
        let step = centers.count > 1 ? min(DS.Metrics.powerFlowLabelSpacing, max(0, lowest - highest) / CGFloat(centers.count - 1)) : DS.Metrics.powerFlowLabelSpacing
        for i in centers.indices.dropFirst() { centers[i] = max(centers[i], centers[i - 1] + step) }
        if let last = centers.last, last > lowest { centers = centers.map { $0 - (last - lowest) } }
        if let first = centers.first, first < highest { centers = centers.map { $0 + (highest - first) } }
        return centers
    }

    func drawReadouts(title: String, lines: [PanelReadout], in frame: NSRect) {
        let (content, firstY) = drawReadoutSectionHeader(title, in: frame), lineH = DS.Metrics.readoutLineHeight
        guard !lines.isEmpty else {
            return drawText(MetricFormatter.missing, in: NSRect(x: content.minX, y: firstY, width: 60, height: lineH),
                            container: content, font: DS.Font.blockLegendValue, edge: .leading)
        }
        for (index, line) in lines.enumerated() {
            drawReadout(line, in: NSRect(x: content.minX, y: firstY + CGFloat(index) * lineH, width: content.width, height: lineH))
        }
    }
    func sensorGroupLineCount(_ groups: [PanelSensorGroup]) -> Int { groups.reduce(0) { $0 + 1 + (expandedSensorGroups.contains($1.id) ? $1.members.count : 0) } }
    func sensorGroupLines(_ groups: [PanelSensorGroup]) -> [(group: PanelSensorGroup, member: PanelReadout?)] {
        groups.flatMap { g in [(g, nil)] + (expandedSensorGroups.contains(g.id) ? g.members.map { (g, $0) } : []) }
    }
    func toggleSensorGroup(_ id: String) {
        if expandedSensorGroups.remove(id) == nil { expandedSensorGroups.insert(id) }
        onSizeChange?()
        (needsLayout, needsDisplay) = (true, true)
    }
    func drawSensorGroups(title: String, groups: [PanelSensorGroup], in frame: NSRect) {
        let (content, firstY) = drawReadoutSectionHeader(title, in: frame), indent = DS.Metrics.readoutGaugeSize + 5, lineH = DS.Metrics.readoutLineHeight
        for (i, entry) in sensorGroupLines(groups).enumerated() {
            let y = firstY + CGFloat(i) * lineH
            if let member = entry.member { drawReadout(member, in: mirror(NSRect(x: content.minX + indent, y: y, width: content.width - indent, height: lineH), in: content)) }
            else { drawSensorGroup(entry.group, expanded: expandedSensorGroups.contains(entry.group.id), in: NSRect(x: content.minX, y: y, width: content.width, height: lineH)) }
        }
    }
    static func sensorGroupDisclosureRect(in rect: NSRect, isRTL: Bool) -> NSRect { TextDraw.flipRect(NSRect(x: rect.minX + 2, y: rect.minY + (rect.height - 16) / 2, width: 8, height: 16), in: rect, isRTL: isRTL) }
    func drawSensorGroup(_ group: PanelSensorGroup, expanded: Bool, in rect: NSRect) {
        let s = sensorGroupSummary(group), box = Self.sensorGroupDisclosureRect(in: rect, isRTL: isRTL)
        let pts: [(CGFloat, CGFloat)] = expanded ? [(0, 5.5), (8, 5.5), (4, 10.5)] : (isRTL ? [(7, 3), (2, 7), (7, 11)] : [(1, 3), (6, 7), (1, 11)])
        let mark = NSBezierPath()
        mark.move(to: NSPoint(x: box.minX + pts[0].0, y: box.minY + pts[0].1))
        pts.dropFirst().forEach { mark.line(to: NSPoint(x: box.minX + $0.0, y: box.minY + $0.1)) }
        mark.close()
        DS.Color.secondaryLabel.setFill()
        mark.fill()
        drawSplitLine(title: L10n.shared.text(group.title), value: L10n.shared.text("panel.sensors.groupSummary", s.mean, s.peak), in: rect, leadingInset: 13, maxValueWidth: rect.width * 0.65)
    }
    static func readoutGaugeRect(in rect: NSRect, isRTL: Bool) -> NSRect {
        let side = DS.Metrics.readoutGaugeSize
        return TextDraw.flipRect(NSRect(x: rect.maxX - side, y: rect.midY - side / 2, width: side, height: side), in: rect, isRTL: isRTL)
    }
    func drawReadout(_ line: PanelReadout, in rect: NSRect) {
        let gauge = line.fraction == nil ? 0 : DS.Metrics.readoutGaugeSize + 5
        drawSplitLine(title: L10n.shared.text(line.title), value: readoutValueText(line), in: rect, trailingInset: gauge, maxValueWidth: rect.width * 0.6)
        if let fraction = line.fraction { drawSingleDial(in: Self.readoutGaugeRect(in: rect, isRTL: isRTL), fraction: gaugeFraction(fraction, line: line), role: .accent) }
    }
    func readoutValueText(_ line: PanelReadout) -> String {
        if snapshot.reading(for: [line.value]).primary?.isAvailable != true, snapshot.unavailableReason(for: line.value) == .notMonitored {
            return L10n.shared.text("state.notMonitored")
        }
        let value = text(for: line.value)
        return (value != MetricFormatter.missing && line.value.name == BuiltinMetrics.fanSpeed.name) ? L10n.shared.text("panel.fan.rpm", value) : value
    }
    /// Share a readout gauge fills. Stale or unavailable series return `nil` (R5).
    func gaugeFraction(_ ref: MetricRef, line: PanelReadout) -> Double? {
        let maxVal = line.scaleMaximum ?? 1
        return maxVal > 0 ? latestValue(ref).map { unitClamp($0 / maxVal) } : nil
    }

    static func powerPeakShare(total: Double?, points: [ChartPoint]) -> Double {
        guard let total, total.isFinite else { return 0 }
        let peak = max(total, points.lazy.map(\.value).filter(\.isFinite).max() ?? 0)
        return peak.isFinite && peak > 0 ? unitClamp(total / peak) : 0
    }

    static func powerFlowColumns(in content: NSRect, isRTL: Bool) -> (rail: NSRect, mid: NSRect, split: NSRect, labels: NSRect) {
        let bar = DS.Metrics.powerFlowBarWidth
        let railX = content.minX, splitX = content.maxX - 88 - 5 - bar
        let midX = content.minX + (bar + (splitX - content.minX)) / 2, labelX = splitX + bar + 5
        func col(_ x: CGFloat, _ w: CGFloat) -> NSRect {
            TextDraw.flipRect(NSRect(x: x, y: content.minY, width: w, height: content.height), in: content, isRTL: isRTL)
        }
        return (col(railX, bar), col(midX, bar), col(splitX, bar), col(labelX, content.maxX - labelX))
    }

    func drawPowerFlow(title: String, total: MetricRef, components: [PanelLegendItem], in frame: NSRect) {
        let content = contentRect(in: frame), m = DS.Metrics.self
        drawSplitLine(title: title, value: text(for: total),
                      in: NSRect(x: content.minX, y: content.minY + m.sectionTopPadding + 3, width: content.width, height: 16), titleAttributes: sectionHeaderAttributes)
        let top = content.minY + 44, height = m.powerFlowHeight, bar = m.powerFlowBarWidth, gap = m.powerFlowGap
        let ltr = Self.powerFlowColumns(in: content, isRTL: false), cols = isRTL ? Self.powerFlowColumns(in: content, isRTL: true) : ltr
        let (railX, midX, splitX) = (ltr.rail.minX, ltr.mid.minX, ltr.split.minX)
        let totalSeries = snapshot.reading(for: [total]).primary, totalValue = availableValue(totalSeries)
        let share = Self.powerPeakShare(total: totalValue, points: totalSeries?.points ?? [])
        func mx(_ x: CGFloat) -> CGFloat { isRTL ? content.minX + content.maxX - x : x }
        func fillBar(_ col: NSRect, _ y: CGFloat, _ h: CGFloat, radius: CGFloat = 2.5, _ color: NSColor) {
            fillRounded(NSRect(x: col.minX, y: y, width: col.width, height: h), radius: radius, color: color)
        }
        fillBar(cols.rail, top, height, DS.Color.ink(0.08))
        if share > 0 { fillBar(cols.rail, top, height * share, DS.Color.data(.accent)) }
        let ratioText = totalValue == nil ? MetricFormatter.missing : MetricFormatter.shared.string(value: share, format: .ratio(fractionDigits: 0))
        let ratioW = TextDraw.width(ratioText, font: DS.Font.blockLegendValue)
        TextDraw.draw(ratioText, in: mirror(NSRect(x: railX, y: top + height + 4, width: max(60, ratioW), height: 16), in: content),
                      attributes: valueAttributes, alignment: TextDraw.leadingAlignment(isRTL: isRTL))
        let shareX = railX + ratioW + 4
        drawText(L10n.shared.text("panel.power.peakShare"), in: NSRect(x: shareX, y: top + height + 5, width: max(0, midX + 40 - shareX), height: 16),
                 container: content, font: DS.Font.caption, color: DS.Color.tertiaryLabel, edge: .leading)
        if share > 0 {
            fillBar(cols.mid, top, height, DS.Color.data(.accent))
            Self.fillFlowBand(fromX: mx(railX + bar), fromY: (top, top + height * share), toX: mx(midX), toY: (top, top + height),
                              c1X: mx(railX + 28), c2X: mx(midX - 24), color: DS.Color.data(.accent).withAlphaComponent(0.10))
        }
        let values = components.map { max(0, latestValue($0.value) ?? 0) }, sum = values.reduce(0, +)
        var y = top, sourceY = top
        for (i, item) in components.enumerated() {
            let seg = max(0, height * (sum > 0 ? values[i] / sum : 0))
            if seg > 0 {
                fillBar(cols.split, y, seg, radius: 2, DS.Color.data(item.role))
                Self.fillFlowBand(fromX: mx(midX + bar), fromY: (sourceY, sourceY + seg), toX: mx(splitX), toY: (y, y + seg),
                                  c1X: mx(midX + 30), c2X: mx(splitX - 24), color: DS.Color.data(item.role).withAlphaComponent(0.30))
                y += seg + gap
            }
            sourceY += seg
        }
        for (item, center) in zip(components, Self.powerFlowLabelCenters(values: values, top: top, height: height, gap: gap)) {
            drawSplitLine(title: L10n.shared.text(item.title), value: text(for: item.value),
                          in: NSRect(x: cols.labels.minX, y: center - 8, width: cols.labels.width, height: 16), maxValueWidth: 60, titleGap: 2)
        }
    }
    private static func fillFlowBand(fromX: CGFloat, fromY: (CGFloat, CGFloat), toX: CGFloat, toY: (CGFloat, CGFloat), c1X: CGFloat, c2X: CGFloat, color: NSColor) {
        let band = NSBezierPath()
        band.move(to: NSPoint(x: fromX, y: fromY.0))
        band.curve(to: NSPoint(x: toX, y: toY.0), controlPoint1: NSPoint(x: c1X, y: fromY.0), controlPoint2: NSPoint(x: c2X, y: toY.0))
        band.line(to: NSPoint(x: toX, y: toY.1))
        band.curve(to: NSPoint(x: fromX, y: fromY.1), controlPoint1: NSPoint(x: c2X, y: toY.1), controlPoint2: NSPoint(x: c1X, y: fromY.1))
        band.close()
        color.setFill()
        band.fill()
    }
}
