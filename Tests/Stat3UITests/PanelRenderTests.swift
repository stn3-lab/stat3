import AppKit
import XCTest
@testable import Stat3UI
@testable import Stat3Charts
import Stat3Model
import Stat3Sources

private typealias U = UITestSupport
private typealias P = PanelRenderHelpers
private typealias M = BuiltinMetrics
private let testNow = U.referenceDate

@MainActor
private enum PanelRenderHelpers {
    static let now = testNow
    static func panel(_ module: PopupModule, snapshot: AppSnapshot? = nil, processes: [ProcessSample]? = nil, settings: ModulePanelSettings? = nil,
                      fanCount: Int = 1, sensorModel: String? = nil, showsTrendViewport: Bool = false, hosted: Bool = false) -> ModulePanelView {
        U.modulePanel(module, snapshot: snapshot ?? U.panelSnapshot(at: now), processes: processes, settings: settings, fanCount: fanCount, sensorModel: sensorModel, showsTrendViewport: showsTrendViewport, hosted: hosted)
    }
    static func wave(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes = [:]) -> ChartSeries { U.panelWaveSeries(metric, value, attributes: attributes, at: now) }
    static func powerSnap(total: Double? = 10, totalPoints: [(TimeInterval, Double)]? = nil, totalFreshness: Freshness? = nil,
                          components: [(String, Double)] = [("cpu", 5.0), ("gpu", 2.5), ("ane", 0.0), ("memory", 2.5)], wave: Bool = false) -> AppSnapshot {
        let totalSeries: [ChartSeries] = totalPoints.map { [U.series(M.powerTotal, points: U.points($0, from: now), at: now, expectedInterval: 1)] }
            ?? total.map { [wave ? self.wave(M.powerTotal, $0) : U.series(M.powerTotal, $0, at: now, freshness: totalFreshness)] } ?? []
        return U.snapshot(totalSeries + U.powerComponents(components, wave: wave, at: now), at: now)
    }
    static func readouts(_ id: String, in view: ModulePanelView, file: StaticString = #filePath, line: UInt = #line) throws -> [PanelReadout] {
        guard case .readouts(let lines)? = view.rows.first(where: { $0.id == id })?.content else {
            XCTFail("expected a readout list", file: file, line: line)
            throw CancellationError()
        }
        return lines
    }
    static func hover(_ view: ModulePanelView, y: CGFloat, window: NSWindow? = nil) { U.sendMouse(.mouseMoved, to: view, flippedPoint: NSPoint(x: view.bounds.midX, y: y), window: window) }
    static func volumeCard(_ usage: VolumeUsage?, showPurgeable: Bool = true) -> VolumeCardView {
        let view = VolumeCardView(frame: NSRect(origin: .zero, size: VolumeCardView.preferredSize))
        view.update(usage: usage, mountPoint: "/", showPurgeable: showPurgeable)
        return view
    }
    static func ring(labeled title: String, in card: NSView, file: StaticString = #filePath, line: UInt = #line) throws -> RingChartView {
        try XCTUnwrap(U.views(of: RingChartView.self, in: card).first { $0.captionText == title || $0.detailText == title }, file: file, line: line)
    }
}

/// Renders the rich second-level panels against a fixed snapshot and verifies measured geometry,
/// filtering, process tables, VoiceOver copy, and edge-case safety.
@MainActor
final class PanelRenderTests: XCTestCase {
    private let now = testNow
    private func diskPanel(snapshot: AppSnapshot? = nil, settings: ModulePanelSettings? = nil) -> ModulePanelView { P.panel(.disk, snapshot: snapshot, processes: U.sampleProcesses(), settings: settings) }
    private func networkPanel(snapshot: AppSnapshot? = nil, settings: ModulePanelSettings? = nil) -> ModulePanelView { P.panel(.network, snapshot: snapshot ?? U.networkSnapshot(at: now), settings: settings) }
    private func corePanel(count: Int, efficiency: Int, value: (Int) -> Double) -> ModulePanelView { P.panel(.cpu, snapshot: U.snapshot(U.cpuCoreSeries(count: count, efficiencyCount: efficiency, at: now, wave: true, value: value), at: now)) }
    private func assertReading(title: DisplayText, series item: ChartSeries, in label: String) throws {
        let value = MetricFormatter().string(value: try XCTUnwrap(item.latest).value, format: item.display.format)
        XCTAssertTrue(label.contains(L10n.shared.text(title)) && label.contains(value), "\(title) missing from \(label)")
    }
    private func networkAddressSnapshot(_ addresses: [NetworkAddress], includeInactive: Bool = false) -> AppSnapshot {
        let ifaces = [U.iface("en0", addresses: addresses, wifi: true)] + (includeInactive ? [U.iface("en1", service: "Ethernet", up: false)] : [])
        return U.snapshot(U.networkSnapshot(at: now).series, network: NetworkDetails(interfaces: ifaces, location: "Automatic"), at: now)
    }

    func testPanelReferenceHeightsAndCatalogFiltering() throws {
        for (view, width, height, ids, name) in [
            (P.panel(.memory), CGFloat(270), CGFloat(296), ["memory.composition", "memory.processes", "memory.pages", "memory.swap"], "memory-panel"),
            (P.panel(.gpu), 272, 38, ["gpu.ane"], "gpu-panel-reference"),
            (diskPanel(), 301, 352, ["disk.volume./", "disk.volume./Volumes/docking", "disk.activity", "disk.processes"], "disk-panel"),
            (networkPanel(), 301, 221, ["network.location", "network.interface.en0", "network.interface.en1", "network.publicIP", "network.addresses", "network.inactive"], "network-panel"),
        ] {
            XCTAssertTrue(view.preferredSize.width == width && view.rows.map(\.id) == ids)
            XCTAssertEqual(view.preferredSize.height, height, accuracy: 0.5)
            U.saveRender(view, named: name, respectDarkEnv: true)
        }
        let root = try XCTUnwrap(diskPanel().rows.first)
        XCTAssertTrue(ModulePanelView.volumeUsage(of: root) != nil && ModulePanelView.mountPoint(of: root) == "/"
                      && diskPanel(settings: ModulePanelSettings(processCount: 5, hiddenVolumes: ["/"], volumeOrder: ["/Volumes/docking", "/"])).rows.map(\.id) == ["disk.volume./Volumes/docking", "disk.activity", "disk.processes"])
        guard case .volumeList(let leaf) = BuiltinCards.disk().layout else { return XCTFail("expected volumeList") }
        let volumeCard = VolumeListLeafView()
        volumeCard.update(leaf, snapshot: U.panelSnapshot(at: now), settings: ModulePanelSettings(processCount: 5, hiddenVolumes: ["/Volumes/docking"]))
        XCTAssertTrue(volumeCard.rowNames == ["Macintosh HD"]
                      && networkPanel(settings: ModulePanelSettings(processCount: 0, hiddenInterfaces: ["en1"], interfaceOrder: ["en1", "en0"])).rows.map(\.id) == ["network.location", "network.interface.en0", "network.publicIP", "network.addresses", "network.inactive"]
                      && !networkPanel(snapshot: U.networkSnapshot(inactive: [], at: now)).rows.map(\.id).contains("network.inactive"))
    }

    func testPowerFlowGeometryAndPeakShareGuards() throws {
        let view = P.panel(.power, snapshot: P.powerSnap(totalPoints: [(0, 40), (1, 10)], wave: true))
        XCTAssertTrue(view.preferredSize == NSSize(width: 272, height: 202) && [DS.Metrics.powerFlowBarWidth, DS.Metrics.powerFlowGap] == [7, 6])
        let (rep, scale) = try U.renderScaledBitmap(view, appearance: .darkAqua)
        for (point, role, matches) in [(NSPoint(x: 19.5, y: 50), ColorRole.accent, true), (NSPoint(x: 159.5, y: 48), .primary, true), (NSPoint(x: 159.5, y: 150), .tertiary, true), (NSPoint(x: 19.5, y: 160), .accent, false), (NSPoint(x: 159.5, y: 107), .primary, false)] {
            try U.assertPixelRole(rep, scale: scale, at: point, role: role, matches: matches)
        }
        for (total, pairs, expected) in [(10.0, [(0.0, 40.0), (1, 10)], 0.25), (10, [(0, .infinity), (1, .nan), (2, 40), (3, 10)], 0.25), (10, [(0, .nan), (1, .infinity)], 1.0), (-5, [(0, 40), (1, -5)], 0), (.nan, [(0, 40)], 0), (.infinity, [(0, 40)], 0)] {
            XCTAssertEqual(ModulePanelView.powerPeakShare(total: total, points: U.points(pairs, from: now)), expected, accuracy: 0.0001)
        }
        XCTAssertNotNil(U.renderBitmap(P.panel(.power, snapshot: P.powerSnap(totalPoints: [(0, .infinity), (1, -5)], components: [])), appearance: .darkAqua))
    }

    func testDiskPanelKeepsNetworkAndRemovableVolumesInTheirOwnGroups() {
        let series: [ChartSeries] = [(["volume": "Macintosh HD", "mount": "/"], 0.8), (["volume": "studio", "mount": "/Volumes/studio"], 0.4), (["volume": "USB", "mount": "/Volumes/USB"], 0.2)].flatMap { attrs, used in
            [P.wave(M.diskVolumeUtilization, used, attributes: attrs), P.wave(M.diskVolumeAvailable, 100e9, attributes: attrs), P.wave(M.diskVolumeUsed, 400e9, attributes: attrs)]
        }
        let grouped = AppSnapshot(series: series, hostResource: "local", volumeClasses: ["/": .local, "/Volumes/studio": .network, "/Volumes/USB": .removable], generatedAt: now)
        for (settings, expected) in [(nil as ModulePanelSettings?, ["disk.volume./", "disk.volume./Volumes/studio", "disk.volume./Volumes/USB", "disk.activity", "disk.processes"]),
                                     (ModulePanelSettings(processCount: 5, rowOrder: PanelCatalog.diskOrder(placement: .separate)), ["disk.volume./", "disk.activity", "disk.volume./Volumes/studio", "disk.volume./Volumes/USB", "disk.processes"])] {
            XCTAssertEqual(diskPanel(snapshot: grouped, settings: settings).rows.map(\.id), expected)
        }
    }

    func testSeparateBandwidthFollowsEachInterfaceWithItsOwnCard() {
        let separate = networkPanel(settings: ModulePanelSettings(processCount: 0, bandwidthMode: .separate))
        XCTAssertEqual(separate.rows.map(\.id), ["network.location", "network.interface.en0", "network.interface.en0.bandwidth", "network.interface.en1", "network.interface.en1.bandwidth", "network.publicIP", "network.addresses", "network.inactive"])
        XCTAssertEqual(separate.preferredSize.height, 519, accuracy: 0.5)
        U.saveRender(separate, named: "network-panel-separate", respectDarkEnv: true)
    }

    func testTheInterfaceRowKeepsTheReferencesIconAndLabelMetrics() throws {
        let view = networkPanel(), frame = view.rowFrame(try U.rowIndex("network.interface.en0", in: view)), grid = try XCTUnwrap(U.rasterizeRGBA(view, appearance: .aqua))
        let top = Int((frame.minY + 4) * grid.scale), bottom = Int((frame.maxY - 4) * grid.scale)
        var runs: [(Int, Int)] = []
        for x in 0..<grid.width where (top..<bottom).contains(where: { grid.rgba(x: x, y: $0).a > 102 }) {
            if let last = runs.last, x == last.1 + 1 { runs[runs.count - 1].1 = x } else { runs.append((x, x)) }
        }
        let glyph = try XCTUnwrap(runs.first), name = try XCTUnwrap(runs.dropFirst().first)
        U.assertApprox([(CGFloat(glyph.0) / grid.scale, 17), (CGFloat(name.0) / grid.scale, 32)], accuracy: 1)
        XCTAssertEqual(CGFloat(glyph.1) / grid.scale, 25.5, accuracy: 1.5)
    }

    func testTheAddressCardFollowsTheEditAddressSwitches() {
        let snapshot = networkAddressSnapshot([NetworkAddress(text: "192.168.1.5", kind: .ipv4), NetworkAddress(text: "2001:db8::5", kind: .securedIPv6), NetworkAddress(text: "2001:db8::6", kind: .temporaryIPv6)])
        let shown = ModulePanelSettings(processCount: 0, addressFilter: NetworkAddressFilter(privateIPv4: true, securedIPv6: true, temporaryIPv6: true, dynamicIPv6: false))
        U.assertApprox([(networkPanel(snapshot: snapshot).preferredSize.height, 167), (networkPanel(snapshot: snapshot, settings: shown).preferredSize.height, 182)])
    }

    func testThePublicIPCardFollowsTheLookupAndTheTwoPublicSwitches() {
        let base = U.networkSnapshot(at: now), on = ModulePanelSettings(processCount: 0, showsPublicIP: true)
        func withIP(_ ip: PublicIPAddresses) -> AppSnapshot {
            var s = base
            s.publicIP = ip
            return s
        }
        let publicSnap = withIP(PublicIPAddresses(ipv4: "203.0.113.9", ipv6: "2001:db8::9"))
        let onlyV4 = ModulePanelSettings(processCount: 0, addressFilter: NetworkAddressFilter(privateIPv4: true, securedIPv6: true, temporaryIPv6: false, dynamicIPv6: false, publicIPv4: true, publicIPv6: false), showsPublicIP: true)
        for (snap, settings, expected) in [(base, nil as ModulePanelSettings?, [L10n.shared.text("panel.network.publicIP.disabled")]), (publicSnap, on, ["203.0.113.9", "2001:db8::9"]), (publicSnap, onlyV4, ["203.0.113.9"]), (withIP(PublicIPAddresses(failure: .unreachable)), on, [L10n.shared.text("panel.network.publicIP.failed")])] {
            XCTAssertEqual(networkPanel(snapshot: snap, settings: settings).publicIPLines, expected)
        }
    }

    func testClickingAProcessRowRevealsActivityMonitor() throws {
        let view = P.panel(.disk, snapshot: U.diskSnapshot(), showsTrendViewport: true, hosted: true), window = try XCTUnwrap(view.window)
        var opened = 0
        view.onOpenProcess = { opened += 1 }
        func clickRow(_ index: Int, up: Bool = false) { U.click(view, at: NSPoint(x: 40, y: view.rowFrame(index).minY + DS.Metrics.sectionTopPadding + 12), window: window, up: up) }
        let procIdx = try XCTUnwrap(view.rows.firstIndex(where: \.isProcessTable)), detailIdx = try XCTUnwrap(view.rows.firstIndex { $0.hasDetail && !$0.isProcessTable })
        clickRow(procIdx)
        XCTAssertTrue(opened == 1 && view.lockedRow == nil)
        clickRow(detailIdx)
        XCTAssertTrue(opened == 1 && view.lockedRow == detailIdx)
        U.saveRender(view, named: "disk-panel", respectDarkEnv: true)
        view.beginEditing(order: [], hidden: [])
        clickRow(procIdx, up: true)
        XCTAssertEqual(opened, 1)
    }

    private func assertSingleRowCoreBars(_ view: ModulePanelView, count: Int, efficiencyCount: Int, labelSlop: CGFloat = 0.5, checkBounds: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> [CoreBar] {
        let bars = try XCTUnwrap(view.coreBarLayout(), file: file, line: line)
        XCTAssertEqual([bars.count, Set(bars.map { $0.bar.minY.rounded() }).count, Set(bars.map { $0.bar.height.rounded() }).count], [count, 1, 1], file: file, line: line)
        if checkBounds { XCTAssertTrue(try XCTUnwrap(bars.first, file: file, line: line).label.minX >= 15.5 && XCTUnwrap(bars.last, file: file, line: line).label.maxX <= view.bounds.width - 15.5, file: file, line: line) }
        for (lhs, rhs) in zip(bars, bars.dropFirst()) { XCTAssertTrue(lhs.label.maxX <= rhs.label.minX + labelSlop && lhs.bar.maxX <= rhs.bar.minX, file: file, line: line) }
        XCTAssertEqual((bars.dropFirst(efficiencyCount).map(\.bar.minX).min() ?? 0) - (bars.prefix(efficiencyCount).map(\.bar.maxX).max() ?? 0), DS.Metrics.coreClusterGap, accuracy: 0.5, file: file, line: line)
        return bars
    }

    func testTheCoreBarsKeepGeometrySingleRowAndCompactLabels() throws {
        let baseMetrics: [(BuiltinMetric, Double)] = [
            (M.cpuUser, 0.21), (M.cpuSystem, 0.10), (M.cpuFrequency, 1.2e9), (M.cpuTemperature, 44.0),
            (M.load1, 3.25), (M.load5, 2.80), (M.load15, 2.40), (M.uptime, Double(14 * 86_400 + 4 * 3_600)),
        ]
        let series = baseMetrics.map { P.wave($0.0, $0.1) }
            + U.cpuCoreSeries(count: 12, efficiencyCount: 4, at: now, wave: true) { Double(5 + ($0 * 7) % 60) / 100 }
        let view = P.panel(.cpu, snapshot: U.snapshot(series, at: now), processes: U.sampleProcesses())
        XCTAssertEqual(try XCTUnwrap(try assertSingleRowCoreBars(view, count: 12, efficiencyCount: 4, labelSlop: 0).first).bar.height, DS.Metrics.coreBarHeight, accuracy: 0.5)
        U.saveRender(view, named: "cpu-panel-reference", respectDarkEnv: true)

        for n in [8, 12, 16] { _ = try assertSingleRowCoreBars(corePanel(count: n, efficiency: n / 2) { Double(10 + $0 * 4) / 100 }, count: n, efficiencyCount: n / 2, checkBounds: true) }
        let clusters: [CoreCluster?] = [.efficiency, .efficiency, .performance, .performance]
        XCTAssertEqual(clusters.indices.map { i in CoreBarLayout.label(index: i, cluster: clusters[i], ordinal: clusters[0...i].filter { $0 == clusters[i] }.count, total: clusters.count) }, ["E1", "E2", "P1", "P2"])
        let compact = (0..<16).map { CoreBarLayout.label(index: $0, cluster: .performance, ordinal: $0 + 1, total: 16) }
        XCTAssertTrue([compact.first, compact.last] == ["1", "16"] && compact.allSatisfy { $0.count <= 2 })
        for n in [32, 64] {
            let dense = corePanel(count: n, efficiency: n / 4) { Double(10 + ($0 * 5) % 80) / 100 }, denseBars = dense.coreBarLayout()
            XCTAssertEqual(denseBars.count, n)
            let hitRects = try denseBars.map { try XCTUnwrap(dense.coreBarHitRect(index: $0.index)) }
            for (lhs, rhs) in zip(hitRects, hitRects.dropFirst()) { XCTAssertLessThanOrEqual(lhs.maxX, rhs.minX + 0.001) }
            XCTAssertFalse(ModulePanelView.shouldDrawCoreLabels(barWidth: try XCTUnwrap(denseBars.first).label.width, labels: denseBars.map { CoreBarLayout.label(index: $0.index, cluster: nil, ordinal: 0, total: n) }))
        }
    }

    func testTheCoreRingGrooveDrawnAsTicksMatchesTheDialLanguage() throws {
        try U.withVisualDefaults {
            let lit = try XCTUnwrap(U.srgbColor(.secondary))
            @MainActor func dist(_ rep: NSBitmapImageRep, _ scale: CGFloat, _ pt: NSPoint) throws -> CGFloat { U.colorDistance(try U.srgbPixel(rep, scale: scale, pt.x, pt.y), lit) }
            for style in [ChartStyle.fineTicks, .pixelMatrix] {
                DS.chartStyle = style
                let fullView = corePanel(count: 12, efficiency: 4) { Double(10 + $0 * 5) / 100 }, fullBar = try XCTUnwrap(fullView.coreBarLayout().first { $0.index == 0 }?.bar), (fullRep, fullScale) = try U.renderScaledBitmap(fullView)
                let midX = min(Int((fullBar.midX * fullScale).rounded()), fullRep.pixelsWide - 1)
                XCTAssertGreaterThanOrEqual((Int((fullBar.minY * fullScale).rounded())..<Int((fullBar.maxY * fullScale).rounded())).count { (fullRep.colorAt(x: midX, y: $0)?.usingColorSpace(.sRGB)?.alphaComponent ?? 0) < 0.5 }, 6)
                let partialView = corePanel(count: 12, efficiency: 4) { $0 == 0 ? 0.40 : 0 }, segments = CoreBarLayout.segmentRects(in: try XCTUnwrap(partialView.coreBarLayout().first { $0.index == 0 }?.bar), style: style)
                let (rep, scale) = try U.renderScaledBitmap(partialView), last = try XCTUnwrap(segments.last)
                XCTAssertTrue(try segments.count == (style == .fineTicks ? 12 : 8) && dist(rep, scale, NSPoint(x: segments[0].midX, y: segments[0].midY)) < 0.15 && dist(rep, scale, NSPoint(x: last.midX, y: last.midY)) > 0.15)
            }
            let zeroView = P.panel(.cpu, snapshot: U.snapshot([P.wave(M.cpuUser, 0.10), P.wave(M.cpuSystem, 0.10)] + U.cpuCoreSeries(count: 14, efficiencyCount: 6, at: now, wave: true) { _ in 0 }, at: now))
            let zeroBar = try XCTUnwrap(zeroView.coreBarLayout().first { $0.index == 0 }?.bar), (zeroRep, zeroScale) = try U.renderScaledBitmap(zeroView)
            XCTAssertGreaterThan(try dist(zeroRep, zeroScale, NSPoint(x: zeroBar.midX, y: zeroBar.minY + 3)), 0.15)
        }
    }

    func testTheRingRowAndTickTiersMatchTheDialLanguage() {
        XCTAssertEqual([ChartStyle.fineTicks.tickCount(diameter: 54), ChartStyle.pixelMatrix.tickCount(diameter: 54), ChartStyle.fineTicks.tickCount(diameter: DS.Metrics.readoutGaugeSize), ChartStyle.fineTicks.tickCount(diameter: DS.Metrics.largeRing), Int(DS.Metrics.diskRing)], [22, 16, 0, 36, 30])
        let reach = ChartStyle.fineTicks.tickLength(diameter: DS.Metrics.diskRing) + ChartStyle.fineTicks.tickWidth(diameter: DS.Metrics.diskRing) / 2
        XCTAssertGreaterThanOrEqual((DS.Metrics.diskRing - reach * 2 - ("100" as NSString).size(withAttributes: [.font: DS.Font.diskRingValue(digits: 3)]).width) / 2, 3)
    }

    func testALongHeaderReadingStartsRightAfterItsTitle() {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)], rect = NSRect(x: 8, y: 0, width: 285, height: 29)
        func layout(_ key: LocalizationKey, _ value: String) -> (titleRect: NSRect, valueRect: NSRect) { ModulePanelView.headerLayout(title: L10n.shared.text(key), value: value, in: rect, titleAttributes: attrs, valueAttributes: attrs) }
        let long = layout("panel.network.inactive", "Ethernet, en2, en3, en4, Ethernet Adapter (en5), utun0"), short = layout("panel.network.location", "Automatic")
        let titleWidth = ceil((L10n.shared.text("panel.network.inactive") as NSString).size(withAttributes: attrs).width)
        U.assertApprox([(long.valueRect.minX, rect.minX + titleWidth + 6), (long.valueRect.maxX, rect.maxX), (short.valueRect.maxX, rect.maxX)])
        XCTAssertLessThan(short.valueRect.width, 100)
    }

    func testTheHistoryTooltipChoosesTheNearestSample() throws {
        XCTAssertTrue(HistoryPanelView.nearestPoint(in: [P.wave(M.cpuUtilization, 0.5)], to: now.addingTimeInterval(12.4))?.timestamp == now.addingTimeInterval(12) && HistoryPanelView.nearestPoint(in: [], to: now) == nil)
        let user = P.wave(M.cpuUser, 0.35), system = P.wave(M.cpuSystem, 0.10), card = U.historyCard(title: L10n.shared.text("metric.cpu.title"), series: [user, system]), label = try XCTUnwrap(card.accessibilityLabel())
        XCTAssertTrue(label.contains(L10n.shared.text("history.window.hour")))
        for item in [user, system] { try assertReading(title: item.display.title, series: item, in: label) }
        card.historyWindow = .day
        XCTAssertTrue(try XCTUnwrap(card.accessibilityLabel()).contains(L10n.shared.text("history.window.day")) && XCTUnwrap(U.historyCard(title: L10n.shared.text("metric.cpu.title")).accessibilityLabel()).contains(MetricFormatter.missing))
    }

    func testOnlyTheDiskActivityRowCarriesTheCumulativeTotals() throws {
        let diskView = diskPanel(), sensors = P.panel(.sensors)
        for (view, idx, expected) in [(diskView, try U.rowIndex("disk.activity", in: diskView), true), (diskView, try XCTUnwrap(diskView.rows.firstIndex { $0.id.hasPrefix("disk.volume.") }), false), (sensors, try XCTUnwrap(sensors.rows.firstIndex { $0.hasDetail }), false)] {
            XCTAssertEqual(view.detailTarget(row: idx, line: nil)?.showsDiskTotals, expected)
        }
    }

    func testTheDiskActivityHistoryCardAddsTheCumulativeRow() {
        let totals = DiskByteTotals(read: 898_450_000_000, write: 1_534_000_000_000), formatted = HistoryPanelView.totalsText(totals)
        XCTAssertTrue([HistoryPanelView.preferredSize(showsDiskTotals: false).height, HistoryPanelView.preferredSize(showsDiskTotals: true).height] == [216, 241]
                      && [formatted.read, formatted.written, HistoryPanelView.totalsText(nil).read] == ["898.45 GB", "1.53 TB", MetricFormatter.missing])
        let totalsCard = U.historyCard(title: L10n.shared.text("panel.disk.activity"), showsDiskTotals: true)
        totalsCard.byteTotals = totals
        U.saveRender(totalsCard, named: "history-disk-totals", respectDarkEnv: true)
    }

    func testEveryFirstLevelCardSpeaksItsTitleAndReadings() throws {
        let cpuSeries = [P.wave(M.cpuFrequency, 3.19e9), P.wave(M.cpuTemperature, 61), P.wave(M.cpuUser, 0.06), P.wave(M.cpuSystem, 0.06)]
        let cpu = U.cardView(BuiltinCards.cpu(), snapshot: U.snapshot(cpuSeries, at: now)), label = try XCTUnwrap(cpu.accessibilityLabel())
        XCTAssertTrue(cpu.isAccessibilityElement() && cpu.accessibilityRole() == .group && label.hasPrefix(L10n.shared.text("popup.card.accessibility", L10n.shared.text("popup.cpu"), "")), label)
        for item in cpuSeries { try assertReading(title: item.display.title, series: item, in: label) }
        cpu.update(AppSnapshot(generatedAt: now))
        XCTAssertTrue(try XCTUnwrap(cpu.accessibilityLabel()).contains(MetricFormatter.missing))

        let comp = [("app", "metric.memory.composition.app", 23.9e9), ("wired", "metric.memory.composition.wired", 6.1e9), ("compressed", "metric.memory.composition.compressed", 2.2e9)].map { ($1, P.wave(M.memoryComposition, $2, attributes: ["component": $0])) }
        let memLabel = try XCTUnwrap(U.cardView(BuiltinCards.memory(), snapshot: U.snapshot([P.wave(M.memoryPressure, 0.29), P.wave(M.memoryUtilization, 0.65), P.wave(M.memoryLimit, 64e9)] + comp.map(\.1), at: now)).accessibilityLabel())
        for (key, item) in comp { try assertReading(title: .localized(LocalizationKey(rawValue: key)), series: item, in: memLabel) }

        let powerLabel = try XCTUnwrap(U.cardView(BuiltinCards.power(), snapshot: AppSnapshot(series: [P.wave(M.powerTotal, 10.1)] + U.powerComponents([("cpu", 3.5)], wave: true, at: now), battery: BatteryStatus(percent: 64, state: .charging, watts: 18, minutesRemaining: 42), generatedAt: now)).accessibilityLabel())
        XCTAssertTrue(powerLabel.contains("\(L10n.shared.text("popup.power.battery")) 64%") && powerLabel.contains(L10n.shared.text("battery.time.toFull", "0:42")), powerLabel)
    }

    func testTheTemperaturePanelListsEveryFanTheSnapshotReports() throws {
        func fanSnap(_ items: [(Int, Double, Double)], wave: Bool = false) -> AppSnapshot {
            U.snapshot(items.flatMap { i, rpm, util -> [ChartSeries] in
                let a: MetricAttributes = ["fan": "\(i)"]
                return wave ? [P.wave(M.fanSpeed, rpm, attributes: a), P.wave(M.fanUtilization, util, attributes: a)] : [U.series(M.fanSpeed, rpm, attributes: a, at: now), U.series(M.fanUtilization, util, attributes: a, at: now)]
            }, at: now)
        }
        let snapshot = fanSnap([(0, 1_200, 0.24), (1, 1_800, 0.36)], wave: true), view = P.panel(.sensors, snapshot: snapshot, fanCount: snapshot.fanIndices.count)
        let fans = try P.readouts("sensors.fans", in: view), texts = fans.map(view.readoutValueText)
        XCTAssertTrue(snapshot.fanIndices == [0, 1] && fans.count == 2 && texts.allSatisfy { $0.hasSuffix(" rpm") } && texts[0] != texts[1])
        XCTAssertEqual(view.preferredSize.height - P.panel(.sensors, snapshot: snapshot, fanCount: 1).preferredSize.height, DS.Metrics.readoutLineHeight, accuracy: 0.5)
        XCTAssertEqual(try P.readouts("sensors.fans", in: P.panel(.sensors, snapshot: snapshot, settings: ModulePanelSettings(processCount: 0, hiddenFans: [1]), fanCount: 2)).map { $0.value.attributes?["fan"] }, ["0"])

        let sparse = fanSnap([(1, 1_800, 0.36)]), controller = PopupController()
        var sensorSettings = ModulePanelSettings(processCount: 0, hiddenFans: [0])
        controller.dataSource.moduleSettings = { $0 == .sensors ? sensorSettings : .default(for: $0) }
        func livePanel() -> ModulePanelView { controller.panels.makeModulePanel(for: .sensors, snapshot: sparse, onSizeChange: {}).view }
        let liveView = livePanel(), sparseFans = try P.readouts("sensors.fans", in: liveView)
        XCTAssertTrue(sparse.fanIndices == [1] && sparseFans.map { $0.value.attributes?["fan"] } == ["1"] && liveView.readoutValueText(sparseFans[0]) == "1,800 rpm")
        sensorSettings.hiddenFans = [1]
        XCTAssertFalse(livePanel().rows.contains { $0.id == "sensors.fans" })
    }

    func testTheFrequencyCardSaysNotMonitoredWhenTheCollectorIsOff() throws {
        let descriptor = try M.cpuFrequency.descriptor(source: "local", resource: "local")
        let freqView = P.panel(.sensors, snapshot: AppSnapshot(descriptors: [descriptor.identity: descriptor], unavailable: [descriptor.identity: .notMonitored], hostResource: "local", generatedAt: now))
        let lines = try P.readouts("sensors.frequency", in: freqView)
        XCTAssertEqual([freqView.readoutValueText(lines[0]), freqView.readoutValueText(lines[2])], [L10n.shared.text("state.notMonitored"), MetricFormatter.missing])
    }

    func testUnmappedSensorReadingsHonorTemperatureRowsCap() throws {
        let snap = U.snapshot((1...8).map { U.series(M.temperature, 40 + Double($0), attributes: ["sensor": "Ts0\($0)"], at: now) }, at: now)
        let capped = P.panel(.sensors, snapshot: snap, settings: ModulePanelSettings(processCount: 0, temperatureRows: 3), sensorModel: "UnmappedMac99,1")
        XCTAssertTrue(capped.sensorLines().map(\.title) == ["Ts01", "Ts02", "Ts03"] && P.panel(.sensors, snapshot: snap, settings: ModulePanelSettings(processCount: 0, temperatureRows: 0), sensorModel: "UnmappedMac99,1").sensorLines().count == 8)
        XCTAssertEqual(capped.rowFrame(try U.rowIndex("sensors.temperature", in: capped)).height, capped.readoutsHeight(count: 3), accuracy: 0.5)
    }

    func testTheDiskProcessColumnsUseTheReferencesCompactRates() throws {
        let single = ModulePanelView.ProcessColumns.single, wide = ModulePanelView.ProcessColumns.singleWide, rw = ModulePanelView.ProcessColumns.readWrite
        XCTAssertEqual([single.valueWidth, single.totalWidth, wide.valueWidth, wide.totalWidth, rw.valueWidth, rw.gap, rw.totalWidth], [60, 60, 92, 92, 54, 6, 114])
        for (sort, format, expected) in [(ProcessSample.Sort.memory, ProcessFormat.sizeAndPercent, wide), (.memory, .size, single), (.memory, .usePercent, single), (.cpu, .sizeAndPercent, single)] { XCTAssertEqual(ModulePanelView.processColumns(for: sort, format: format), expected) }
        XCTAssertLessThanOrEqual(TextDraw.size("1.42 GB (8.9%)", font: DS.Font.processValue).width, wide.valueWidth)
        for (rate, expected) in [(nil, MetricFormatter.missing), (0, MetricFormatter.missing), (999, "999B"), (1_500, "2K"), (1_500_000, "1.5M"), (1_500_000_000, "1.5G")] as [(Double?, String)] { XCTAssertEqual(ModulePanelView.processRate(rate), expected) }
        let savedLocale = MetricFormatter.currentLocale
        defer { MetricFormatter.currentLocale = savedLocale }
        MetricFormatter.currentLocale = Locale(identifier: "de_DE")
        XCTAssertEqual(ModulePanelView.processRate(1_500_000), "1,5M")
        MetricFormatter.currentLocale = savedLocale

        // Peak pair layout keeps long localized labels from colliding.
        let peakRect = NSRect(x: 16, y: 0, width: 220, height: 16)
        let peaks = ModulePanelView.peakPairLayout(left: ("Peak Upload Throughput", "123.4 MB/s"), right: ("Peak Download Throughput", "987.6 MB/s"), in: peakRect)
        XCTAssertEqual(peaks.count, 2)
        XCTAssertLessThanOrEqual(peaks[0].value.maxX + 8, peaks[1].name.minX + 0.01)
        XCTAssertTrue(peaks[0].name.minX >= peakRect.minX && peaks[1].value.maxX <= peakRect.maxX + 0.01)
        XCTAssertEqual([ModulePanelView.processPlaceholder(for: nil, rows: []), ModulePanelView.processPlaceholder(for: [], rows: []), ModulePanelView.processPlaceholder(for: [], rows: U.sampleProcesses())], ["panel.processes.loading", "panel.processes.empty", nil])
        for language in ResolvedLanguage.allCases {
            let table = try XCTUnwrap(L10n.tables[language])
            for key in ["panel.processes.loading", "panel.processes.empty", "panel.processes.read.short", "panel.processes.scope.user", "panel.processes.write.short"] { XCTAssertNotEqual(try XCTUnwrap(table[key]), key, language.rawValue) }
        }
        U.saveRender(P.panel(.disk), named: "disk-panel-processes-loading", respectDarkEnv: true)
        for (cols, hasRows, placeholder, expected) in [(rw, false, "panel.processes.loading" as LocalizationKey?, ModulePanelView.ProcessTitleRow.reason("panel.processes.loading")), (rw, false, nil, .dash), (rw, true, "panel.processes.loading", .readWriteHeaders), (single, true, nil, .scope("panel.processes.scope.user")), (single, true, "panel.processes.loading", .scope("panel.processes.scope.user"))] {
            XCTAssertEqual(ModulePanelView.ProcessTitleRow(columns: cols, hasRows: hasRows, placeholder: placeholder), expected)
        }
        let headerWidth: CGFloat = 240
        for (titleRow, columns, expectedTrailing) in [
            (ModulePanelView.ProcessTitleRow.readWriteHeaders, rw, rw.totalWidth), (.scope("panel.processes.scope.user"), single, TextDraw.width(L10n.shared.text("panel.processes.scope.user"), font: DS.Font.sectionHeader)),
            (.reason("panel.processes.loading"), single, TextDraw.width(L10n.shared.text("panel.processes.loading"), font: DS.Font.blockLegendValue)), (.reason("panel.processes.empty"), single, TextDraw.width(L10n.shared.text("panel.processes.empty"), font: DS.Font.blockLegendValue)), (.dash, single, TextDraw.width(MetricFormatter.missing, font: DS.Font.blockLegendValue)),
        ] {
            let leading = ModulePanelView.processHeaderLeadingWidth(for: titleRow, columns: columns, width: headerWidth)
            XCTAssertEqual(leading, max(0, headerWidth - expectedTrailing - 6), accuracy: 0.5)
            XCTAssertTrue(leading < headerWidth - 6 && ModulePanelView.processHeaderLeadingWidth(for: titleRow, columns: columns, width: 4) == 0)
        }
        let longTitlePanel = ModulePanelView(model: PopupPanelModel(module: .cpu, rows: [PanelRow(id: "cpu.processes", title: .literal("Very Long Localized Process Table Title That Must Truncate"), value: nil, content: .processes(sort: .cpu, limit: 2))]), snapshot: .empty, processes: U.sampleProcesses())
        longTitlePanel.frame = NSRect(x: 0, y: 0, width: 160, height: 80)
        for dir in [NSUserInterfaceLayoutDirection.leftToRight, .rightToLeft] {
            longTitlePanel.userInterfaceLayoutDirection = dir
            XCTAssertNotNil(U.renderBitmap(longTitlePanel, appearance: .aqua))
        }
        let content = NSRect(x: 12, y: 0, width: 277, height: 100), read = rw.valueRect(index: 0, in: content), write = rw.valueRect(index: 1, in: content)
        U.assertApprox([(read.width, rw.valueWidth), (write.width, rw.valueWidth), (read.maxX, write.minX - rw.gap), (write.maxX, content.maxX)])
        XCTAssertEqual([ModulePanelView.volumePercentText(for: 0.0), ModulePanelView.volumePercentText(for: 0.42), ModulePanelView.volumePercentText(for: nil)], ["0", "42", MetricFormatter.missing])
        let view = ModulePanelView(model: PanelCatalog.model(for: .cpu), snapshot: .empty, processes: nil, combineProcesses: true)
        view.update(.empty, processes: nil)
        XCTAssertTrue(view.processes == nil && ModulePanelView.processPlaceholder(for: view.processes, rows: []) == "panel.processes.loading")
        U.withFreshProcessCache {
            XCTAssertEqual(ModulePanelView.processPresentation(for: ProcessSample(pid: 999_999, name: "synthetic-tool", cpuFraction: 0.1, memoryBytes: 1_024)).displayName, "synthetic-tool")
            let count = ModulePanelView.maxCachedIcons + 25
            U.fillProcessCache(count: count, pidBase: 60_000, prefix: "tool", dir: "/usr/bin", icon: NSImage(size: NSSize(width: 14, height: 14)))
            U.fillProcessCache(count: count, pidBase: 70_000, prefix: "missing", dir: "/missing", icon: nil)
            XCTAssertTrue([ProcessPresentationCache.entries.count, ProcessPresentationCache.icons.count, ProcessPresentationCache.missingIcons.count].allSatisfy { $0 <= ModulePanelView.maxCachedIcons })
        }
    }

    func testPanelEdgeCasesGuardDuplicateOrderExtremeVolumesStaleScalesAndTinyBounds() throws {
        let cpuView = P.panel(.cpu)
        (cpuView.isEditing, cpuView.editingOrder) = (true, ["cpu.uptime", "cpu.load", "cpu.uptime", "cpu.cores", "cpu.load"])
        let ids = cpuView.rows.map(\.id)
        XCTAssertTrue(ids.prefix(3) == ["cpu.uptime", "cpu.load", "cpu.cores"] && Set(ids).count == ids.count)

        let attrs: MetricAttributes = ["volume": "Huge", "mount": "/Volumes/huge"]
        func usage(_ used: Double, _ available: Double, purgeable: Double? = nil) -> VolumeUsage? {
            ModulePanelView.volumeUsage(in: U.snapshot([U.series(M.diskVolumeUsed, used, attributes: attrs, at: now), U.series(M.diskVolumeAvailable, available, attributes: attrs, at: now)] + (purgeable.map { [U.series(M.diskVolumePurgeable, $0, attributes: attrs, at: now)] } ?? []), at: now), mount: "/Volumes/huge")
        }
        // APFS Finder-style available = rawFree + purgeable: volumeUsage must not double-subtract purgeable.
        let apfs = try XCTUnwrap(usage(400_000_000_000, 100_000_000_000, purgeable: 25_000_000_000))
        XCTAssertEqual([apfs.totalBytes, apfs.usedBytes, apfs.availableBytes, apfs.purgeableBytes], [500_000_000_000, 425_000_000_000, 75_000_000_000, 25_000_000_000])
        XCTAssertEqual(apfs.pieces(showingPurgeable: true).map(\.bytes), [400_000_000_000, 25_000_000_000, 75_000_000_000])
        XCTAssertEqual(apfs.pieces(showingPurgeable: false).map(\.bytes), [425_000_000_000, 75_000_000_000])
        let overPurgeable = try XCTUnwrap(usage(400, 100, purgeable: 150))
        XCTAssertEqual(overPurgeable.pieces(showingPurgeable: true).map(\.bytes), [400, 100, 0])
        XCTAssertEqual(overPurgeable.pieces(showingPurgeable: false).map(\.bytes), [500, 0])
        let noPurgeable = try XCTUnwrap(usage(400, 100))
        XCTAssertEqual(noPurgeable.pieces(showingPurgeable: true).map(\.bytes), [400, nil, 100])

        let maxSafe = UInt64(Double(UInt64.max).nextDown), clamped = try XCTUnwrap(usage(Double(UInt64.max), Double(UInt64.max), purgeable: 1e20))
        XCTAssertTrue(try [clamped.totalBytes, clamped.availableBytes, clamped.purgeableBytes] == [maxSafe, 0, maxSafe] && clamped.pieces(showingPurgeable: true).count == 3
                      && XCTUnwrap(usage(500, 500, purgeable: 1e20)).purgeableBytes == 500 && usage(.greatestFiniteMagnitude, .greatestFiniteMagnitude) == nil && XCTUnwrap(usage(400, 600, purgeable: -10)).purgeableBytes == nil)

        let stale = U.stale(at: now), memPanel = P.panel(.memory, snapshot: U.snapshot([U.series(M.memoryLimit, 64e9, at: now, freshness: stale), U.series(M.memoryUtilization, 0.5, at: now)], at: now))
        let compIndex = try U.rowIndex("memory.composition", in: memPanel)
        XCTAssertTrue(ModulePanelView.peakText(for: U.diskIO("read", 5_000_000, at: now, freshness: stale)) == MetricFormatter.missing && memPanel.detailTarget(row: compIndex, line: nil)?.scaleMaximum == nil)
        memPanel.frame = NSRect(x: 0, y: 0, width: 4, height: 4)
        XCTAssertTrue(memPanel.contentRect(in: memPanel.frame, insetY: 10).size == .zero && memPanel.plateRect(for: compIndex).width >= 0 && memPanel.lineRect(row: compIndex, line: 0).width >= 0)
    }

    func testRowFrameRefreshLayoutCachingAndHoverHitTesting() throws {
        func assertCachedFrames(_ view: ModulePanelView, line: UInt = #line) { XCTAssertEqual(view.rowFrames, view.measureRows(), line: line) }
        let cpu = P.panel(.cpu, processes: U.sampleProcesses())
        cpu.beginEditing(order: [], hidden: [])
        let beforeCoresH = cpu.rowFrame(0).height, beforeProcessesH = cpu.rowFrame(1).height
        XCTAssertNotEqual(beforeCoresH, beforeProcessesH)
        cpu.draggingGroup = "cpu.cores"
        cpu.moveDraggedGroup(to: 2)
        XCTAssertEqual(cpu.rows.map(\.id).prefix(2), ["cpu.processes", "cpu.cores"])
        U.assertApprox([(cpu.rowFrame(0).height, beforeProcessesH), (cpu.rowFrame(1).minY, cpu.rowFrame(0).maxY), (cpu.rowFrame(1).height, beforeCoresH)])
        assertCachedFrames(cpu)

        let tempRef = MetricRef.local(M.cpuTemperature.name), members = ["Core 1", "Core 2"].map { PanelReadout(title: .literal($0), value: tempRef, fraction: tempRef, scaleMaximum: 100) }
        let sensors = ModulePanelView(model: PopupPanelModel(module: .sensors, rows: [
            PanelRow(id: "sensors.groups", title: .literal("Groups"), value: nil, content: .sensorGroups([PanelSensorGroup(id: "cpu", title: .literal("CPU"), members: members)])),
            PanelRow(id: "sensors.tail", title: .literal("Tail"), value: nil, content: .readouts([members[0]])),
        ]), snapshot: U.panelSnapshot(at: now))
        sensors.frame = NSRect(origin: .zero, size: sensors.preferredSize)
        let collapsedGroup = sensors.rowFrame(0), collapsedTail = sensors.rowFrame(1), delta = CGFloat(members.count) * DS.Metrics.readoutLineHeight
        sensors.toggleSensorGroup("cpu")
        U.assertApprox([(sensors.rowFrame(0).height, collapsedGroup.height + delta), (sensors.rowFrame(1).minY, collapsedTail.minY + delta)])
        assertCachedFrames(sensors)
        sensors.toggleSensorGroup("cpu")
        XCTAssertEqual([sensors.rowFrame(0), sensors.rowFrame(1)], [collapsedGroup, collapsedTail])

        let oneAddr = [NetworkAddress(text: "192.168.1.5", kind: .ipv4)], net = networkPanel(snapshot: networkAddressSnapshot(oneAddr, includeInactive: true))
        let addrIdx = try U.rowIndex("network.addresses", in: net), inactiveIdx = try U.rowIndex("network.inactive", in: net)
        let addrBefore = net.rowFrame(addrIdx), inactiveBefore = net.rowFrame(inactiveIdx)
        net.update(networkAddressSnapshot(oneAddr + [NetworkAddress(text: "2001:db8::5", kind: .securedIPv6)], includeInactive: true))
        XCTAssertTrue(net.rowFrame(addrIdx).height > addrBefore.height && net.rowFrame(inactiveIdx).minY > inactiveBefore.minY)
        assertCachedFrames(net)

        let trendCPU = P.panel(.cpu, showsTrendViewport: true), defaultFirstY = trendCPU.rowFrame(0).minY
        trendCPU.activateDetail(row: try U.rowIndex("cpu.uptime", in: trendCPU))
        XCTAssertNotEqual(trendCPU.rowFrame(0).minY, defaultFirstY)
        assertCachedFrames(trendCPU)
        trendCPU.resetTrend()
        trendCPU.frame.size.width += 30
        U.assertApprox([(trendCPU.rowFrame(0).minY, defaultFirstY), (trendCPU.rowFrame(0).width, trendCPU.bounds.width)])

        let cachedCPU = corePanel(count: 12, efficiency: 4) { Double(10 + $0 * 5) / 100 }, coresIdx = try U.rowIndex("cpu.cores", in: cachedCPU)
        _ = U.renderBitmap(cachedCPU, appearance: .darkAqua)
        let steadyBuilds = [cachedCPU.resolvedGroupsBuildCount, cachedCPU.rowFramesBuildCount]
        _ = (cachedCPU.preferredSize, cachedCPU.rows, cachedCPU.rowFrame(0))
        for bar in cachedCPU.coreBarLayout() {
            let hit = try XCTUnwrap(cachedCPU.coreBarHitRect(index: bar.index))
            XCTAssertEqual(cachedCPU.lineIndex(at: NSPoint(x: hit.midX, y: hit.midY), row: coresIdx), bar.index)
        }
        _ = U.renderBitmap(cachedCPU, appearance: .darkAqua)
        XCTAssertEqual([cachedCPU.resolvedGroupsBuildCount, cachedCPU.rowFramesBuildCount], steadyBuilds)
        cachedCPU.update(cachedCPU.snapshot)
        _ = U.renderBitmap(cachedCPU, appearance: .darkAqua)
        XCTAssertEqual([cachedCPU.resolvedGroupsBuildCount, cachedCPU.rowFramesBuildCount], steadyBuilds.map { $0 + 1 })

        let power = P.panel(.power, snapshot: P.powerSnap(total: 12, components: [("cpu", 5.0), ("gpu", 3.0), ("ane", 2.0), ("memory", 2.0)], wave: true))
        for line in 0..<4 {
            let rect = power.lineRect(row: 0, line: line)
            XCTAssertEqual(power.lineIndex(at: NSPoint(x: rect.midX, y: rect.midY), row: 0), line)
        }
    }

    func testSwapBarRTLAndStackedMirroredPairFallbackRendering() throws {
        let view = P.panel(.memory, snapshot: U.snapshot([P.wave(M.memorySwapUsed, 2e9), P.wave(M.memorySwapLimit, 8e9)], at: now))
        let content = view.contentRect(in: view.rowFrame(try U.rowIndex("memory.swap", in: view)))
        let left = NSPoint(x: content.minX + 10, y: content.minY + 27), right = NSPoint(x: content.maxX - 10, y: content.minY + 27)
        for (dir, filled, empty) in [(NSUserInterfaceLayoutDirection.leftToRight, left, right), (.rightToLeft, right, left)] {
            view.userInterfaceLayoutDirection = dir
            let (rep, scale) = try U.renderScaledBitmap(view)
            try U.assertPixelRole(rep, scale: scale, at: filled, role: .accent)
            try U.assertPixelRole(rep, scale: scale, at: empty, role: .accent, matches: false)
        }

        final class StackedPairProbeView: FlippedLeafView {
            var up: [ChartPoint] = [], down: [ChartPoint] = [], upColor: NSColor?, downColor: NSColor?
            override func draw(_ dirtyRect: NSRect) { drawMirroredPair(up: up, down: down, columns: 2, cadence: 1, style: .stacked, upColor: upColor, downColor: downColor, rule: .solid(thickness: 1), in: bounds) }
        }
        try U.withVisualDefaults(theme: .aurora, chartStyle: .fineTicks) {
            let probe = StackedPairProbeView(frame: NSRect(x: 0, y: 0, width: 40, height: 100))
            probe.downColor = DS.Color.data(.primary)
            for (up, upColor, down, expected, emptyPt) in [
                ([(0.0, 50.0), (1, 50)], DS.Color.data(.secondary) as NSColor?, [(0.0, 50.0), (1, 0)], [(NSPoint(x: 10, y: 75), ColorRole.primary), (NSPoint(x: 10, y: 25), .secondary), (NSPoint(x: 30, y: 75), .secondary)], NSPoint(x: 30, y: 25)),
                ([], nil, [(0, 50), (1, 100)], [(NSPoint(x: 10, y: 75), .primary), (NSPoint(x: 30, y: 25), .primary)], NSPoint(x: 10, y: 25)),
            ] {
                (probe.up, probe.upColor, probe.down) = (U.points(up, from: now), upColor, U.points(down, from: now))
                let (rep, scale) = try U.renderScaledBitmap(probe)
                for (pt, role) in expected { try U.assertPixelRole(rep, scale: scale, at: pt, role: role) }
                XCTAssertLessThan(try U.srgbPixel(rep, scale: scale, emptyPt.x, emptyPt.y).alphaComponent, 0.05)
            }
        }
    }

    func testCPUProcessValueDefaultsAndCLIIconIsolation() throws {
        let sample = ProcessSample(pid: 42, name: "worker", cpuFraction: 1.5, memoryBytes: 1_024)
        let defaultView = ModulePanelView(model: PanelCatalog.model(for: .cpu), snapshot: .empty), machineView = ModulePanelView(model: PanelCatalog.model(for: .cpu), snapshot: .empty, processFormat: .percentOfMachine)
        let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        XCTAssertTrue(defaultView.processFormat == .percentPerCore && defaultView.processValue(sample, sort: .cpu) == "150.0%"
                      && machineView.processValue(sample, sort: .cpu) == MetricFormatter.shared.string(value: sample.cpuFraction / cores, format: .ratio(fractionDigits: 1)))

        try U.withFreshProcessCache {
            let cliIcon = U.solidIcon(.systemRed), guiIcon = U.solidIcon(.systemBlue), cliPath = "/usr/bin/swift"
            let cliSample = ProcessSample(pid: 88_123, name: "swift", cpuFraction: 0.2, memoryBytes: 1_024)
            let redPixel = try XCTUnwrap(try U.bitmap(cliIcon).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
            var iconLoads = 0
            @MainActor func assertCLIIcon(expectedLoads: Int) throws {
                let resolved = ModulePanelView.processPresentation(for: cliSample, executablePath: { _ in cliPath }, runningApp: { _ in ("Safari", "/Applications/Safari.app", guiIcon) }, iconLoader: { path in
                    XCTAssertEqual(path, cliPath)
                    iconLoads += 1
                    return cliIcon
                })
                let pixel = try XCTUnwrap(try U.bitmap(try XCTUnwrap(resolved.icon)).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
                XCTAssertTrue(iconLoads == expectedLoads && U.colorDistance(pixel, redPixel) < 0.05)
            }
            try assertCLIIcon(expectedLoads: 1)
            U.fillProcessCache(count: ModulePanelView.maxCachedIcons + 10, pidBase: 89_000, prefix: "other", dir: "/usr/bin", icon: cliIcon)
            try assertCLIIcon(expectedLoads: 2)
        }
    }
}

/// Detail cards (GPU frequency, uptime, interface, volume), R5 freshness, and power flow.
@MainActor
final class DetailCardAndFreshnessTests: XCTestCase {
    private let fresh = Freshness.fresh(receivedAt: testNow), stopped = U.stale(reason: .sourceStopped, at: testNow)
    private let wifi = NetworkWiFi(phyMode: "802.11ax", band: "5GHz", transmitRateMbps: 1200, rssi: -52, noise: -92, channel: "44 (80 Mhz)")
    private func s(_ m: BuiltinMetric, _ v: Double, _ f: Freshness, _ a: MetricAttributes = [:]) -> ChartSeries { U.series(m, v, attributes: a, at: testNow, freshness: f) }
    private func interface(wifi: NetworkWiFi?) -> NetworkInterfaceInfo {
        U.iface("en1", ip: "192.168.1.20", addresses: [NetworkAddress(text: "240e:3b1:2c60:42d0:1234:5678:9abc:def0", kind: .otherIPv6)], mac: "8C:85:90:11:22:33",
                ipv4: NetworkIPv4(addresses: ["192.168.1.20"], subnetMask: "255.255.255.0", router: "192.168.1.1", dns: ["192.168.1.1", "223.5.5.5"]),
                ipv6: NetworkIPv6(addresses: ["240e:3b1:2c60:42d0:1234:5678:9abc:def0"], router: "fe80::1", dns: ["240e:3b1::1"]), wifiInfo: wifi)
    }
    private func ifaceCard(_ iface: NetworkInterfaceInfo, frame: NSRect = .zero) -> InterfaceCardView {
        let view = InterfaceCardView(frame: frame)
        view.update(interface: iface)
        return view
    }
    private func centers(_ values: [Double], top: CGFloat = 44, height: CGFloat = DS.Metrics.powerFlowHeight, gap: CGFloat = DS.Metrics.powerFlowGap) -> [CGFloat] {
        ModulePanelView.powerFlowLabelCenters(values: values, top: top, height: height, gap: gap)
    }

    func testGPUFrequencyUptimeAndVolumeCards() throws {
        let hertz = 1.06e9
        let gpuCard = U.cardView(BuiltinCards.gpu(), snapshot: U.snapshot([U.series(M.gpuUtilization, 62, resource: "host"), U.series(M.gpuMemoryUtilization, 19, resource: "host"), U.series(M.gpuFrequency, hertz, resource: "host")], hostResource: "host"))
        let ring = try P.ring(labeled: L10n.shared.text("metric.gpu.frequency.short"), in: gpuCard), l1 = try XCTUnwrap(ring.segments.first)
        XCTAssertTrue(ring.valueText == GPUFrequencyScale.text(hertz) && ring.valueText?.hasSuffix("GHz") == true && l1.fraction > 0 && l1.fraction < 1)
        XCTAssertEqual(l1.fraction, GPUFrequencyScale.fraction(hertz), accuracy: 1e-12)

        let boot = testNow, rows = UptimeCardView.rows(bootTime: boot), missing = UptimeCardView.rows(bootTime: nil)
        XCTAssertTrue([UptimeCardView.width, UptimeCardView.cardHeight] == [170, 120] && UptimeCardView.preferredSize == NSSize(width: 170, height: 136)
                      && rows.map(\.label) == ["panel.uptime.poweredOn", "panel.uptime.awake", "panel.uptime.sleeping"].map { L10n.shared.text(LocalizationKey(rawValue: $0)) }
                      && rows.map(\.value) == [MetricFormatter.poweredOn(boot), L10n.shared.text("panel.uptime.unavailable"), L10n.shared.text("panel.uptime.unavailable")]
                      && missing[0].value == MetricFormatter.poweredOn(nil) && missing[0].value != MetricFormatter.poweredOn(boot))
        let uptimePanel = U.modulePanel(.cpu, snapshot: AppSnapshot(bootTime: boot)), uptimeIdx = try U.rowIndex("cpu.uptime", in: uptimePanel)
        let uptimeCard = UptimeCardView(frame: NSRect(origin: .zero, size: UptimeCardView.preferredSize))
        uptimeCard.update(bootTime: boot)
        XCTAssertTrue(try uptimePanel.rows[uptimeIdx].isUptimeRow && uptimePanel.rows[uptimeIdx].opensCard && XCTUnwrap(uptimePanel.detailTarget(row: uptimeIdx, line: nil)).isUptime && uptimeCard.rows.first?.value == MetricFormatter.poweredOn(boot) && uptimeCard.measuredHeight == 136)
        XCTAssertTrue(UptimeCardView.labelLineHeight > 12 && UptimeCardView.sideInset == 8 && uptimeCard.cardPlateRect.minX == 8 && uptimeCard.cardPlateRect.maxX == UptimeCardView.width - 8)

        let usage = try XCTUnwrap(VolumeUsage(totalBytes: 500_000_000_000, purgeableBytes: 25_000_000_000, availableBytes: 75_000_000_000))
        let full = P.volumeCard(usage, showPurgeable: true), compact = P.volumeCard(usage, showPurgeable: false)
        XCTAssertTrue(try VolumeCardView.preferredSize == NSSize(width: 220, height: 256) && full.usageCard.minY == 8 && full.noteCard.minY == full.usageCard.maxY
                      && full.listedSegments == [.used, .purgeable, .free] && compact.listedSegments == [.used, .free] && P.volumeCard(nil).listedSegments.isEmpty
                      && XCTUnwrap(compact.usage).pieces(showingPurgeable: false).map(\.bytes) == [425_000_000_000, 75_000_000_000])
        XCTAssertEqual(VolumeCardView.preferredSize.height - full.noteCard.maxY, 8.5, accuracy: 0.1)
        U.saveRender(full, named: "volume-card")
        U.saveRender(compact, named: "volume-card-no-purgeable")
        let volRow = PanelRow(id: "disk.volume./", title: .literal("Macintosh HD"), value: nil, content: .volume(utilization: .local(M.diskVolumeUtilization.name), available: .local(M.diskVolumeAvailable.name), usage: usage, mountPoint: "/"))
        XCTAssertTrue(ModulePanelView.volumeUsage(of: volRow) == usage && ModulePanelView.mountPoint(of: volRow) == "/" && ModulePanelView.mountPoint(of: PanelRow(id: "disk.activity", title: .literal("Activity"), value: nil)) == nil)
        for (rtl, align, dir) in [(false, NSTextAlignment.left, NSWritingDirection.leftToRight), (true, .right, .rightToLeft)] {
            let style = VolumeCardView.wrappingParagraphStyle(isRTL: rtl)
            XCTAssertTrue(style.alignment == align && style.baseWritingDirection == dir && style.lineBreakMode == .byWordWrapping)
        }
        full.userInterfaceLayoutDirection = .rightToLeft
        XCTAssertNotNil(U.renderBitmap(full, appearance: .darkAqua))
    }

    func testInterfaceCardSectionsWrappingExtremeRatesAndTinyBounds() throws {
        let sections = InterfaceCardView.sections(for: interface(wifi: wifi))
        XCTAssertEqual(sections.map(\.title), [L10n.shared.text("interface.card.interface"), "Wi-Fi", L10n.shared.text("interface.card.addresses"), "IPv4", "IPv6"])
        for (idx, names, values) in [(0, ["BSD", L10n.shared.text("interface.card.mac")] as [String]?, ["en1", "8C:85:90:11:22:33"] as [String]?), (1, nil, ["802.11ax (5GHz)", "1200 Mbps", "-52 dBm", "-92 dBm", "40 dB", "44 (80 Mhz)"]), (2, ["192.168.1.20", "240e:3b1:2c60:42d0:1234:5678:9abc:def0"], nil), (3, nil, ["255.255.255.0", "192.168.1.1", "192.168.1.1, 223.5.5.5"]), (4, nil, ["fe80::1", "240e:3b1::1"])] {
            if let names { XCTAssertEqual(sections[idx].rows.map(\.name), names) }
            if let values { XCTAssertEqual(sections[idx].rows.map(\.value), values) }
        }
        let without = InterfaceCardView.sections(for: interface(wifi: nil)), missing = InterfaceCardView.sections(for: U.iface("en7", service: nil, up: false))
        let row = PanelRow(id: "network.interface.en1", title: .literal("Wi-Fi"), value: nil, content: .interfaceRow(name: "Wi-Fi", symbol: .wifi, bsdName: "en1"))
        XCTAssertTrue(without.count == 4 && !without.contains { $0.title == "Wi-Fi" } && ifaceCard(interface(wifi: nil)).measuredHeight < 391 && ifaceCard(interface(wifi: wifi)).measuredHeight == 391
                      && missing[0].rows.last?.value == MetricFormatter.missing && missing.first { $0.title == L10n.shared.text("interface.card.addresses") }?.rows.map(\.name) == [MetricFormatter.missing] && !row.hasDetail && row.isInterfaceRow && row.opensCard)

        let twoLineIPv6 = "240e:3b1:2c60:42d0:1234:5678:9abc:def0", longIPv6 = "\(twoLineIPv6):1111:2222:3333:4444:5555:6666:7777:8888", textWidth = InterfaceCardView.width - InterfaceCardView.inset * 2 - 18
        func iface(_ extra: String? = nil) -> NetworkInterfaceInfo { U.iface("en0", service: "Ethernet", ip: "10.0.0.2", addresses: extra.map { [NetworkAddress(text: $0, kind: .otherIPv6)] } ?? []) }
        func expectedRows(_ text: String) -> CGFloat { max(1, ceil((text as NSString).boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: DS.Font.body]).height / 15)) }
        let singleView = ifaceCard(iface()), twoLineRows = expectedRows(twoLineIPv6), multiLineRows = expectedRows(longIPv6)
        XCTAssertTrue(ifaceCard(interface(wifi: nil)).measuredHeight > singleView.measuredHeight && twoLineRows >= 2 && multiLineRows > twoLineRows)
        for (addr, rows) in [(twoLineIPv6, twoLineRows), (longIPv6, multiLineRows)] { XCTAssertEqual(ifaceCard(iface(addr)).measuredHeight - singleView.measuredHeight, rows * 15, accuracy: 0.01) }
        func rateValue(for rate: Double?) throws -> String {
            let radio = NetworkWiFi(phyMode: "802.11ax", band: "5GHz", transmitRateMbps: rate, rssi: -50, noise: -90, channel: "36")
            return try XCTUnwrap(try XCTUnwrap(InterfaceCardView.sections(for: interface(wifi: radio)).first { $0.title == "Wi-Fi" }).rows.first { $0.name == L10n.shared.text("interface.card.transmitRate") }).value
        }
        for invalid in [Double.nan, .infinity, -.infinity, -5] { XCTAssertEqual(try rateValue(for: invalid), MetricFormatter.missing) }
        let extreme = try rateValue(for: 1e20)
        XCTAssertTrue(extreme.hasSuffix(" Mbps") && extreme != MetricFormatter.missing && U.renderBitmap(ifaceCard(interface(wifi: wifi), frame: NSRect(x: 0, y: 0, width: 4, height: 4))) != nil)
    }

    func testStaleSensorsMemoryVolumesCoreRingsAndCompositionWithholdVisuals() throws {
        let sensorRef = MetricRef.local(M.temperature.name, attributes: ["sensor": "cpu"]), line = PanelReadout(title: .literal("CPU"), value: sensorRef, fraction: sensorRef, scaleMaximum: 100)
        func sensorPanel(_ f: Freshness) -> ModulePanelView { U.modulePanel(.sensors, snapshot: U.snapshot([s(M.temperature, 54, f, ["sensor": "cpu"])])) }
        XCTAssertEqual(try XCTUnwrap(sensorPanel(fresh).gaugeFraction(sensorRef, line: line)), 0.54, accuracy: 0.001)
        for bad in [U.stale(), Freshness.unavailable(reason: .permissionDenied)] { XCTAssertNil(sensorPanel(bad).gaugeFraction(sensorRef, line: line)) }

        let memRef = MetricRef.local(M.memoryUtilization.name), attrs: MetricAttributes = ["volume": "Macintosh HD", "mount": "/"]
        func volSnap(_ f: Freshness) -> AppSnapshot { U.snapshot([s(M.diskVolumeUsed, 400e9, f, attrs), s(M.diskVolumeAvailable, 100e9, f, attrs)]) }
        let staleVolSnap = volSnap(stopped), volCard = P.volumeCard(ModulePanelView.volumeUsage(in: staleVolSnap, mount: "/"))
        XCTAssertTrue(ModulePanelView.latestValue(in: U.snapshot([s(M.memoryUtilization, 0.6, fresh)]), ref: memRef) == 0.6 && ModulePanelView.latestValue(in: U.snapshot([s(M.memoryUtilization, 0.6, stopped)]), ref: memRef) == nil
                      && ModulePanelView.volumeUsage(in: volSnap(fresh), mount: "/") != nil && ModulePanelView.volumeUsage(in: staleVolSnap, mount: "/") == nil && volCard.listedSegments.isEmpty && volCard.usage == nil)

        func corePanel(_ f: Freshness) -> ModulePanelView { U.modulePanel(.cpu, snapshot: U.snapshot([s(M.cpuUser, 0.2, f), s(M.cpuSystem, 0.1, f)] + U.cpuCoreSeries(count: 14, efficiencyCount: 6, freshness: f) { _ in 0.5 })) }
        U.assertApprox([(try XCTUnwrap(corePanel(fresh).coreRingFraction(index: 0)), 0.5), (try XCTUnwrap(corePanel(stopped).coreRingFraction(index: 0)), 0)], accuracy: 0.001)

        XCTAssertEqual(U.historyCard(title: "CPU", series: [s(M.cpuUser, 0.2, fresh), s(M.cpuSystem, 0.1, U.stale())], window: .fiveMinutes, scaleMaximum: 1, honorsFreshness: true).legendReadouts.map(\.value), ["20%", MetricFormatter.missing])
        func compositionRing(_ limitFreshness: Freshness) throws -> RingChartView {
            let states: [(String, Double)] = [("app", 6e9), ("wired", 1.5e9), ("compressed", 1e9), ("free", 7.5e9)]
            let snapshot = U.snapshot([s(M.memoryPressure, 0.23, fresh), s(M.memoryUtilization, 0.56, fresh), s(M.memoryLimit, 16e9, limitFreshness)] + states.map { s(M.memoryComposition, $1, fresh, ["state": $0]) })
            return try P.ring(labeled: L10n.shared.text("metric.memory.title"), in: U.cardView(BuiltinCards.memory(), snapshot: snapshot))
        }
        XCTAssertTrue(try !compositionRing(fresh).segments.isEmpty && compositionRing(stopped).segments.isEmpty)

        let powerView = CompositionLeafView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        powerView.update(.local(M.powerComponents.name), snapshot: U.snapshot([("cpu", 10.0, fresh), ("gpu", 20, stopped), ("ane", 0, fresh), ("memory", 0, fresh)].map { s(M.powerComponents, $1, $2, ["component": $0]) }))
        XCTAssertTrue(powerView.componentReadouts.count == 4 && powerView.componentReadouts.first { $0.value == MetricFormatter.missing }?.watts == 0)
        XCTAssertEqual(try XCTUnwrap(powerView.componentReadouts.first { $0.value != MetricFormatter.missing }).watts, 10, accuracy: 0.001)
    }

    func testPowerBranchHoverMissingTotalsAndZeroWattsGuards() throws {
        let view = U.modulePanel(.power, snapshot: P.powerSnap()), row = try XCTUnwrap(view.rows.firstIndex { if case .powerFlow = $0.content { true } else { false } }), frame = view.rowFrame(row)
        let ys = centers([5, 2.5, 0, 2.5], top: frame.minY + 44)
        let expected: [(LocalizationKey, String)] = [("metric.power.cpu", "cpu"), ("metric.power.gpu", "gpu"), ("panel.ane.short", "ane"), ("metric.power.memory", "memory")]
        XCTAssertEqual(ys.count, 4)
        for (line, center) in ys.enumerated() {
            let index = try XCTUnwrap(view.lineIndex(at: NSPoint(x: frame.midX, y: center), row: row)), target = try XCTUnwrap(view.detailTarget(row: row, line: index))
            XCTAssertTrue(index == line && target.refs == [.local(M.powerComponents.name, attributes: ["component": expected[line].1])] && target.title == L10n.shared.text(expected[line].0))
        }
        XCTAssertTrue(try XCTUnwrap(ys.last) < frame.maxY && ys[2] > ys[1])
        for values in [[5.0, 2.5, 0, 2.5], [0.01, 0.01, 0.01, 30], [30, 0.01, 0.01, 0.01], [1, 20, 1, 20], [10, 10, 10, 10]] {
            let list = centers(values)
            XCTAssertTrue(list.count == values.count && zip(list, list.dropFirst()).allSatisfy { $1 - $0 >= DS.Metrics.powerFlowLabelSpacing })
        }
        for (total, freshness): (Double?, Freshness?) in [(nil, nil), (10, stopped)] {
            let (rep, scale) = try U.renderScaledBitmap(U.modulePanel(.power, snapshot: P.powerSnap(total: total, totalFreshness: freshness, components: [("cpu", 5)])), appearance: nil)
            try U.assertPixelRole(rep, scale: scale, at: NSPoint(x: 19.5, y: 50), role: .accent, matches: false)
        }
        XCTAssertTrue(centers([10], height: 100, gap: 6) == [94] && centers([10, 10, 10, 10, 10], height: 100, gap: 6) == [54, 80, 106, 132, 158])
        XCTAssertEqual(centers([9.9, 0.1], height: 100, gap: 6).last ?? 0, 143, accuracy: 0.01)
        let zeroView = U.modulePanel(.power, snapshot: P.powerSnap(totalPoints: [(-1, 40), (0, 0)], components: [("cpu", 0), ("gpu", 0), ("ane", 0), ("memory", 0)]))
        let content = zeroView.contentRect(in: zeroView.rowFrame(0)), cols = ModulePanelView.powerFlowColumns(in: content, isRTL: false), (rep, scale) = try U.renderScaledBitmap(zeroView)
        for pt in [NSPoint(x: cols.rail.midX, y: content.minY + 50), NSPoint(x: cols.mid.midX, y: content.minY + 50), NSPoint(x: cols.mid.midX, y: content.minY + 94)] {
            try U.assertPixelRole(rep, scale: scale, at: pt, role: .accent, matches: false)
        }
    }
}

/// Temperature panel zone grouping, localization, display-mode switching, and disclosure toggles.
@MainActor
final class SensorGroupingTests: XCTestCase {
    private let sensorModel = "Mac16,11"
    private func entries() throws -> [SensorNameTable.Entry] { try XCTUnwrap(SensorNameTable.entries(forModel: sensorModel)) }
    private func sensorGroups(settings: ModulePanelSettings = .default(for: .sensors), file: StaticString = #filePath, line: UInt = #line) throws -> [PanelSensorGroup] {
        guard case .sensorGroups(let groups)? = PanelCatalog.model(for: .sensors, settings: settings, sensorModel: sensorModel).rows.first(where: { $0.id == "sensors.temperature" })?.content else {
            XCTFail("expected grouped temperature rows", file: file, line: line)
            throw CancellationError()
        }
        return groups
    }
    private func snapshot() throws -> AppSnapshot { U.snapshot(try entries().enumerated().map { U.series(M.temperature, 36 + Double($0.offset % 12), attributes: ["sensor": $0.element.key]) }) }

    func testThePanelDefaultsToFourGroupedLinesAndExpandsInPlace() throws {
        let groups = try sensorGroups(), snap = try snapshot(), view = U.modulePanel(.sensors, snapshot: snap, sensorModel: sensorModel), collapsed = view.preferredSize.height
        var allSettings = ModulePanelSettings.default(for: .sensors)
        allSettings.sensorsDisplayMode = .all
        XCTAssertTrue(try groups.map(\.id) == ["efficiency", "performance", "graphics", "system"] && groups.flatMap(\.members).count == entries().count && view.sensorGroupLineCount(groups) == groups.count && collapsed < U.modulePanel(.sensors, snapshot: snap, settings: allSettings, sensorModel: sensorModel).preferredSize.height)
        view.toggleSensorGroup("efficiency")
        XCTAssertTrue(view.sensorGroupLineCount(groups) == groups.count + (groups.first?.members.count ?? 0) && view.preferredSize.height > collapsed && view.sensorGroupLines(groups).first?.member == nil && view.sensorGroupLines(groups).dropFirst().first?.group.id == "efficiency")
        view.toggleSensorGroup("efficiency")
        XCTAssertTrue(view.preferredSize.height == collapsed && view.sensorGroupLineCount(groups) == groups.count)
    }

    func testSensorGroupLocalizationModeSwitchAndAccessibilityToggle() throws {
        try U.withLanguage(.simplifiedChinese) {
            let titles = try sensorGroups().map { L10n.shared.text($0.title) }
            XCTAssertTrue(titles == ["panel.efficiency.cores", "panel.performance.cores", "panel.graphics", "panel.sensors.system"].map { L10n.shared.text(LocalizationKey(rawValue: $0)) } && titles.last == L10n.tables[.simplifiedChinese]?["panel.sensors.system"])
        }
        let h = try SettingsTestHarness(settings: U.settings(for: .sensors) { $0.sensorsDisplayMode = .all }, module: .sensors, trackChanges: true)
        defer { h.close() }
        try h.assertPopup("settings.modules.sensorDisplay", selected: SensorsDisplayMode.all)
        U.selectPopup(try h.popup("settings.modules.sensorDisplay"), at: try XCTUnwrap(SensorsDisplayMode.allCases.firstIndex(of: .grouped)))
        let saved = try XCTUnwrap(h.written).panelSettings(for: .sensors)
        XCTAssertTrue(try saved.sensorsDisplayMode == .grouped && !sensorGroups(settings: saved).isEmpty)

        let view = U.modulePanel(.sensors, snapshot: try snapshot(), sensorModel: sensorModel, hosted: true), temperature = try U.rowIndex("sensors.temperature", in: view)
        let children = try XCTUnwrap(view.accessibilityChildren() as? [NSAccessibilityElement])
        for toggle in [{ view.activateDetail(row: temperature) }, { XCTAssertTrue(children[temperature].accessibilityPerformPress()) }] {
            for expected in [true, false] {
                toggle()
                XCTAssertEqual(view.expandedSensorGroups.contains("efficiency"), expected)
            }
        }
    }
}

/// Sensor panel line-level hover markers, whole-row washes on other panels, and tracking-area stability.
@MainActor
final class SensorHoverTests: XCTestCase {
    private let tempSensors: [(title: String, key: String, value: Double)] = [("Airflow", "airflow", 63), ("CPU Performance Core 4", "p4", 40), ("Wi-Fi", "wifi", 47)]
    private func sensorModel() -> PopupPanelModel {
        func readout(_ title: String, _ name: MetricName, _ attributes: MetricAttributes = [:]) -> PanelReadout { PanelReadout(title: .literal(title), value: .local(name, attributes: attributes)) }
        return PopupPanelModel(module: .sensors, rows: [
            PanelRow(id: "sensors.temperature", title: .literal("temperature"), value: nil, content: .readouts(tempSensors.map { readout($0.title, M.temperature.name, ["sensor": $0.key]) })),
            PanelRow(id: "sensors.fans", title: .literal("fans"), value: nil, content: .readouts([readout("Fan", M.fanSpeed.name, ["fan": "0"])])),
            PanelRow(id: "sensors.frequency", title: .literal("frequency"), value: nil, content: .readouts([readout("Efficiency", M.cpuFrequency.name, ["cluster": "E"])])),
        ])
    }
    private func hosted(_ model: PopupPanelModel? = nil) -> (view: ModulePanelView, window: NSWindow) {
        let snap = U.snapshot(tempSensors.map { U.series(M.temperature, $0.value, attributes: ["sensor": $0.key], resource: "host") }
                              + [U.series(M.fanSpeed, 1_200, attributes: ["fan": "0"], resource: "host"), U.series(M.fanUtilization, 0.24, attributes: ["fan": "0"], resource: "host"), U.series(M.cpuFrequency, 1_500, attributes: ["cluster": "E"], resource: "host")], hostResource: "host")
        let view = ModulePanelView(model: model ?? sensorModel(), snapshot: snap, showsTrendViewport: true)
        view.frame = NSRect(origin: .zero, size: view.preferredSize)
        view.layoutSubtreeIfNeeded()
        return (view, U.hostWindow(for: view))
    }

    func testSensorLineHoverMarkerTargetsAndExclusions() throws {
        let (view, window) = hosted(), temp = try U.rowIndex("sensors.temperature", in: view), initialFrame = try XCTUnwrap(view.trendViewport?.frame), lineTop = view.lineRect(row: temp, line: 1).minY
        P.hover(view, y: lineTop + 8, window: window)
        let wash = try XCTUnwrap(view.hoverHighlight(row: temp))
        U.assertApprox([(wash.minX, 8), (wash.width, view.bounds.width - 16), (wash.height, 15), (wash.minY, lineTop + 1)], accuracy: 0.01)
        for (line, expected) in [(1, "CPU Performance Core 4"), (2, "Wi-Fi")] {
            P.hover(view, y: view.lineRect(row: temp, line: line).minY + 8, window: window)
            XCTAssertTrue(view.trendTarget?.title == expected && view.trendViewport?.frame == initialFrame)
        }
        let (freshView, freshWindow) = hosted()
        P.hover(freshView, y: freshView.lineRect(row: temp, line: 0).minY - 8, window: freshWindow)
        XCTAssertTrue(freshView.hoverHighlight(row: temp) == nil && freshView.trendTarget == ModulePanelView.defaultTrendTarget(for: .sensors))
        for (rowID, expectedMetric) in [("sensors.fans", M.fanSpeed.name), ("sensors.frequency", M.cpuFrequency.name)] {
            let row = try U.rowIndex(rowID, in: view)
            P.hover(view, y: view.lineRect(row: row, line: 0).minY + 8, window: window)
            XCTAssertTrue(view.hoverHighlight(row: row) == nil && view.trendTarget?.refs.first?.name == expectedMetric)
        }
    }
    private func hoveredProcessWash(module: PopupModule, yOffset: CGFloat) throws -> (wash: NSRect, frame: NSRect) {
        let (view, window) = hosted(PopupPanelModel(module: module, rows: [PanelRow(id: "cpu.processes", title: .literal("Processes"), value: nil, content: .processes(sort: .cpu, limit: 3))]))
        let row = try U.rowIndex("cpu.processes", in: view), frame = view.rowFrame(row)
        P.hover(view, y: frame.minY + DS.Metrics.sectionTopPadding + yOffset, window: window)
        return (try XCTUnwrap(view.hoverHighlight(row: row)), frame)
    }
    func testOtherPanelsStillLightTheWholeRow() throws {
        let (wash, frame) = try hoveredProcessWash(module: .memory, yOffset: 30)
        U.assertApprox([(wash.minX, DS.Metrics.popupCardGap), (wash.width, frame.width - DS.Metrics.popupCardGap * 2), (wash.minY, frame.minY + DS.Metrics.popupCardGap / 2), (wash.height, frame.height - DS.Metrics.popupCardGap)], accuracy: 0.01)
        XCTAssertGreaterThan(wash.height, DS.Metrics.readoutLineHeight * 2)
    }
    func testTheFirstSectionWashFollowsTheSheetInset() throws {
        let (wash, frame) = try hoveredProcessWash(module: .cpu, yOffset: 20)
        U.assertApprox([(wash.minY, frame.minY + DS.Metrics.popupCardGap / 2), (wash.height, frame.height - DS.Metrics.popupCardGap)], accuracy: 0.01)
    }
    func testThePanelTrackingAreaIsNotRebuiltWhileTheGeometryIsUnchanged() {
        let (view, _) = hosted()
        view.updateTrackingAreas()
        let first = view.trackingAreas.first
        view.updateTrackingAreas()
        XCTAssertTrue(first != nil && view.trackingAreas.first === first)
        view.frame.size.height += 20
        view.updateTrackingAreas()
        XCTAssertFalse(view.trackingAreas.first === first)
    }
}

/// Second-level row VoiceOver proxies: roles, labels, help, press actions, and spoken values.
@MainActor
final class ModulePanelAccessibilityTests: XCTestCase {
    private func panel(_ module: PopupModule, snapshot: AppSnapshot = AppSnapshot(generatedAt: Date()), processes: [ProcessSample]? = nil) -> ModulePanelView { U.modulePanel(module, snapshot: snapshot, processes: processes, showsTrendViewport: true, hosted: true) }
    private func hostPanel(_ module: PopupModule, _ series: [(BuiltinMetric, Double, MetricAttributes)]) -> ModulePanelView { panel(module, snapshot: U.snapshot(series.map { U.series($0.0, $0.1, attributes: $0.2, resource: "host") }, hostResource: "host")) }
    private func axChildren(of view: ModulePanelView) throws -> [NSAccessibilityElement] { try XCTUnwrap(view.accessibilityChildren() as? [NSAccessibilityElement]) }
    private func ax(_ id: String, in view: ModulePanelView) throws -> NSAccessibilityElement { try axChildren(of: view)[try U.rowIndex(id, in: view)] }
    private func axValue(_ id: String, in view: ModulePanelView) throws -> String? { try ax(id, in: view).accessibilityValue() as? String }

    func testSecondLevelRowRolesHelpPressAndLiveNetworkProcessValues() throws {
        let cpu = panel(.cpu), cpuChildren = try axChildren(of: cpu)
        XCTAssertEqual(cpuChildren.count, cpu.rows.count)
        for (index, row) in cpu.rows.enumerated() {
            XCTAssertTrue(cpuChildren[index].accessibilityRole() == .button && cpuChildren[index].accessibilityLabel() == L10n.shared.text(row.title) && cpuChildren[index].accessibilityHelp() == L10n.shared.text(row.opensCard ? "panel.row.openHelp" : "panel.row.noDetailHelp", L10n.shared.text(row.title)))
        }
        let disk = panel(.disk), detail = try U.rowIndex("disk.activity", in: disk)
        var openedProcesses = false
        disk.onOpenProcess = { openedProcesses = true }
        XCTAssertTrue(try ax("disk.activity", in: disk).accessibilityPerformPress() && disk.lockedRow == detail && disk.hasLockedTrend && !openedProcesses && ax("disk.processes", in: disk).accessibilityPerformPress() && openedProcesses)
        let net = panel(.network), location = try U.rowIndex("network.location", in: net), row = net.rows[location]
        XCTAssertTrue(try !row.opensCard && ax("network.location", in: net).accessibilityHelp() == L10n.shared.text("panel.row.noDetailHelp", L10n.shared.text(row.title)))
        _ = try ax("network.location", in: net).accessibilityPerformPress()
        XCTAssertTrue(net.lockedRow == nil && !net.hasLockedTrend)

        var editOpened = 0, committed: [([String], [String])] = []
        (cpu.onOpenProcess, cpu.onPanelRowsChange) = ({ editOpened += 1 }, { committed.append(($0, $1)) })
        cpu.beginEditing(order: [], hidden: [])
        XCTAssertTrue(try !ax("cpu.processes", in: cpu).accessibilityPerformPress() && !ax("cpu.uptime", in: cpu).accessibilityPerformPress() && editOpened == 0 && cpu.lockedRow == nil)

        let removeAction = try XCTUnwrap(try ax("cpu.processes", in: cpu).accessibilityCustomActions()?.first)
        XCTAssertTrue(removeAction.name == L10n.shared.text("settings.modules.hide") && removeAction.handler?() == true && !cpu.rows.contains { $0.id == "cpu.processes" } && committed.last?.1 == ["cpu.processes"])
        for id in ["cpu.cores", "cpu.load"] { XCTAssertTrue(try ax(id, in: cpu).accessibilityPerformDelete()) }
        let lastOnly = try axChildren(of: cpu)
        XCTAssertTrue(lastOnly.count == 1 && (lastOnly[0].accessibilityCustomActions() ?? []).isEmpty && !lastOnly[0].accessibilityPerformDelete())

        try U.withFreshProcessCache {
            let sample = ProcessSample(pid: 91_001, name: "raw-helper-bin", cpuFraction: 0.4, memoryBytes: 1_024, diskReadBytesPerSecond: 2_000, diskWrittenBytesPerSecond: 4_000)
            XCTAssertEqual(ModulePanelView.processPresentation(for: sample, executablePath: { _ in nil }, runningApp: { _ in ("Friendly App", nil, nil) }, iconLoader: { _ in nil }).displayName, "Friendly App")
            let cpuValue = try XCTUnwrap(try axValue("cpu.processes", in: panel(.cpu, snapshot: .empty, processes: [sample]))), diskValue = try XCTUnwrap(try axValue("disk.processes", in: panel(.disk, snapshot: .empty, processes: [sample])))
            XCTAssertTrue(cpuValue.hasPrefix("Friendly App ") && !cpuValue.contains("raw-helper-bin") && diskValue.contains("Friendly App") && !diskValue.contains("raw-helper-bin"))
        }
    }
    func testNetworkCardRowsSpeakTheirLiveText() throws {
        let netLive = panel(.network, snapshot: AppSnapshot(network: NetworkDetails(interfaces: [U.iface("en0", service: "Ethernet", ip: "192.168.1.5"), U.iface("en2", service: nil, up: false), U.iface("en5", service: "Ethernet Adapter (en5)", up: false)], location: "Automatic")))
        for (id, expected) in [("network.location", "Automatic"), ("network.inactive", "en2, Ethernet Adapter (en5)"), ("network.interface.en0", "192.168.1.5")] { XCTAssertEqual(try axValue(id, in: netLive), expected) }
    }
    func testACompositionRowSpeaksEveryLineInTheCardsOrder() throws {
        let view = hostPanel(.memory, [(M.memoryComposition, 2.0 * 1024 * 1024 * 1024, ["state": "app"]), (M.memoryComposition, 1024.0 * 1024 * 1024, ["state": "wired"])]), f = MetricFormatter()
        XCTAssertTrue(try XCTUnwrap(try axValue("memory.composition", in: view)).hasPrefix("\(L10n.shared.text("metric.memory.composition.app")) \(f.string(value: 2.0 * 1024 * 1024 * 1024, format: .bytes)) · \(L10n.shared.text("metric.memory.composition.wired")) \(f.string(value: 1024.0 * 1024 * 1024, format: .bytes))"))
    }
    func testASensorRowsSpokenValueKeepsTheFanUnit() throws { XCTAssertEqual(try axValue("sensors.fans", in: hostPanel(.sensors, [(M.fanSpeed, 1_285, ["fan": "0"])])), "\(L10n.shared.text("panel.fan")) 1,285 rpm") }
    func testAVolumeRowSpeaksItsAvailableSpace() throws {
        let attrs: MetricAttributes = ["volume": "Macintosh HD", "mount": "/"], available = 16.4e9
        XCTAssertEqual(try axValue("disk.volume./", in: hostPanel(.disk, [(M.diskVolumeUtilization, 0.97, attrs), (M.diskVolumeAvailable, available, attrs)])), L10n.shared.text("panel.disk.available", MetricFormatter().string(value: available, format: .bytes)))
    }
    func testThePagesRowSpeaksTheReferencesByteNotation() throws {
        XCTAssertEqual(try axValue("memory.pages", in: hostPanel(.memory, [(M.memoryPageIns, 57_800, [:]), (M.memoryPageOuts, 96_180, [:])])), "\(L10n.shared.text("metric.memory.page.ins.title")) 56 KB · \(L10n.shared.text("metric.memory.page.outs.title")) 94 KB")
    }
}
