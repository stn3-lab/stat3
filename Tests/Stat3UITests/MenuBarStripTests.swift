import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model
import Stat3Sources

/// The status item prints the metric a slot binds, never a built-in picked by name, and guards
/// every mode against stale or non-finite values.
@MainActor
final class MenuBarStripTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias M = BuiltinMetrics
    private let now = U.referenceDate, rootMount: MetricAttributes = ["mount": "/", "volume": "Macintosh HD"]
    private let cpuBinding = U.binding(M.cpuUtilization), memBinding = U.binding(M.memoryUtilization)
    private let pressureBinding = U.binding(M.memoryPressure), volumeBinding = U.binding(M.diskVolumeUtilization, chart: .sparkline)
    private let cpuStackedBinding = ChartBinding(chart: .stackedBars, metrics: [.local(M.cpuUser.name), .local(M.cpuSystem.name)])
    private let networkBinding = ChartBinding(chart: .mirroredBars, metrics: ["transmit", "receive"].map { .local(M.networkIO.name, attributes: ["direction": $0]) })
    private let diskBinding = ChartBinding(chart: .mirroredBars, metrics: ["read", "write"].map { .local(M.diskIO.name, attributes: ["direction": $0]) })

    private func options(_ configure: (inout MenuBarOptions) -> Void) -> MenuBarOptions {
        var opts = MenuBarOptions()
        configure(&opts)
        return opts
    }
    private func sparkline(_ ref: MetricRef) -> ChartBinding { ChartBinding(chart: .sparkline, metrics: [ref]) }
    private func element(_ binding: ChartBinding, options: MenuBarOptions = .default, snapshot: AppSnapshot, mode: MenuBarMode? = nil, presentation: MenuBarPresentation = .full) -> MenuBarStrip.Element {
        MenuBarStrip.element(for: binding, options: options, snapshot: snapshot, mode: mode, presentation: presentation)
    }
    private func ladderWidth(_ binding: ChartBinding, snapshot: AppSnapshot, mode: MenuBarMode, _ presentation: MenuBarPresentation) -> CGFloat { element(binding, snapshot: snapshot, mode: mode, presentation: presentation).width }
    private func stripImage(_ card: Card, mode: MenuBarMode? = nil, snapshot: AppSnapshot, presentation: MenuBarPresentation = .full, reservedWidths: [UUID: CGFloat] = [:]) throws -> NSImage {
        try XCTUnwrap(MenuBarStrip.image(cards: [card], modes: mode.map { [card.id.uuidString: $0] } ?? [:], snapshot: snapshot, presentations: presentation == .full ? [:] : [card.id: presentation], reservedWidths: reservedWidths))
    }
    private func stripBitmap(_ card: Card, mode: MenuBarMode? = nil, snapshot: AppSnapshot, presentation: MenuBarPresentation = .compact) throws -> NSBitmapImageRep { try U.bitmap(try stripImage(card, mode: mode, snapshot: snapshot, presentation: presentation)) }
    private func snapshot(_ series: [ChartSeries], network: NetworkDetails? = nil) -> AppSnapshot { U.snapshot(series, hostResource: "host", network: network, at: now) }
    private func s(_ metric: BuiltinMetric, _ value: Double, _ attributes: MetricAttributes = [:], freshness: Freshness? = nil) -> ChartSeries { U.series(metric, value, attributes: attributes, resource: "host", at: now, freshness: freshness, pointCount: 2) }
    private func cpuSnap(_ value: Double = 0.42, extra: [ChartSeries] = []) -> AppSnapshot { snapshot([s(M.cpuUtilization, value)] + extra) }
    private func coreSeries(_ values: [Double]) -> [ChartSeries] { values.enumerated().map { s(M.cpuCoreUtilization, $0.element, ["cpu": "\($0.offset)"]) } }
    private func diskIOSeries(read: Double, write: Double, freshness: Freshness? = nil) -> [ChartSeries] { [s(M.diskIO, read, ["direction": "read"], freshness: freshness), s(M.diskIO, write, ["direction": "write"], freshness: freshness)] }
    private func networkSnapshot(tx: Double, rx: Double, freshness: Freshness? = nil, extra: [ChartSeries] = []) -> AppSnapshot { snapshot([s(M.networkIO, tx, ["direction": "transmit"], freshness: freshness), s(M.networkIO, rx, ["direction": "receive"], freshness: freshness)] + extra) }
    private func memoryPairSnapshot(used: Double, limit: Double, extra: [ChartSeries] = []) -> AppSnapshot { snapshot([s(M.memoryUtilization, 0.5), s(M.memoryUsed, used), s(M.memoryLimit, limit)] + extra) }
    private func memoryCompositionSnapshot(limit: Double, extra: [ChartSeries] = []) -> AppSnapshot {
        snapshot([s(M.memoryPressure, 0.3), s(M.memoryLimit, limit)] + [("app", 4e9), ("wired", 3e9), ("compressed", 1e9)].map { s(M.memoryComposition, $1, ["state": $0]) } + extra)
    }
    private func iface(_ name: String, _ service: String? = nil, up: Bool = true, wifi: Bool = false, vpn: Bool = false) -> NetworkInterfaceInfo { U.iface(name, service: service, ip: up ? "192.168.1.5" : nil, up: up, wifi: wifi, vpn: vpn) }
    private func drawImage(size: NSSize, _ draw: @escaping @MainActor () -> Void) -> NSImage {
        NSImage(size: size, flipped: false) { _ in
            MainActor.assumeIsolated(draw)
            return true
        }
    }
    private func assertDraws(_ cells: [MenuBarStrip.Cell], in rect: NSRect, canvas: NSSize, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(drawImage(size: canvas) { cells.forEach { MenuBarStrip.draw(cell: $0, in: rect) } }.tiffRepresentation, file: file, line: line)
    }
    private func assertMemAndGPUOverrides(mode: MenuBarMode?, checkFullScale: Bool = false, line: UInt = #line) {
        let memEl = element(pressureBinding, options: options { $0.memoryDisplay = .appWiredCompressed }, snapshot: memoryCompositionSnapshot(limit: 16e9, extra: [s(M.memoryUtilization, 0.5)]), mode: mode)
        let gpuEl = element(U.binding(M.gpuUtilization), options: options { $0.gpuDisplay = .memory }, snapshot: snapshot([s(M.gpuUtilization, 0.7), s(M.gpuMemoryUtilization, 0.4)]), mode: mode)
        XCTAssertEqual([memEl.readout, gpuEl.readout], ["30%", "70%"], line: line)
        if checkFullScale { XCTAssertTrue(memEl.layers.map(\.fullScale) == [16e9, 16e9, 16e9] && gpuEl.layers.last?.points.last?.value == 0.4, line: line) }
    }

    func testSlotReadoutsCoresUsedFreeAndFallbackModes() {
        for (binding, snap, expected) in [
            (pressureBinding, cpuSnap(0.62, extra: [s(M.memoryUtilization, 0.62), s(M.memoryPressure, 0.24)]), "24%"),
            (cpuStackedBinding, snapshot([s(M.cpuUser, 0.12), s(M.cpuSystem, 0.08), s(M.cpuUtilization, 0.20)]), "20%"),
            (networkBinding, networkSnapshot(tx: 100_000, rx: 250_000), "250 KB/s"),
            (pressureBinding, cpuSnap(0.62), MetricFormatter.missing),
        ] { XCTAssertEqual(element(binding, snapshot: snap).readout, expected) }

        let cores = element(cpuBinding, snapshot: cpuSnap(0.5, extra: coreSeries([0.8, 0.2])), mode: .cores)
        let usedFree = element(memBinding, snapshot: memoryPairSnapshot(used: 8e9, limit: 16e9), mode: .usedFree)
        XCTAssertTrue(cores.mode == .cores && cores.cores.count == 2 && cores.width > 0 && usedFree.used != nil && usedFree.free != nil && usedFree.width > 0)

        let bytesSnap = snapshot([s(M.memoryUsed, 8e9)]), memory = U.binding(M.memoryUsed, chart: .sparkline)
        let dial = element(memory, snapshot: bytesSnap, mode: .pie), value = element(memory, snapshot: bytesSnap, mode: .value)
        XCTAssertTrue(dial.mode == .pie && dial.rendersAs == .value)
        XCTAssertEqual(dial.width, value.width, accuracy: 0.01)

        let snap = cpuSnap()
        for mode in MenuBarMode.allCases {
            XCTAssertEqual(element(cpuBinding, snapshot: snap, mode: mode).mode, mode)
            for presentation in MenuBarPresentation.allCases {
                let width = ladderWidth(cpuBinding, snapshot: snap, mode: mode, presentation)
                XCTAssertTrue(width.isFinite && (presentation == .hidden ? width == 0 : (width > 0 && width <= 120)), "\(mode) at \(presentation)")
            }
        }
    }

    func testGraphValueAndBandwidthLaddersShrinkAcrossPresentations() {
        let snap = cpuSnap(), netSnap = networkSnapshot(tx: 1_400_000, rx: 300_000)
        for (binding, s, mode, compactExact, iconOnlyExact): (ChartBinding, AppSnapshot, MenuBarMode, CGFloat?, CGFloat) in [(cpuBinding, snap, .graph, 30, 16), (networkBinding, netSnap, .bandwidth, nil, 15)] {
            let full = ladderWidth(binding, snapshot: s, mode: mode, .full), compact = ladderWidth(binding, snapshot: s, mode: mode, .compact)
            XCTAssertTrue(full > compact && ladderWidth(binding, snapshot: s, mode: mode, .abbreviated) < compact)
            if let compactExact { XCTAssertEqual(compact, compactExact, accuracy: 0.01) }
            XCTAssertEqual(ladderWidth(binding, snapshot: s, mode: mode, .iconOnly), iconOnlyExact, accuracy: 0.01)
        }
        XCTAssertTrue(ladderWidth(cpuBinding, snapshot: snap, mode: .graph, .hidden) == 0 && ladderWidth(cpuBinding, snapshot: snap, mode: .value, .full) > ladderWidth(cpuBinding, snapshot: snap, mode: .value, .abbreviated))
        XCTAssertEqual(ladderWidth(cpuBinding, snapshot: snap, mode: .value, .iconOnly), 15, accuracy: 0.01)
        XCTAssertEqual(MenuBarStrip.abbreviatedText("42%"), "42")
        for (input, expected) in [("1.4 MB/s", "1M"), ("300 KB/s", "300K"), ("1,024 MB", "1,024M"), ("48,2 GB", "48G"), ("1,024.5 MB", "1,024M"), ("1.024,5 MB", "1.024M"), ("0.125 GB", "0G"),
                                  ("1\u{202F}234,5\u{202F}MB", "1\u{202F}234M"), ("1\u{00A0}234\u{00A0}KB/s", "1\u{00A0}234K"), ("1 234 MB", "1 234M"), ("\u{2212}0.125 GB", "\u{2212}0G"), ("foo.bar", "foo.bar"), (nil, MetricFormatter.missing)] as [(String?, String)] {
            XCTAssertEqual(MenuBarStrip.shortReading(input), expected)
        }
    }

    func testNetworkDiskOptionsDisplayOverridesAndClusterBreakdown() {
        let rateSnap = networkSnapshot(tx: 100_000, rx: 22_000)
        for (edit, expected) in [({ $0.network.units = .magnitude }, "22 K"), ({ ($0.network.units, $0.network.decimals) = (.magnitude, .one) }, "22.0 K")] as [((inout MenuBarOptions) -> Void, String)] {
            XCTAssertEqual(element(networkBinding, options: options(edit), snapshot: rateSnap).readout, expected)
        }
        let arrowSnap = networkSnapshot(tx: 100_000, rx: 250_000, extra: [s(M.networkInterfaceIO, 2_000, ["direction": "transmit", "interface": "en0"]), s(M.networkInterfaceIO, 5_000, ["direction": "receive", "interface": "en0"])])
        let arrows = element(networkBinding, snapshot: arrowSnap), noArrows = element(networkBinding, options: options { $0.network.showArrows = false }, snapshot: arrowSnap)
        XCTAssertTrue(!noArrows.showArrows && noArrows.width < arrows.width)
        for (ifaceName, readout, up, down): (String, String, Double?, Double?) in [("en0", "5 KB/s", 2_000, 5_000), ("en9", MetricFormatter.missing, nil, nil)] {
            let el = element(networkBinding, options: options { $0.network.primaryInterface = ifaceName }, snapshot: arrowSnap)
            XCTAssertTrue(el.readout == readout && el.uploadBytes == up && el.downloadBytes == down)
        }
        let netAct = element(networkBinding, options: options { $0.network.activityThreshold = .tenKB }, snapshot: networkSnapshot(tx: 20_000, rx: 20_000), mode: .activity)
        let diskAct = element(diskBinding, options: options { $0.diskActivityThreshold = .tenKB }, snapshot: snapshot(diskIOSeries(read: 20_000, write: 20_000)), mode: .activity)
        XCTAssertTrue(netAct.activityThreshold == 10 * 1024 && netAct.width == 10 && diskAct.activityKind == .disk && diskAct.activityThreshold == 10 * 1024 && diskAct.width >= 46)

        let cpuSnap = snapshot([s(M.cpuUser, 0.12), s(M.cpuSystem, 0.08), s(M.cpuUtilization, 0.20), s(M.cpuPerformanceUtilization, 0.4), s(M.cpuEfficiencyUtilization, 0.2)])
        for (breakdown, expected, expectedReadout): (CPUGraphBreakdown, [Double?], String) in [(.performanceAndEfficiencyCores, [0.2, 0.4], "20%"), (.performanceCores, [0.4], "40%")] {
            let el = element(cpuStackedBinding, options: options { $0.cpuBreakdown = breakdown }, snapshot: cpuSnap)
            XCTAssertTrue(el.readout == expectedReadout && el.layers.map { $0.points.last?.value } == expected)
        }
        let partialCPU = snapshot([s(M.cpuUser, 0.12), s(M.cpuSystem, 0.08), s(M.cpuPerformanceUtilization, 0.4)])
        XCTAssertEqual(element(cpuStackedBinding, options: options { $0.cpuBreakdown = .performanceAndEfficiencyCores }, snapshot: partialCPU).layers.map { $0.points.last?.value }, [0.12, 0.08])
        assertMemAndGPUOverrides(mode: nil, checkFullScale: true)

        let clusterOpts = options { $0.cpuBreakdown = .performanceAndEfficiencyCores }
        for (overall, perf, eff, expectedReadout): (Double?, Double, Double, String) in [(0.65, 0.90, 0.80, "65%"), (1.0, 1.0, 1.0, "100%"), (nil, 0.90, 0.80, MetricFormatter.missing)] {
            let el = element(cpuStackedBinding, options: clusterOpts, snapshot: snapshot([s(M.cpuUser, 0.50), s(M.cpuSystem, 0.15), s(M.cpuPerformanceUtilization, perf), s(M.cpuEfficiencyUtilization, eff)] + (overall.map { [s(M.cpuUtilization, $0)] } ?? [])))
            XCTAssertTrue(el.readout == expectedReadout && el.layers.map { $0.points.last?.value } == [eff, perf])
        }
    }

    func testDiskVolumeSourcePicksTheBootVolumeByDefaultAndTheChosenMountAfterward() {
        let volSnap = snapshot([s(M.diskVolumeUtilization, 0.7, ["volume": "Data", "mount": "/Volumes/Data"]), s(M.diskVolumeUtilization, 0.4, rootMount)])
        for (mount, readout, layerVal): (String?, String, Double?) in [(nil, "40%", 0.4), ("/Volumes/Data", "70%", 0.7), ("/Volumes/Missing", MetricFormatter.missing, nil)] {
            let el = element(volumeBinding, options: options { $0.volume = mount }, snapshot: volSnap)
            XCTAssertTrue(el.readout == readout && (layerVal == nil || el.layers.first?.points.last?.value == layerVal))
        }
    }

    func testTemperatureSourcePicksTheChosenSensor() {
        U.withUnits(DisplayUnits(temperature: .celsius)) {
            let snap = snapshot([s(M.temperature, 40, ["sensor": "Ta0p"]), s(M.temperature, 60, ["sensor": "Tp01"])]), temperature = U.binding(M.temperature, chart: .sparkline)
            for (sensor, expected) in [("Tp01", "60°"), ("Tz99", MetricFormatter.missing)] { XCTAssertEqual(element(temperature, options: options { $0.sensor = sensor }, snapshot: snap).readout, expected) }
        }
    }

    func testTheFiveOldSensorMenuBarReadingsDrawAValue() {
        let sensorSnap = snapshot([s(M.temperature, 53, ["sensor": "Tp01"]), s(M.fanSpeed, 1_200, ["fan": "1"]), s(M.powerTotal, 12.5), s(M.cpuFrequency, 2_710_000_000)])
        for ref: MetricRef in [.local(M.temperature.name, attributes: ["sensor": "Tp01"]), .local(M.fanSpeed.name, attributes: ["fan": "1"]), .local(M.powerTotal.name), .local(M.cpuFrequency.name)] {
            XCTAssertNotEqual(element(sparkline(ref), snapshot: sensorSnap).readout, MetricFormatter.missing)
        }
    }

    func testAReservedWidthKeepsTheSlotWhenTheReadingShrinks() throws {
        let cpuCard = U.card(M.cpuUtilization), narrow = cpuSnap(0.09), wideWidth = try stripImage(cpuCard, snapshot: cpuSnap(0.99)).size.width
        XCTAssertGreaterThan(wideWidth, try stripImage(cpuCard, snapshot: narrow).size.width)
        XCTAssertEqual(try stripImage(cpuCard, snapshot: narrow, reservedWidths: [cpuCard.id: wideWidth]).size.width, wideWidth, accuracy: 0.001)

        let layout = U.menuBarLayout([cpuCard, U.card(M.gpuUtilization)]), snap = cpuSnap(), measured = MenuBarStrip.measure(cards: layout.cards, modes: layout.menuBarModes, options: layout.menuBarOptions, snapshot: snap)
        XCTAssertEqual(measured.count, 2)
        for item in measured {
            for presentation in MenuBarPresentation.allCases {
                let direct = element(item.binding, options: layout.menuBarOptions[item.card.id.uuidString] ?? .default, snapshot: snap, mode: item.mode, presentation: presentation)
                XCTAssertEqual(item.resolved(for: presentation).width, direct.width, accuracy: 0.001)
            }
        }
        let singlePass = try XCTUnwrap(MenuBarStrip.image(measured: measured, gap: 6)), directImage = try XCTUnwrap(MenuBarStrip.image(cards: layout.cards, snapshot: snap, gap: 6))
        U.assertApprox([(singlePass.size.width, directImage.size.width), (singlePass.size.height, directImage.size.height)], accuracy: 0.001)
        XCTAssertNotNil(singlePass.tiffRepresentation)

        let controller = U.statusItemController()
        controller.update(snapshot: snap, layout: layout, gap: 6)
        XCTAssertTrue((controller.button?.image?.size.width ?? 0) > 0 && controller.button?.toolTip?.contains("42%") == true && controller.button?.toolTip?.contains(L10n.shared.text("statusItem.note.gpuMissing")) == true)

        let graphCard = Card.singleChart(cpuBinding), graphMeasured = MenuBarStrip.measure(cards: [graphCard], modes: [graphCard.id.uuidString: .graph], snapshot: snap), item = try XCTUnwrap(graphMeasured.first)
        XCTAssertEqual(item.cache.count, 1)
        for (pres, expectedCount, msg) in [(MenuBarPresentation.full, 1, "full reuse"), (.compact, 2, "compact once")] {
            _ = item.resolved(for: pres)
            XCTAssertNotNil(try XCTUnwrap(MenuBarStrip.image(measured: graphMeasured, gap: 6, presentations: pres == .full ? [:] : [graphCard.id: pres])).tiffRepresentation)
            XCTAssertEqual(item.cache.count, expectedCount, msg)
        }
    }

    func testFractionsAutoScaleMissingSnapshotsAndGapHandling() throws {
        for (value, format, expected): (Double, MetricFormat, CGFloat?) in [(1.0, .percent(fractionDigits: 0), 0.01), (1.0, .ratio(fractionDigits: 0), 1.0), (50.0, .percent(fractionDigits: 1), 0.5), (0.5, .ratio(fractionDigits: 0), 0.5), (8e9, .bytes, nil), (.nan, .ratio(fractionDigits: 0), nil)] {
            if let expected { XCTAssertEqual(try XCTUnwrap(MenuBarStrip.fraction(value, format: format)), expected, accuracy: 0.0001) } else { XCTAssertNil(MenuBarStrip.fraction(value, format: format)) }
        }
        let percentMetric = MetricName("custom.percent")
        let percentSeries = U.customSeries(source: "local", resource: "host", name: percentMetric, points: [ChartPoint(timestamp: now, value: 1.0)], title: "Percent", format: .percent(fractionDigits: 0), at: now)
        XCTAssertEqual(try XCTUnwrap(element(ChartBinding(chart: .bars, metrics: [.local(percentMetric)]), snapshot: snapshot([percentSeries]), mode: .bar).ratio), 0.01, accuracy: 0.0001)

        let cpuCard = U.card(M.cpuUtilization, chart: .bars)
        for mode in [MenuBarMode.graph, .history] { XCTAssertEqual(U.opaquePixelCount(in: try stripBitmap(cpuCard, mode: mode, snapshot: .empty)), 0, "\(mode) must not fabricate bars") }
        let popBitmap = try stripBitmap(cpuCard, mode: .graph, snapshot: cpuSnap(0.8))
        XCTAssertGreaterThan(U.opaquePixelCount(in: popBitmap, yRange: 0..<(popBitmap.pixelsHigh - 3)), 0)

        let metric = MetricName("ai.tokens.rate"), format: MetricFormat = .number(fractionDigits: 1)
        let risingPoints = U.points([(-6, 25), (-4, 50), (-2, 75), (0, 100)], from: now), flatPoints = risingPoints.map { ChartPoint(timestamp: $0.timestamp, value: 100) }, risingLayer = MenuBarStrip.Layer(points: risingPoints, format: format)
        for (value, expected) in [(25.0, CGFloat(0.25)), (50.0, 0.50), (100.0, 1.0)] { XCTAssertEqual(try XCTUnwrap(MenuBarStrip.normalize(value, layer: risingLayer)), expected, accuracy: 0.0001) }
        XCTAssertNil(MenuBarStrip.normalize(50, layer: MenuBarStrip.Layer(points: [], format: format)))
        let otlpCard = Card.singleChart(ChartBinding(chart: .bars, metrics: [U.otlpRef(metric)]))
        func graphData(_ pts: [ChartPoint]) throws -> Data? { try stripImage(otlpCard, mode: .graph, snapshot: snapshot([U.customSeries(resource: "worker-1", name: metric, points: pts, title: "Tokens/s", format: format, at: now)]), presentation: .compact).tiffRepresentation }
        XCTAssertNotEqual(try graphData(risingPoints), try graphData(flatPoints))

        let offsets: [TimeInterval] = [-116, -114, -112, -110, -108, -8, -6, -4, -2, 0]
        let gapSnap = snapshot([("transmit", 500_000.0), ("receive", 800_000.0)].map { d, v in U.series(M.networkIO, points: offsets.map { ChartPoint(timestamp: now.addingTimeInterval($0), value: v) }, attributes: ["direction": d], resource: "host", at: now) })
        let bitmap = try stripBitmap(.singleChart(networkBinding), mode: .history, snapshot: gapSnap), width = bitmap.pixelsWide, height = bitmap.pixelsHigh, mid = height / 2
        func areaInk(_ xRange: Range<Int>) -> Int { U.opaquePixelCount(in: bitmap, xRange: xRange, yRange: 0..<(mid - 2)) + U.opaquePixelCount(in: bitmap, xRange: xRange, yRange: (mid + 3)..<height) }
        XCTAssertTrue(areaInk(0..<(width / 4)) > 0 && areaInk((width * 3 / 4)..<width) > 0 && areaInk((width / 3)..<(width * 2 / 3)) == 0)
    }

    func testLazySlotWorkStaleAndNonFiniteGuards() throws {
        let snap = memoryPairSnapshot(used: 8e9, limit: 16e9, extra: [s(M.diskVolumeUtilization, 0.4, rootMount), s(M.diskVolumeUsed, 200e9, rootMount), s(M.diskVolumeAvailable, 300e9, rootMount), s(M.cpuUtilization, 0.5)] + coreSeries((0..<64).map { Double($0 % 10) / 10.0 }))
        let valueElement = element(cpuBinding, snapshot: snap, mode: .value)
        XCTAssertTrue(valueElement.cores.isEmpty && valueElement.used == nil && valueElement.free == nil && valueElement.layers.isEmpty)
        let card = Card.singleChart(cpuBinding), measured = try XCTUnwrap(MenuBarStrip.measure(cards: [card], modes: [card.id.uuidString: .graph], snapshot: snap).first)
        XCTAssertEqual(measured.fullWidth, measured.resolved(for: .full).width, accuracy: 0.001)
        XCTAssertTrue(measured.resolved(for: .full).width > measured.resolved(for: .compact).width && measured.resolved(for: .hidden).width == 0 && measured.widths.count == MenuBarPresentation.allCases.count)

        let disk = element(U.binding(M.diskVolumeUtilization), snapshot: snap, mode: .usedFree), cores64 = element(cpuBinding, snapshot: snap, mode: .cores)
        XCTAssertTrue(try [disk.used, disk.free] == [MetricFormatter.shared.string(value: 200e9, format: M.diskVolumeUsed.display.format), MetricFormatter.shared.string(value: 300e9, format: M.diskVolumeAvailable.display.format)]
                      && cores64.cores.count == 64 && cores64.width <= 120 && stripImage(card, mode: .cores, snapshot: snap).size.width <= 120
                      && element(ChartBinding(chart: .value, metrics: [U.otlpRef("ai.tokens.rate")]), snapshot: .empty).label == "ai.tokens.rate")

        let stale = U.stale(-30, reason: .intervalMissed), staleNetSnap = networkSnapshot(tx: 500_000, rx: 900_000, freshness: stale)
        let netBandwidth = element(networkBinding, snapshot: staleNetSnap, mode: .bandwidth)
        XCTAssertTrue(try netBandwidth.uploadBytes == nil && netBandwidth.downloadBytes == nil && netBandwidth.readout == MetricFormatter.missing
                      && netBandwidth.cell(for: .full) == .bandwidth(up: MetricFormatter.missing, down: MetricFormatter.missing, arrows: true)
                      && element(networkBinding, snapshot: staleNetSnap, mode: .graph).layers.isEmpty && U.opaquePixelCount(in: stripBitmap(.singleChart(networkBinding), mode: .graph, snapshot: staleNetSnap)) == 0)

        let partialNet = element(networkBinding, snapshot: snapshot([s(M.networkIO, 500_000, ["direction": "transmit"], freshness: stale), s(M.networkIO, 250_000, ["direction": "receive"])]), mode: .graph)
        XCTAssertTrue(partialNet.uploadBytes == nil && partialNet.downloadBytes == 250_000 && partialNet.layers.count == 2 && partialNet.layers[0].points.isEmpty && !partialNet.layers[1].points.isEmpty)

        let diskActivity = element(diskBinding, snapshot: snapshot(diskIOSeries(read: 400_000, write: 800_000, freshness: stale)), mode: .activity)
        XCTAssertTrue(diskActivity.uploadBytes == nil && diskActivity.downloadBytes == nil && diskActivity.readout == MetricFormatter.missing)
        guard case .activity(let up, let down, _, _, let upActive, let downActive) = diskActivity.cell(for: .full) else { return XCTFail("expected .activity cell") }
        XCTAssertTrue(up == MetricFormatter.missing && down == MetricFormatter.missing && upActive == nil && downActive == nil)

        let staleCPUSnap = snapshot([s(M.cpuUtilization, 0.85, freshness: stale), s(M.cpuUser, 0.50, freshness: stale), s(M.cpuSystem, 0.15)])
        let staleCPUGraph = element(cpuBinding, snapshot: staleCPUSnap, mode: .graph), partialStack = element(cpuStackedBinding, snapshot: staleCPUSnap, mode: .graph)
        XCTAssertTrue(staleCPUGraph.readout == MetricFormatter.missing && staleCPUGraph.layers.isEmpty && partialStack.readout == "15%" && partialStack.layers.count == 1)

        let overrideFallback = element(pressureBinding, options: options { $0.memoryDisplay = .appWiredCompressed }, snapshot: memoryCompositionSnapshot(limit: .infinity))
        XCTAssertTrue(overrideFallback.layers.count == 1 && overrideFallback.layers.first?.fullScale == nil)
        for (used, limit) in [(Double.nan, 16e9), (8e9, Double.infinity), (-Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)] {
            let mem = element(memBinding, snapshot: memoryPairSnapshot(used: used, limit: limit), mode: .usedFree)
            XCTAssertTrue(mem.used == nil && mem.free == nil)
        }
        let badDisk = element(U.binding(M.diskVolumeUtilization), snapshot: snapshot([s(M.diskVolumeUtilization, 0.4, rootMount), s(M.diskVolumeUsed, .nan, rootMount), s(M.diskVolumeAvailable, .infinity, rootMount)]), mode: .usedFree)
        XCTAssertTrue(badDisk.used == nil && badDisk.free == nil)
        for pair in [(0.2, Double.nan), (Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)] {
            XCTAssertEqual(element(cpuStackedBinding, snapshot: snapshot([s(M.cpuUser, pair.0), s(M.cpuSystem, pair.1)]), mode: .graph).readout, MetricFormatter.missing)
        }
    }

    func testRingScalingDegenerateRectsThemeColorsAndInterfaceClassifications() throws {
        XCTAssertNil(MenuBarStrip.fraction(42, format: .temperature))
        let otlpTempDesc = try U.otlpDescriptor("ai.die.thermal", resource: "gpu-box", unit: .fahrenheit, semantics: .temperature)
        let ringSnap = AppSnapshot(series: [
            s(M.temperature, 42, ["sensor": "Tp01"]), s(M.powerTotal, 15), s(M.cpuFrequency, 2_250_000_000),
            U.customSeries(resource: "gpu-box", name: "ai.die.thermal", points: [ChartPoint(timestamp: now, value: 110.5)], title: "GPU Die Temp", format: .temperature, at: now),
            U.customSeries(resource: "gpu-box", name: "ai.tokens.rate", points: U.points([(-4, 25), (-2, 200), (0, 50)], from: now), title: "Tokens/s", format: .number(fractionDigits: 1), at: now),
        ], descriptors: [otlpTempDesc.identity: otlpTempDesc], hostResource: "host", generatedAt: now)
        for (binding, mode, expected): (ChartBinding, MenuBarMode, CGFloat) in [(sparkline(.local(M.temperature.name, attributes: ["sensor": "Tp01"])), .bar, 42.0 / 105.0), (U.binding(M.powerTotal, chart: .sparkline), .pie, 0.25), (U.binding(M.cpuFrequency, chart: .sparkline), .circular, 0.5), (sparkline(U.otlpRef("ai.die.thermal", resource: "gpu-box")), .bar, 0.5), (sparkline(U.otlpRef("ai.tokens.rate", resource: "gpu-box")), .circular, 0.25)] {
            XCTAssertEqual(try XCTUnwrap(element(binding, snapshot: ringSnap, mode: mode).ratio), expected, accuracy: 0.001)
        }

        let drawSnap = networkSnapshot(tx: 100_000, rx: 250_000, extra: [s(M.cpuUtilization, 0.5)] + coreSeries([0.7, 0.3]) + diskIOSeries(read: 50_000, write: 75_000))
        let cells = [(networkBinding, MenuBarMode.bandwidth), (diskBinding, .activity), (cpuBinding, .graph), (cpuBinding, .history), (networkBinding, .history), (cpuBinding, .cores), (cpuBinding, .bar), (cpuBinding, .pie), (cpuBinding, .circular), (networkBinding, .networkStatus)].map { element($0.0, snapshot: drawSnap, mode: $0.1).resolvedCell }
        for rect in [NSRect.zero, NSRect(x: 0, y: 0, width: 1, height: 1), NSRect(x: 0, y: 0, width: 4, height: 2)] { assertDraws(cells, in: rect, canvas: NSSize(width: 8, height: 8)) }

        let graph = element(cpuBinding, snapshot: drawSnap, mode: .graph), mirrored = element(networkBinding, snapshot: drawSnap, mode: .graph), cores = element(cpuBinding, snapshot: drawSnap, mode: .cores)
        for huge in [CGFloat(1e30), .greatestFiniteMagnitude] {
            assertDraws([.graph(.bars, width: huge, trailing: nil, mirrored: false, layers: graph.layers), .graph(.bars, width: huge, trailing: nil, mirrored: true, layers: mirrored.layers), .cores(width: huge, trailing: nil, colorRole: .primary, cores: cores.cores)], in: NSRect(x: 0, y: 0, width: huge, height: 18), canvas: NSSize(width: 16, height: 18))
        }

        try U.withVisualDefaults(theme: .aurora, appearance: .aqua) {
            let el = element(cpuBinding, snapshot: cpuSnap(0.8), mode: .graph, presentation: .compact), layer = try XCTUnwrap(el.layers.first)
            XCTAssertEqual(layer, MenuBarStrip.Layer(points: layer.points, format: layer.format, fullScale: layer.fullScale, colorRole: layer.colorRole))
            @MainActor func render(monochrome: Bool) throws -> Data {
                let rect = NSRect(x: 0, y: 0, width: el.width, height: 18)
                return try XCTUnwrap(U.bitmap(drawImage(size: rect.size) { MenuBarStrip.draw(cell: el.resolvedCell, in: rect, monochrome: monochrome) }).tiffRepresentation)
            }
            let auroraBytes = try render(monochrome: false)
            XCTAssertNotEqual(auroraBytes, try render(monochrome: true))
            DS.theme = .ember
            XCTAssertNotEqual(auroraBytes, try render(monochrome: false))
        }

        let renamedWiFi = iface("en0", "WLAN", wifi: true), fakeWiFi = iface("en1", "Wi-Fi Bridge"), systemUtun = iface("utun0")
        let ipsecVPN = iface("ipsec0", "Office Ethernet VPN", vpn: true), pppVPN = iface("ppp0", "L2TP", vpn: true), inactiveWiFi = iface("en0", "WLAN", up: false, wifi: true)
        for (mode, interfaces, expected): (MenuBarMode, [NetworkInterfaceInfo], MenuBarStrip.Cell) in [
            (.wifiStatus, [renamedWiFi], .symbol("wifi", active: true, trailing: nil, width: 14)), (.wifiStatus, [fakeWiFi, inactiveWiFi], .symbol("wifi", active: false, trailing: nil, width: 14)),
            (.vpnStatus, [systemUtun], .symbol("lock.fill", active: false, trailing: nil, width: 14)), (.vpnStatus, [systemUtun, ipsecVPN], .symbol("lock.fill", active: true, trailing: nil, width: 14)), (.vpnStatus, [pppVPN], .symbol("lock.fill", active: true, trailing: nil, width: 14)),
        ] { XCTAssertEqual(element(networkBinding, snapshot: snapshot([], network: NetworkDetails(interfaces: interfaces, location: nil)), mode: mode).cell(for: .full), expected) }
        for (info, expected): (NetworkInterfaceInfo, NetworkInterfaceSymbol) in [(renamedWiFi, .wifi), (fakeWiFi, .other), (ipsecVPN, .other), (iface("en5", "Thunderbolt Ethernet"), .ethernet)] { XCTAssertEqual(ModulePanelView.symbol(for: info), expected) }

        let stale = U.stale(-60, reason: .sourceStopped)
        let staleNetSnap = snapshot([s(M.networkIO, 100_000, ["direction": "transmit"], freshness: stale), s(M.networkIO, 200_000, ["direction": "receive"], freshness: stale)], network: NetworkDetails(interfaces: [iface("en0", "Wi-Fi", wifi: true), iface("utun1", "VPN", vpn: true)], location: "Home"))
        XCTAssertNil(element(networkBinding, snapshot: staleNetSnap, mode: .networkStatus).network)
        for (mode, expected): (MenuBarMode, MenuBarStrip.Cell) in [(.networkStatus, .dot(active: false, diameter: 14)), (.wifiStatus, .symbol("wifi", active: false, trailing: nil, width: 14)), (.vpnStatus, .symbol("lock.fill", active: false, trailing: nil, width: 14))] {
            XCTAssertEqual(element(networkBinding, snapshot: staleNetSnap, mode: mode).cell(for: .full), expected)
        }
        let otlpBinding = ChartBinding(chart: .value, metrics: [U.otlpRef("ai.tokens.rate", resource: "host-a")])
        let seriesA = U.tokenSeries(resource: "host-a", value: 42, shortTitle: "Tok", at: now), seriesB = U.tokenSeries(resource: "host-b", value: 84, shortTitle: "Tok", at: now)
        XCTAssertEqual([element(otlpBinding, snapshot: snapshot([seriesA]), mode: .label).label, element(otlpBinding, snapshot: snapshot([seriesA, seriesB]), mode: .label).label], ["Tok", "Tok · host-a"])
    }

    func testActivityOutlinesIconGapMirroredSlotsStackedModesPieAndIconOnlyDot() throws {
        let netCard = Card.singleChart(networkBinding), staleSnap = networkSnapshot(tx: 500_000, rx: 900_000, freshness: U.stale(-30, reason: .intervalMissed))
        for snap in [AppSnapshot.empty, staleSnap] {
            for presentation in [MenuBarPresentation.full, .compact] {
                let bmp = try stripBitmap(netCard, mode: .activity, snapshot: snap, presentation: presentation), midY = bmp.pixelsHigh / 2
                XCTAssertTrue(U.opaquePixelCount(in: bmp, yRange: 0..<midY) > 0 && U.opaquePixelCount(in: bmp, yRange: midY..<bmp.pixelsHigh) > 0)
            }
        }
        XCTAssertLessThan(U.opaquePixelCount(in: try stripBitmap(netCard, mode: .activity, snapshot: staleSnap, presentation: .full)), U.opaquePixelCount(in: try stripBitmap(netCard, mode: .activity, snapshot: networkSnapshot(tx: 500_000, rx: 900_000), presentation: .full)))

        let iconImg = try stripImage(U.card(M.cpuUtilization), mode: .icon, snapshot: cpuSnap(0.42)), iconBmp = try U.bitmap(iconImg), scale = CGFloat(iconBmp.pixelsWide) / iconImg.size.width
        XCTAssertTrue(U.opaquePixelCount(in: iconBmp, xRange: 0..<Int(15 * scale)) > 0 && U.opaquePixelCount(in: iconBmp, xRange: Int(15 * scale)..<Int(18 * scale)) == 0 && U.opaquePixelCount(in: iconBmp, xRange: Int(18 * scale)..<iconBmp.pixelsWide) > 0)

        let threeBinding = ChartBinding(chart: .stackedBars, metrics: [M.cpuUser, M.cpuSystem, M.cpuPerformanceUtilization].map { .local($0.name) })
        let capped = element(threeBinding, snapshot: snapshot([s(M.cpuUser, 0.12), s(M.cpuSystem, 0.08), s(M.cpuPerformanceUtilization, 0.50)]), mode: .graph)
        XCTAssertTrue(capped.layers.count == 2 && capped.readout == "20%")

        let netSnap = networkSnapshot(tx: 300_000, rx: 600_000), diskSnap = snapshot(diskIOSeries(read: 400_000, write: 900_000))
        let settingsNet = U.binding(M.networkIO, chart: .sparkline), settingsDisk = U.binding(M.diskIO, chart: .sparkline)
        for (binding, snap, label) in [(settingsNet, netSnap, "settings-network"), (diskBinding, diskSnap, "disk-mirrored"), (settingsDisk, diskSnap, "settings-disk")] {
            for mode in [MenuBarMode.graph, .history] {
                guard case .graph(_, _, _, let mirrored, let layers) = element(binding, snapshot: snap, mode: mode).cell(for: .full) else { return XCTFail("expected .graph for \(label)") }
                XCTAssertTrue(try mirrored && layers.count == 2 && U.opaquePixelCount(in: stripBitmap(.singleChart(binding), mode: mode, snapshot: snap)) > 0)
            }
        }
        XCTAssertTrue(element(settingsDisk, snapshot: snapshot(diskIOSeries(read: 400_000, write: 900_000, freshness: U.stale(-30, reason: .intervalMissed))), mode: .graph).layers.isEmpty)

        let cpuAll = snapshot([s(M.cpuUser, 0.12), s(M.cpuSystem, 0.08), s(M.cpuUtilization, 0.20), s(M.cpuPerformanceUtilization, 0.40), s(M.cpuEfficiencyUtilization, 0.20)] + coreSeries([0.3, 0.1]))
        for mode: MenuBarMode in [.graph, .history, .value, .labeledValue, .icon, .pie, .circular, .bar, .labeledBar, .cores] {
            let el = element(cpuStackedBinding, snapshot: cpuAll, mode: mode)
            XCTAssertEqual(el.readout, "20%")
            if [.pie, .circular, .bar, .labeledBar].contains(mode) { XCTAssertEqual(try XCTUnwrap(el.ratio), 0.20, accuracy: 0.001) }
        }
        let partialPie = element(cpuStackedBinding, snapshot: snapshot([s(M.cpuUser, 0.50, freshness: U.stale(-30, reason: .intervalMissed)), s(M.cpuSystem, 0.15)]), mode: .pie)
        XCTAssertEqual(partialPie.readout, "15%")
        XCTAssertEqual(try XCTUnwrap(partialPie.ratio), 0.15, accuracy: 0.001)
        let nanPie = element(cpuStackedBinding, snapshot: snapshot([s(M.cpuUser, 0.20), s(M.cpuSystem, .nan)]), mode: .pie)
        XCTAssertTrue(nanPie.readout == MetricFormatter.missing && nanPie.ratio == nil)

        let clusterSnap = snapshot([s(M.cpuUser, 0.50), s(M.cpuSystem, 0.15), s(M.cpuUtilization, 0.65), s(M.cpuPerformanceUtilization, 0.90), s(M.cpuEfficiencyUtilization, 0.80)])
        for (breakdown, s, readout, vals): (CPUGraphBreakdown, AppSnapshot, String, [Double?]) in [(.performanceAndEfficiencyCores, clusterSnap, "65%", [0.80, 0.90]), (.performanceCores, cpuAll, "40%", [0.40])] {
            let el = element(cpuStackedBinding, options: options { $0.cpuBreakdown = breakdown }, snapshot: s, mode: .history)
            XCTAssertTrue(el.readout == readout && el.layers.map { $0.points.last?.value } == vals)
        }
        assertMemAndGPUOverrides(mode: .history)

        try U.withVisualDefaults(theme: .aurora, appearance: .aqua) {
            let size = NSSize(width: 14, height: 18)
            @MainActor func renderPie(_ ratio: CGFloat) throws -> NSBitmapImageRep {
                try U.bitmap(drawImage(size: size) { MenuBarStrip.draw(cell: .dial(filled: true, diameter: 14, trailing: nil, ratio: ratio, colorRole: .primary), in: NSRect(origin: .zero, size: size)) })
            }
            func alpha(_ bmp: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> CGFloat { try XCTUnwrap(bmp.colorAt(x: x, y: y)).alphaComponent }
            let zero = try renderPie(0), cx = zero.pixelsWide / 2, cy = zero.pixelsHigh / 2, s = max(1, zero.pixelsWide / 14), spokeY = cy - 2 * s, oppositeY = cy + 2 * s
            XCTAssertTrue(try alpha(zero, cx, cy) < 0.05 && alpha(zero, cx, spokeY) < 0.05 && U.opaquePixelCount(in: zero, xRange: 0..<(cx - 3 * s)) > 0)
            let full = try renderPie(1), fullCenter = try alpha(full, cx, cy)
            XCTAssertTrue(try fullCenter > 0.05 && fullCenter < 0.5 && alpha(renderPie(0.5), cx, cy) > 0.5)
            XCTAssertEqual(try alpha(full, cx, spokeY), try alpha(full, cx, oppositeY), accuracy: 0.05)

            let statusSnap = snapshot([], network: NetworkDetails(interfaces: [iface("en0", "Wi-Fi", wifi: true)], location: nil)), el = element(networkBinding, snapshot: statusSnap, mode: .networkStatus)
            XCTAssertEqual([el.cell(for: .full), el.cell(for: .iconOnly)], [.dot(active: true, diameter: 14), .dot(active: true, diameter: 12)])
            let fullInk = U.opaquePixelCount(in: try stripBitmap(netCard, mode: .networkStatus, snapshot: statusSnap, presentation: .full))
            let iconInk = U.opaquePixelCount(in: try stripBitmap(netCard, mode: .networkStatus, snapshot: statusSnap, presentation: .iconOnly))
            XCTAssertTrue(iconInk > 0 && iconInk < fullInk)
        }
    }

    func testIntegerWidthsAndTrailingAnchorWhenReservedExceedsMeasured() throws {
        let snap = cpuSnap(0.09, extra: [s(M.networkIO, 120_000, ["direction": "transmit"]), s(M.networkIO, 250_000, ["direction": "receive"])])
        for mode in MenuBarMode.allCases {
            for presentation in MenuBarPresentation.allCases {
                let width = ladderWidth(cpuBinding, snapshot: snap, mode: mode, presentation)
                XCTAssertEqual(width, ceil(width), accuracy: 0.0001, "\(mode) at \(presentation) must use integer width")
            }
        }
        let cpuCard = U.card(M.cpuUtilization), reserved: CGFloat = 44
        let narrow = try stripImage(cpuCard, mode: .value, snapshot: cpuSnap(0.09), reservedWidths: [cpuCard.id: reserved])
        XCTAssertEqual(narrow.size.width, reserved, accuracy: 0.001)
        let rightRect = MenuBarStrip.cellRect(for: .text("9%", .right), originX: 10, width: 16, layout: reserved, height: 18)
        let leftRect = MenuBarStrip.cellRect(for: .text("CPU", .left), originX: 10, width: 16, layout: reserved, height: 18)
        let graphRect = MenuBarStrip.cellRect(for: .graph(.bars, width: 40, trailing: "9%", mirrored: false, layers: []), originX: 10, width: 56, layout: 70, height: 18)
        XCTAssertEqual(rightRect.maxX, 10 + reserved, accuracy: 0.001)
        XCTAssertEqual(leftRect.maxX, 10 + 16, accuracy: 0.001)
        XCTAssertEqual(graphRect.maxX, 10 + 70, accuracy: 0.001)

        // Pixels of a right-aligned narrow reading stay anchored to the trailing edge of the reserved slot.
        let bmp = try U.bitmap(narrow), scale = CGFloat(bmp.pixelsWide) / narrow.size.width
        let leftHalfInk = U.opaquePixelCount(in: bmp, xRange: 0..<Int(16 * scale))
        let rightHalfInk = U.opaquePixelCount(in: bmp, xRange: Int(24 * scale)..<bmp.pixelsWide)
        XCTAssertEqual(leftHalfInk, 0)
        XCTAssertGreaterThan(rightHalfInk, 0)
    }
}
