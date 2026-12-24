import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model
import Stat3Sources

@MainActor
final class RTLLayoutTests: XCTestCase {
    private typealias U = UITestSupport
    private let cpu = MetricRef.local(BuiltinMetrics.cpuUtilization.name), gpu = MetricRef.local(BuiltinMetrics.gpuUtilization.name)

    private func series(_ name: MetricName, _ value: Double) -> ChartSeries { U.series(name: name, value, resource: "host", at: Date()) }
    private func applyRTL(_ view: NSView) {
        view.userInterfaceLayoutDirection = .rightToLeft
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }
    private func assertRendersInRTL(_ view: NSView, minInk: Int = 20, file: StaticString = #filePath, line: UInt = #line) throws {
        applyRTL(view)
        let grid = try XCTUnwrap(U.rasterizeRGBA(view, appearance: .aqua), file: file, line: line)
        XCTAssertGreaterThan(grid.count(stride: 2) { $0.a > 12 }, minInk, file: file, line: line)
    }
    private func horizontalCentroid(of view: NSView, in band: NSRect? = nil, direction: NSUserInterfaceLayoutDirection) throws -> (centroid: CGFloat, count: Int) {
        view.userInterfaceLayoutDirection = direction
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        return try XCTUnwrap(U.rasterizeRGBA(view, appearance: .aqua)).horizontalCentroid(in: band ?? view.bounds)
    }
    private func assertMirrorsHorizontally(in view: NSView, band: NSRect, minCount: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws {
        let midX = view.bounds.midX, ltr = try horizontalCentroid(of: view, in: band, direction: .leftToRight), rtl = try horizontalCentroid(of: view, in: band, direction: .rightToLeft)
        XCTAssertTrue(ltr.count >= minCount && ltr.centroid < midX && rtl.centroid > midX, "expected LTR \(ltr.centroid) < \(midX) < RTL \(rtl.centroid) (count \(ltr.count))", file: file, line: line)
    }

    func testTextDrawRTLHelpersFlipSymmetrically() {
        XCTAssertEqual([TextDraw.leadingAlignment(isRTL: false), TextDraw.leadingAlignment(isRTL: true), TextDraw.trailingAlignment(isRTL: false), TextDraw.trailingAlignment(isRTL: true)], [.left, .right, .right, .left])
        let container = NSRect(x: 10, y: 0, width: 100, height: 20), leading = NSRect(x: 15, y: 2, width: 20, height: 16), centered = NSRect(x: 40, y: 2, width: 40, height: 16)
        let mirrored = TextDraw.flipRect(leading, in: container, isRTL: true)
        XCTAssertEqual([TextDraw.flipRect(leading, in: container, isRTL: false), mirrored, TextDraw.flipRect(mirrored, in: container, isRTL: true), TextDraw.flipRect(centered, in: container, isRTL: true)],
                       [leading, NSRect(x: 85, y: 2, width: 20, height: 16), leading, centered])
    }

    func testCardCanvasRowAndLegendRowMirrorInRTL() throws {
        let rowCard = CardCanvasView(card: Card(layout: .row([.chart(ChartBinding(chart: .line, metrics: [cpu])), .chart(ChartBinding(chart: .line, metrics: [gpu]))])))
        rowCard.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        rowCard.userInterfaceLayoutDirection = .rightToLeft
        rowCard.layout()
        XCTAssertEqual(rowCard.subviews.compactMap { $0 as? PlotChartView }.filter { $0.kind == .line }.map(\.frame), [NSRect(x: 104, y: 0, width: 96, height: 100), NSRect(x: 0, y: 0, width: 96, height: 100)])

        let legend = LegendRowView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 26))
        legend.userInterfaceLayoutDirection = .rightToLeft
        legend.update([.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)],
                      snapshot: AppSnapshot(series: [series(BuiltinMetrics.cpuUser.name, 0.42), series(BuiltinMetrics.cpuSystem.name, 0.17)], hostResource: "host", generatedAt: Date()))
        let frames = legend.groupFrames()
        XCTAssertTrue(frames.count == 2 && frames[0].value.minX >= frames[1].dot.maxX + 8)
        U.assertApprox([(frames[0].dot.maxX, DS.Metrics.popupWidth - DS.Metrics.popupInset), (frames[1].value.minX, DS.Metrics.popupInset)])
    }

    func testPanelHeaderAndHistoryLegendMirrorWithoutOverlap() {
        let rect = NSRect(x: 12, y: 0, width: 260, height: 24)
        let attrs: [NSAttributedString.Key: Any] = [.font: DS.Font.body], valueAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.blockLegendValue]
        let ltr = ModulePanelView.headerLayout(title: "CPU", value: "42%", in: rect, titleAttributes: attrs, valueAttributes: valueAttrs, isRTL: false)
        let rtl = ModulePanelView.headerLayout(title: "CPU", value: "42%", in: rect, titleAttributes: attrs, valueAttributes: valueAttrs, isRTL: true)
        U.assertApprox([(rtl.titleRect.maxX, rect.maxX), (rtl.valueRect.minX, rect.minX), (rtl.titleRect.width, ltr.titleRect.width)])
        XCTAssertLessThanOrEqual(rtl.valueRect.maxX, rtl.titleRect.minX)

        let legendRect = NSRect(x: 0, y: 0, width: 277, height: DS.Metrics.historyLegendHeight)
        let cols = HistoryPanelView.legendColumns(names: ["Upload", "Download"], values: ["9 KB/s", "149 KB/s"], in: legendRect, isRTL: true)
        XCTAssertTrue(cols.count == 2 && cols[0].column.minX >= cols[1].column.maxX && cols[0].dot.minX > cols[0].name.maxX)
        U.assertApprox([(cols[0].column.maxX, legendRect.maxX), (cols[1].column.minX, legendRect.minX)])
    }

    func testCustomCardsAndHistoryPanelRenderCleanlyInRTL() throws {
        let cpuCard = CardCanvasView(card: BuiltinCards.cpu())
        cpuCard.frame = NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 120)
        cpuCard.update(AppSnapshot(series: [series(BuiltinMetrics.cpuUser.name, 0.35), series(BuiltinMetrics.cpuSystem.name, 0.15)], hostResource: "host", generatedAt: Date()))

        let iface = InterfaceCardView(frame: NSRect(origin: .zero, size: InterfaceCardView.preferredSize))
        iface.update(interface: U.iface("en0", ip: "192.168.1.20", mac: "8C:85:90:11:22:33"))

        let volume = VolumeCardView(frame: NSRect(origin: .zero, size: VolumeCardView.preferredSize))
        volume.update(usage: VolumeUsage(totalBytes: 1_000_000_000, purgeableBytes: 50_000_000, availableBytes: 400_000_000), mountPoint: "/", showPurgeable: true)

        let uptime = UptimeCardView(frame: NSRect(origin: .zero, size: UptimeCardView.preferredSize))
        uptime.update(bootTime: Date().addingTimeInterval(-7200))

        let history = U.historyCard(title: "Network", series: [
            U.waveSeries(BuiltinMetrics.networkIO, 8_000, attributes: ["direction": "transmit"], count: 30, step: 10),
            U.waveSeries(BuiltinMetrics.networkIO, 200_000, attributes: ["direction": "receive"], count: 30, step: 10),
        ], showsDiskTotals: true, chart: .mirroredBars(.centered))
        history.byteTotals = DiskByteTotals(read: 1_500_000_000, write: 900_000_000)

        for view in [cpuCard, iface, volume, uptime, history] as [NSView] { try assertRendersInRTL(view) }
        XCTAssertEqual(try XCTUnwrap(history.subviews.first as? HistoryRangeControl).frame.minX, DS.Metrics.historyPlotInset, accuracy: 0.5)
    }

    func testPopupDrilldownViewMirrorsHeaderInRTL() throws {
        let drilldown = PopupDrilldownView(title: "CPU"), width = DS.Metrics.popupDetailWidth
        drilldown.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        applyRTL(drilldown)
        let back = try XCTUnwrap(drilldown.subviews.compactMap { $0 as? NSButton }.first), title = drilldown.titleLabel
        U.assertApprox([(back.frame.maxX, width - DS.Metrics.popupInset), (title.frame.minX, DS.Metrics.popupInset), (title.frame.maxX, back.frame.minX - 8)])
        XCTAssertTrue(title.alignment == .right && back.title.contains("›"))
    }

    func testModulePanelSplitLineReadoutAndSensorGroupMirrorInRTL() throws {
        let rect = NSRect(x: 16, y: 20, width: 268, height: 17), gaugeInset = DS.Metrics.readoutGaugeSize + 5
        let ltr = ModulePanelView.splitLineLayout(value: "48°", in: rect, trailingInset: gaugeInset, isRTL: false)
        let rtl = ModulePanelView.splitLineLayout(value: "48°", in: rect, trailingInset: gaugeInset, isRTL: true)
        let ltrGauge = ModulePanelView.readoutGaugeRect(in: rect, isRTL: false), rtlGauge = ModulePanelView.readoutGaugeRect(in: rect, isRTL: true)
        U.assertApprox([(ltr.titleRect.minX, rect.minX), (ltrGauge.maxX, rect.maxX), (rtl.titleRect.maxX, rect.maxX), (rtlGauge.minX, rect.minX)])
        XCTAssertTrue(rtl.valueRect.minX >= rtlGauge.maxX && rtl.valueRect.maxX <= rtl.titleRect.minX)

        let groupSplit = ModulePanelView.splitLineLayout(value: "45° · 52°", in: rect, leadingInset: 13, isRTL: true)
        let disclosure = ModulePanelView.sensorGroupDisclosureRect(in: rect, isRTL: true)
        XCTAssertTrue(disclosure.minX >= groupSplit.titleRect.maxX && disclosure.maxX <= rect.maxX)

        let tempRef = MetricRef.local(BuiltinMetrics.cpuTemperature.name), readout = PanelReadout(title: .literal("CPU Die"), value: tempRef, fraction: tempRef, scaleMaximum: 100)
        let panel = ModulePanelView(model: PopupPanelModel(module: .sensors, rows: [
            PanelRow(id: "sensors.readouts", title: .literal("Temperatures"), value: nil, content: .readouts([readout])),
            PanelRow(id: "sensors.groups", title: .literal("Groups"), value: nil, content: .sensorGroups([PanelSensorGroup(id: "cpu", title: .literal("CPU"), members: [readout])])),
        ]), snapshot: AppSnapshot(series: [series(BuiltinMetrics.cpuTemperature.name, 52)], hostResource: "host", generatedAt: Date()))
        panel.toggleSensorGroup("cpu")
        panel.frame = NSRect(origin: .zero, size: panel.preferredSize)
        try assertRendersInRTL(panel)
    }

    func testDiskVolumeActivityAndProcessTableMirrorInRTL() throws {
        let now = U.referenceDate, attrs: MetricAttributes = ["volume": "HD", "mount": "/"]
        let snapshot = AppSnapshot(series: [
            U.panelWaveSeries(BuiltinMetrics.diskVolumeUtilization, 0.72, attributes: attrs, at: now),
            U.panelWaveSeries(BuiltinMetrics.diskVolumeAvailable, 120e9, attributes: attrs, at: now),
            U.panelWaveSeries(BuiltinMetrics.diskVolumeUsed, 380e9, attributes: attrs, at: now),
            U.series(BuiltinMetrics.diskIO, points: U.points([(-10, 0), (-2, 950e6), (0, 950e6)], from: now), attributes: ["direction": "read"], at: now, expectedInterval: 2),
            U.series(BuiltinMetrics.diskIO, points: [], attributes: ["direction": "write"], at: now, expectedInterval: 2),
        ], hostResource: "local", volumeClasses: ["/": .local], generatedAt: now)
        let panel = U.modulePanel(.disk, snapshot: snapshot, processes: U.sampleProcesses())

        try assertMirrorsHorizontally(in: panel, band: panel.rowFrame(try U.rowIndex("disk.volume./", in: panel)), minCount: 41)
        let activityFrame = panel.rowFrame(try U.rowIndex("disk.activity", in: panel))
        try assertMirrorsHorizontally(in: panel, band: NSRect(x: activityFrame.minX, y: activityFrame.minY, width: activityFrame.width, height: 38))
        XCTAssertGreaterThan(try horizontalCentroid(of: panel, in: NSRect(x: activityFrame.minX, y: activityFrame.minY + 40, width: activityFrame.width, height: DS.Metrics.diskBarsHeight), direction: .rightToLeft).centroid, panel.bounds.midX, "chronological time-series bars stay left-to-right in RTL")

        let content = NSRect(x: 16, y: 0, width: 269, height: 100), rw = ModulePanelView.ProcessColumns.readWrite
        let rtlRead = rw.valueRect(index: 0, in: content, isRTL: true), rtlWrite = rw.valueRect(index: 1, in: content, isRTL: true)
        U.assertApprox([(rtlWrite.minX, content.minX), (rtlRead.minX, rtlWrite.maxX + rw.gap)])

        let processFrame = panel.rowFrame(try U.rowIndex("disk.processes", in: panel))
        let ltrProc = try horizontalCentroid(of: panel, in: processFrame, direction: .leftToRight), rtlProc = try horizontalCentroid(of: panel, in: processFrame, direction: .rightToLeft)
        XCTAssertTrue(rtlProc.count > 40 && ltrProc.centroid != rtlProc.centroid)
    }

    func testNetworkInterfaceTitledLinesAndEmptyCoreRingsMirrorInRTL() throws {
        let netPanel = U.modulePanel(.network, snapshot: U.networkSnapshot(at: U.referenceDate))
        for id in ["network.interface.en0", "network.addresses"] { try assertMirrorsHorizontally(in: netPanel, band: netPanel.rowFrame(try U.rowIndex(id, in: netPanel))) }
        let cpuPanel = U.modulePanel(.cpu, snapshot: .empty), coresFrame = cpuPanel.rowFrame(try U.rowIndex("cpu.cores", in: cpuPanel))
        try assertMirrorsHorizontally(in: cpuPanel, band: NSRect(x: coresFrame.minX, y: coresFrame.minY, width: coresFrame.width, height: 28))
    }

    func testMetricPickerMirrorsRowsInRTL() {
        let entry = MetricCatalogEntry(ref: .local(BuiltinMetrics.cpuUtilization.name), title: .literal("CPU Usage"), shape: .scalar, unit: .one, id: "cpu")
        let picker = MetricPickerController(groups: [MetricPickerGroup(title: "Pinned", items: [MetricPickerItem(title: "CPU Usage", entry: entry)])], onPick: { _ in }, onDismiss: {})
        picker.view.frame = NSRect(x: 0, y: 0, width: 300, height: 380)
        applyRTL(picker.view)
        XCTAssertTrue(picker.rowButtons.count == 1 && picker.rowButtons[0].alignment == .right)
        XCTAssertEqual(picker.rowButtons[0].frame.width, 292, accuracy: 1)
    }

    func testPowerFlowMirrorsColumnsAndRendersCleanlyInRTL() throws {
        let content = NSRect(x: 16, y: 0, width: 268, height: DS.Metrics.powerFlowSectionHeight)
        let ltr = ModulePanelView.powerFlowColumns(in: content, isRTL: false), rtl = ModulePanelView.powerFlowColumns(in: content, isRTL: true)
        U.assertApprox([(ltr.rail.minX, content.minX), (ltr.labels.maxX, content.maxX), (rtl.rail.maxX, content.maxX), (rtl.labels.minX, content.minX)])
        XCTAssertTrue(rtl.labels.maxX < rtl.split.minX && rtl.split.maxX < rtl.mid.minX && rtl.mid.maxX < rtl.rail.minX)

        let now = U.referenceDate, panel = U.modulePanel(.power, snapshot: U.snapshot([U.series(BuiltinMetrics.powerTotal, 10, at: now)] + U.powerComponents([("cpu", 5), ("gpu", 3), ("ane", 1), ("memory", 1)], at: now), at: now))
        let flowFrame = panel.rowFrame(try XCTUnwrap(panel.rows.firstIndex { if case .powerFlow = $0.content { true } else { false } }))
        try assertMirrorsHorizontally(in: panel, band: NSRect(x: flowFrame.minX, y: flowFrame.minY + 44, width: flowFrame.width, height: DS.Metrics.powerFlowHeight), minCount: 40)

        let accent = try XCTUnwrap(DS.Color.data(.accent).usingColorSpace(.sRGB))
        panel.userInterfaceLayoutDirection = .rightToLeft
        let (rep, scale) = try U.renderScaledBitmap(panel, appearance: nil), railY = flowFrame.minY + 50
        XCTAssertLessThan(U.colorDistance(try U.srgbPixel(rep, scale: scale, panel.bounds.width - 19.5, railY), accent), 0.1, "RTL peak rail renders on the right edge")
        XCTAssertGreaterThan(U.colorDistance(try U.srgbPixel(rep, scale: scale, 19.5, railY), accent), 0.1, "LTR rail position is no longer filled in RTL")
    }

    func testSettingsRowButtonsOverviewStatusAndDraggableRowMirrorInRTL() throws {
        try U.withVisualDefaults(theme: .aurora, appearance: .aqua) {
            @MainActor func assertMirroredDot(in view: NSView, y: CGFloat, ltrX: CGFloat, rtlX: CGFloat, color: NSColor, tolerance: CGFloat = 0.15) throws {
                let expected = try XCTUnwrap(color.usingColorSpace(.sRGB))
                for (dir, dotX, emptyX) in [(NSUserInterfaceLayoutDirection.leftToRight, ltrX, rtlX), (.rightToLeft, rtlX, ltrX)] {
                    view.userInterfaceLayoutDirection = dir
                    let (rep, scale) = try U.renderScaledBitmap(view, appearance: .aqua)
                    XCTAssertTrue(try U.colorDistance(U.srgbPixel(rep, scale: scale, dotX, y), expected) < tolerance && U.colorDistance(U.srgbPixel(rep, scale: scale, emptyX, y), expected) > tolerance)
                }
            }

            let themeRow = SettingsRowButton.themeRow(title: "Aurora", detail: "Cool teal", theme: .aurora, selected: true) { _ in }
            themeRow.frame = NSRect(x: 0, y: 0, width: 380, height: DS.Metrics.settingsRowHeight)
            try assertMirrorsHorizontally(in: themeRow, band: NSRect(x: 0, y: 7, width: 380, height: 8), minCount: 10)
            let inset = DS.Metrics.settingsRowLabelInset
            try assertMirroredDot(in: themeRow, y: themeRow.bounds.midY, ltrX: 380 - inset - 8, rtlX: inset + 8, color: ColorTheme.aurora.color(for: .accent), tolerance: 0.1)

            let navRow = SettingsRowButton.navigationRow(title: "CPU", symbol: "cpu") {}
            navRow.frame = NSRect(x: 0, y: 0, width: 360, height: DS.Metrics.settingsRowHeight)
            try assertMirrorsHorizontally(in: navRow, band: navRow.bounds, minCount: 40)

            let overviewCard = SettingsOverviewCard(title: "Menu Bar", symbol: "menubar.rectangle", actionTitle: "Customize", preview: NSView(), action: {})
            overviewCard.frame = NSRect(x: 0, y: 0, width: 280, height: 224)
            overviewCard.layoutSubtreeIfNeeded()
            let entry = try XCTUnwrap(U.views(of: SettingsRowButton.self, in: overviewCard).first)
            overviewCard.userInterfaceLayoutDirection = .leftToRight
            let ltrChevron = try horizontalCentroid(of: entry, in: entry.bounds, direction: .leftToRight)
            overviewCard.userInterfaceLayoutDirection = .rightToLeft
            let rtlChevron = try horizontalCentroid(of: entry, in: entry.bounds, direction: .rightToLeft)
            XCTAssertTrue(ltrChevron.count > 5 && rtlChevron.count > 5 && ltrChevron.centroid > entry.bounds.midX && rtlChevron.centroid < entry.bounds.midX)

            let status = OverviewStatusView(running: true, text: "Running"), statusWidth = max(90, status.intrinsicContentSize.width + 20)
            status.frame = NSRect(x: 0, y: 0, width: statusWidth, height: 16)
            try assertMirroredDot(in: status, y: 8, ltrX: 3, rtlX: statusWidth - 3, color: DS.Color.statusOn)

            let host = FlippedLeafView(frame: NSRect(x: 0, y: 0, width: 240, height: 44)), row = DraggableListRow(frame: host.bounds)
            (row.gripZone, row.userInterfaceLayoutDirection) = (24, .rightToLeft)
            host.addSubview(row)
            let window = U.hostWindow(for: host, defer: false)
            defer { window.close() }
            try U.sendWindowMouse(.leftMouseDown, to: row, at: row.convert(NSPoint(x: 8, y: 22), to: nil), windowNumber: window.windowNumber)
            XCTAssertFalse(row.isDragging, "LTR left edge is not the grip zone in RTL")
            try U.sendWindowMouse(.leftMouseDown, to: row, at: row.convert(NSPoint(x: 230, y: 22), to: nil), windowNumber: window.windowNumber)
            XCTAssertTrue(row.isDragging, "RTL trailing/right edge is the leading grip zone")
        }
    }

    func testEditModeRemoveBadgesAndControlLibraryMirrorInRTL() throws {
        let singleCard = CardView(binding: ChartBinding(chart: .value, metrics: [cpu], title: .literal("Very Long Single Chart Title")))
        let popup = PopupContentView(rows: [PopupCardEntry(view: CardView(card: BuiltinCards.cpu()), cardIndex: 0), PopupCardEntry(view: singleCard, cardIndex: 1)], isEditing: true)
        popup.frame = NSRect(origin: .zero, size: popup.contentSize)
        applyRTL(popup)
        let badges = popup.subviews.compactMap { $0 as? NSButton }.filter { $0.accessibilityIdentifier() == PopupContentView.removeBadgeIdentifier }
        XCTAssertEqual(badges.count, 2)
        for badge in badges {
            let cardFrame = try XCTUnwrap(popup.cardFrames[badge.tag])
            U.assertApprox([(badge.frame.minX, cardFrame.minX + DS.Metrics.popupRemoveBadgeInset), (badge.frame.minY, cardFrame.minY + DS.Metrics.popupRemoveBadgeInset)])
        }
        let singleTitle = try XCTUnwrap(U.views(of: NSTextField.self, in: singleCard).first), singleBadge = try XCTUnwrap(badges.first { $0.tag == 1 })
        XCTAssertTrue(singleTitle.alignment == .right && singleTitle.frame.minX > singleBadge.frame.maxX - (popup.cardFrames[1]?.minX ?? 0))

        let panel = U.modulePanel(.cpu, snapshot: .empty, hosted: true)
        panel.userInterfaceLayoutDirection = .rightToLeft
        panel.beginEditing(order: [], hidden: [])
        let firstGroup = try XCTUnwrap(panel.groupFrames.first), badge = panel.badgeRect(for: firstGroup.rect), editRow = panel.editingRowFrame(for: firstGroup.rect)
        U.assertApprox([(badge.minX, firstGroup.rect.minX + 6), (editRow.minX, firstGroup.rect.minX + 24)])
        XCTAssertTrue(!badge.intersects(editRow) && panel.badgeGroup(at: NSPoint(x: badge.midX, y: badge.midY)) == firstGroup.id && panel.badgeGroup(at: NSPoint(x: firstGroup.rect.maxX - 15, y: badge.midY)) == nil)

        let library = ControlLibraryView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.libraryWidth, height: DS.Metrics.libraryHeight))
        library.update(items: ControlLibraryItem.catalog(cards: [], toolRow: .factory))
        applyRTL(library)
        let search = try XCTUnwrap(U.views(of: NSSearchField.self, in: library).first), scroll = try XCTUnwrap(U.firstScrollView(in: library))
        let done = try XCTUnwrap(U.views(of: DonePillButton.self, in: library).first), sidebarRows = U.views(of: SelectableRowButton.self, in: library)
        U.assertApprox([(scroll.frame.minX, 0), (done.frame.minX, DS.Metrics.libraryInset)])
        XCTAssertTrue(search.frame.minX > scroll.frame.maxX && sidebarRows.allSatisfy { $0.frame.minX > scroll.frame.maxX && $0.alignment == .right })
        let tools = ToolSlot.allCases.prefix(2).compactMap { library.tile(for: "tool:\($0.rawValue)") }
        XCTAssertTrue(tools.count == 2 && tools[0].frame.minX > tools[1].frame.maxX)

        let rowTile = ControlLibraryTile(item: ControlLibraryItem(kind: .row(id: "cpu.cores", title: .literal("CPU")), isApplied: false))
        rowTile.frame = NSRect(x: 0, y: 0, width: 320, height: 44)
        try assertMirrorsHorizontally(in: rowTile, band: rowTile.bounds, minCount: 20)
    }

    func testSettingsSidebarAndSelectableRowButtonMirrorInRTL() throws {
        let (_, content) = try U.settingsWindow(page: .menuBar, fresh: true)
        applyRTL(content)
        let sidebarHost = try XCTUnwrap(U.views(of: NSVisualEffectView.self, in: content).first { $0.material == .sidebar }), scroll = try XCTUnwrap(U.firstScrollView(in: content))
        U.assertApprox([(scroll.frame.minX, 0), (sidebarHost.frame.minX, scroll.frame.maxX)])
        let sidebar = try XCTUnwrap(sidebarHost.subviews.first), brandIcon = try XCTUnwrap(U.views(of: NSImageView.self, in: sidebar).first)
        let labels = U.views(of: NSTextField.self, in: sidebar), sidebarRows = U.views(of: SelectableRowButton.self, in: sidebar)
        XCTAssertTrue(brandIcon.frame.midX > sidebar.bounds.midX && !labels.isEmpty && labels.allSatisfy { $0.alignment == .right }
                      && sidebarRows.count == SettingsWindowController.Page.allCases.count && sidebarRows.allSatisfy { $0.alignment == .right && $0.userInterfaceLayoutDirection == .rightToLeft })

        let row = SelectableRowButton(id: "sample", title: .literal("CPU"), icon: .symbol("cpu"), selectedFill: { DS.Color.settingsSidebarSelectedFill }, isSelected: false, badge: "4")
        row.frame = NSRect(x: 0, y: 0, width: 200, height: 30)
        for (dir, align) in [(NSUserInterfaceLayoutDirection.leftToRight, NSTextAlignment.left), (.rightToLeft, .right)] {
            row.userInterfaceLayoutDirection = dir
            row.layoutSubtreeIfNeeded()
            XCTAssertEqual(row.alignment, align)
        }
        try assertMirrorsHorizontally(in: row, band: row.bounds, minCount: 20)
    }
}
