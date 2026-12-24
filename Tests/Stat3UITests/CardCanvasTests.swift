import AppKit
import XCTest
@testable import Stat3UI
@testable import Stat3Model
@testable import Stat3Charts
import Stat3Sources

private typealias U = UITestSupport
private let canvasNow = U.referenceDate

/// The canvas divides a card's rectangle by its layout tree. These tests pin that arithmetic, the
/// leaf views chosen for each node, and that single-chart and composed cards share the same canvas.
@MainActor
final class CardCanvasTests: XCTestCase {
    private let now = canvasNow
    private let cpu = MetricRef.local(BuiltinMetrics.cpuUtilization.name), gpu = MetricRef.local(BuiltinMetrics.gpuUtilization.name)
    private let bandwidthLeaf = BandwidthLeaf(transmit: .local(BuiltinMetrics.networkIO.name, attributes: ["direction": "transmit"]),
                                              receive: .local(BuiltinMetrics.networkIO.name, attributes: ["direction": "receive"]))

    private func ring(_ ref: MetricRef) -> CardNode { .ring(RingLeaf(metric: ref)) }
    private func chart(_ kind: ChartKind, _ refs: [MetricRef]) -> CardNode { .chart(ChartBinding(chart: kind, metrics: refs)) }
    private func s(_ metric: BuiltinMetric, _ value: Double, attributes: MetricAttributes = [:], freshness: Freshness? = nil) -> ChartSeries { U.series(metric, value, attributes: attributes, at: now, freshness: freshness) }
    private func first<T: NSView>(_ type: T.Type, in view: NSView) throws -> T { try XCTUnwrap(U.views(of: type, in: view).first) }
    private func cpuUserSystemSnapshot() -> AppSnapshot { U.snapshot([U.series(BuiltinMetrics.cpuUser, 0.42, resource: "host"), U.series(BuiltinMetrics.cpuSystem, 0.17, resource: "host")], hostResource: "host") }
    private func lay(_ card: Card, width: CGFloat = 200, height: CGFloat = 100) -> CardCanvasView {
        let view = CardCanvasView(card: card)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.layout()
        return view
    }
    private func applyDarkAppearance(_ view: NSView) {
        view.appearance = NSAppearance(named: .darkAqua)
        view.viewDidChangeEffectiveAppearance()
    }

    func testRowColumnGridWeightsAndRingRowGeometry() {
        let lineFrames: (CardNode) -> [NSRect] = { self.lay(Card(layout: $0)).subviews.compactMap { $0 as? PlotChartView }.filter { $0.kind == .line }.map(\.frame) }
        XCTAssertEqual(lineFrames(.row([chart(.line, [cpu]), chart(.line, [gpu])])), [NSRect(x: 0, y: 0, width: 96, height: 100), NSRect(x: 104, y: 0, width: 96, height: 100)])
        XCTAssertEqual(lineFrames(.grid(columns: 2, [chart(.line, [cpu]), chart(.line, [gpu]), chart(.line, [cpu])])), [NSRect(x: 0, y: 0, width: 96, height: 46), NSRect(x: 104, y: 0, width: 96, height: 46), NSRect(x: 0, y: 54, width: 96, height: 46)])
        let weighted = lay(Card(layout: .row([chart(.line, [cpu]), chart(.line, [gpu])], weights: [1, 3])))
        XCTAssertTrue(weighted.subviews.map(\.frame.width) == [48, 144] && weighted.subviews[1].frame.minX == 56)
        XCTAssertEqual(lay(Card(layout: .row([ring(cpu), ring(gpu)])), width: 301).subviews.compactMap { $0 as? RingChartView }.map(\.frame), [NSRect(x: 45.25, y: 8, width: 72, height: 72), NSRect(x: 183.75, y: 8, width: 72, height: 72)])
        XCTAssertEqual(lay(Card(layout: .column([ring(cpu), .reading(cpu)]))).subviews.map(\.frame), [NSRect(x: 64, y: 8, width: 72, height: 72), NSRect(x: 0, y: 80, width: 200, height: 21)])
    }

    func testEveryChartKindGetsItsOwnLeaf() throws {
        func firstLeaf(_ node: CardNode) -> NSView? { lay(Card(layout: node)).subviews.first }
        for (kind, expected) in [(ChartKind.bars, PlotChartView.Kind.bars), (.mirroredBars, .mirroredBars), (.stackedBars, .stackedBars), (.detailCard, .line)] {
            XCTAssertTrue(lay(Card(layout: chart(kind, [cpu, gpu]))).subviews.compactMap { $0 as? PlotChartView }.contains { $0.kind == expected }, "\(kind)")
            XCTAssertTrue(try first(CardCanvasView.self, in: U.cardView(.singleChart(ChartBinding(chart: kind, metrics: [cpu, gpu])), width: 301, height: 120)).subviews.compactMap { $0 as? PlotChartView }.contains { $0.kind == expected }, "\(kind)")
        }
        let stacked = lay(Card(layout: chart(.stackedBars, [cpu, gpu])))
        XCTAssertTrue(stacked.subviews.count == 1 && (stacked.subviews[0] as? PlotChartView)?.kind == .stackedBars && firstLeaf(ring(cpu)) is RingChartView
                      && (firstLeaf(chart(.line, [cpu])) as? PlotChartView)?.kind == .line && (firstLeaf(chart(.value, [cpu])) as? PlotChartView)?.kind == .value)
        XCTAssertTrue(try XCTUnwrap(firstLeaf(chart(.ringGroup, [cpu, gpu])) as? RingGroupLeafView).subviews.compactMap { $0 as? RingChartView }.count == 2
                      && first(CardCanvasView.self, in: CardView(card: .singleChart(ChartBinding(chart: .ring, metrics: [cpu])))).subviews.contains { $0 is RingChartView }
                      && CardView(card: Card(layout: .column([ring(cpu), .reading(cpu)]))).subviews.contains { $0 is CardCanvasView })
    }

    func testABuiltInCardKeepsItsMeasuredBlock() { XCTAssertEqual([CardView(card: BuiltinCards.gpu()).cardHeight, CardView(card: BuiltinCards.cpu()).cardHeight], [105, 120]) }

    func testAComposedCardTakesItsShapeHeightNotItsMetricName() {
        let onCPU = Card(layout: .chart(U.binding(BuiltinMetrics.cpuUtilization, chart: .ring)))
        let rings: CardNode = .row([ring(.local(BuiltinMetrics.cpuTemperature.name)), ring(.local(BuiltinMetrics.gpuTemperature.name))])
        XCTAssertEqual([CardView(card: onCPU).cardHeight, CardView(card: Card(layout: rings)).cardHeight,
                        CardView(card: Card(layout: .column([rings, .reading(.local(BuiltinMetrics.powerComponents.name))]))).cardHeight], [112, 88, 112])
    }

    func testTheSeamlessSheetMetricsStayCompactAndSoft() {
        XCTAssertTrue(DS.Metrics.cardSpacing == 0 && (10...12).contains(DS.Metrics.popupInset) && (9...11).contains(DS.Metrics.cardCornerRadius) && DS.Metrics.popupCardGap <= 5)
    }

    func testACardPaintsNoNestedPlateOnTheSeamlessSheet() throws {
        let card = U.cardView(BuiltinCards.cpu(), snapshot: .empty, height: 120), rest = try XCTUnwrap(U.renderBitmap(card, appearance: nil))
        for pt in [(1, 1), (Int(card.bounds.midX), Int(card.bounds.midY)), (300, 2)] {
            XCTAssertEqual(try XCTUnwrap(rest.colorAt(x: pt.0, y: pt.1)?.usingColorSpace(.sRGB)).alphaComponent, 0, accuracy: 0.001)
        }
        card.isHovered = true
        XCTAssertLessThan(try XCTUnwrap(U.renderBitmap(card, appearance: nil)?.colorAt(x: 1, y: 1)?.usingColorSpace(.sRGB)).alphaComponent, 0.05)
    }

    func testTheLockedSelectionKeepsTheSoftWashAndNoOutline() throws {
        let selected = CardView(binding: U.binding(BuiltinMetrics.cpuUtilization, chart: .value))
        selected.isSelected = true
        XCTAssertTrue((selected.layer?.borderWidth ?? 0) == 0 && selected.isSelected)
        selected.keyboardFocusRing = true
        XCTAssertEqual([selected.layer?.cornerRadius, selected.layer?.borderWidth], [DS.Metrics.cardCornerRadius, 2])

        let card = U.cardView(BuiltinCards.cpu(), snapshot: .empty, height: 120)
        card.isSelected = true
        let selRep = try XCTUnwrap(U.renderBitmap(card, appearance: nil)), mid = Int(card.bounds.midX)
        let inked = (0..<selRep.pixelsHigh).filter { (selRep.colorAt(x: mid, y: $0)?.usingColorSpace(.sRGB)?.alphaComponent ?? 0) > 0.01 }
        XCTAssertEqual(CGFloat(try XCTUnwrap(inked.first)), CGFloat(selRep.pixelsHigh - 1 - (try XCTUnwrap(inked.last))), accuracy: 2)
    }

    func testReadingLegendAlignmentClampingIndependentRefsAndNeutralTitles() throws {
        XCTAssertEqual(ReadingText.value(for: nil), MetricFormatter.missing)
        XCTAssertEqual(ReadingText.value(for: s(BuiltinMetrics.cpuUtilization, 0.5, freshness: .unavailable(reason: .noData))), MetricFormatter.missing)
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(ReadingText.value(for: s(BuiltinMetrics.cpuUtilization, bad)), MetricFormatter.missing)
        }
        XCTAssertEqual(ReadingText.value(for: s(BuiltinMetrics.cpuUtilization, 0.42)), MetricFormatter.shared.string(value: 0.42, format: BuiltinMetrics.cpuUtilization.display.format))

        let missingView = lay(Card(layout: .reading(cpu, label: .literal("CPU"))))
        missingView.update(.empty)
        let leaf = try first(ReadingLeafView.self, in: missingView)
        XCTAssertTrue([leaf.name, leaf.value, leaf.note] == ["CPU", MetricFormatter.missing, L10n.shared.text(for: UnavailableReason.noData)] && leaf.value != "0")

        let card = lay(BuiltinCards.cpu(), width: DS.Metrics.popupWidth, height: 120)
        card.update(cpuUserSystemSnapshot())
        card.layoutSubtreeIfNeeded()
        let frames = try first(LegendRowView.self, in: card).groupFrames()
        XCTAssertTrue(frames.count == 2 && frames[0].value.maxX <= frames[1].dot.minX - 8 && frames.allSatisfy { $0.value.width > 0 })
        U.assertApprox([(frames[0].dot.minX, DS.Metrics.popupInset), (frames[1].value.maxX, DS.Metrics.popupWidth - DS.Metrics.popupInset)])

        // Stable columns: changing values from 1% to 100% does not shift dots or labels horizontally, and 3 groups stay non-overlapping inside bounds.
        let stableLegend = LegendRowView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 26))
        let refs2 = [MetricRef.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)]
        stableLegend.update(refs2, snapshot: U.snapshot([s(BuiltinMetrics.cpuUser, 0.01), s(BuiltinMetrics.cpuSystem, 0.02)], at: now))
        let lowFrames = stableLegend.groupFrames()
        stableLegend.update(refs2, snapshot: U.snapshot([s(BuiltinMetrics.cpuUser, 0.99), s(BuiltinMetrics.cpuSystem, 1.00)], at: now))
        let highFrames = stableLegend.groupFrames()
        XCTAssertEqual(lowFrames.map(\.dot), highFrames.map(\.dot))
        XCTAssertEqual(lowFrames.map(\.label.minX), highFrames.map(\.label.minX))

        let refs3 = [MetricRef.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name), .local(BuiltinMetrics.cpuUtilization.name)]
        stableLegend.update(refs3, snapshot: U.snapshot([s(BuiltinMetrics.cpuUser, 0.42), s(BuiltinMetrics.cpuSystem, 0.17), s(BuiltinMetrics.cpuUtilization, 0.59)], at: now))
        let threeFrames = stableLegend.groupFrames()
        XCTAssertEqual(threeFrames.count, 3)
        XCTAssertTrue(threeFrames[0].value.maxX < threeFrames[1].dot.minX && threeFrames[1].value.maxX < threeFrames[2].dot.minX && threeFrames[2].value.maxX <= DS.Metrics.popupWidth - DS.Metrics.popupInset + 0.01)

        let narrowLegend = LegendRowView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupInset * 2 + 12, height: 26))
        narrowLegend.update([.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)], snapshot: cpuUserSystemSnapshot())
        let narrowFrames = narrowLegend.groupFrames()
        XCTAssertTrue(narrowFrames.count == 2 && narrowFrames[1].dot.minX >= narrowLegend.popupContentRect.minX && narrowFrames[1].dot.minX >= 0 && U.renderBitmap(narrowLegend, appearance: .aqua) != nil)

        let freqCanvas = lay(Card(layout: .ring(RingLeaf(metric: cpu, detail: RingDetail(metric: .local(BuiltinMetrics.cpuFrequency.name))))), width: 120, height: 120), freqRing = try first(RingChartView.self, in: freqCanvas)
        for (hertz, expected) in [(-0.0, "0.00 GHz"), (-1.0, "0.00 GHz"), (-4_000_000.0, "0.00 GHz"), (3_150_000_000.0, "3.15 GHz")] {
            freqCanvas.update(U.snapshot([s(BuiltinMetrics.cpuUtilization, 0.25), s(BuiltinMetrics.cpuFrequency, hertz)]))
            XCTAssertEqual(freqRing.detailText, expected)
        }

        try U.withLanguage(.english) {
            let legend = LegendRowView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 26))
            let userRef = MetricRef.local(BuiltinMetrics.cpuUser.name), systemRef = MetricRef.local(BuiltinMetrics.cpuSystem.name)
            let userDisplay = try XCTUnwrap(BuiltinMetrics.display(for: BuiltinMetrics.cpuUser.name)), systemDisplay = try XCTUnwrap(BuiltinMetrics.display(for: BuiltinMetrics.cpuSystem.name))
            let userTitle = L10n.shared.text(userDisplay.shortTitle ?? userDisplay.title), sysTitle = L10n.shared.text(systemDisplay.shortTitle ?? systemDisplay.title)
            let multiName = MetricName("ai.tokens.rate"), multiRef = MetricRef(source: "otlp", resource: .all, name: multiName)
            for (refs, snap, expected) in [
                ([userRef, systemRef], U.snapshot([U.series(BuiltinMetrics.cpuSystem, 0.17, resource: "host")], hostResource: "host"), [(userTitle, MetricFormatter.missing, userDisplay.role as ColorRole?), (sysTitle, "17%", systemDisplay.role)]),
                ([multiRef, systemRef], U.snapshot([
                    U.customSeries(resource: "worker-a", name: multiName, points: [ChartPoint(timestamp: now, value: 10)], title: "Tokens/s", format: .number(fractionDigits: 0), role: .tertiary, at: now),
                    U.customSeries(resource: "worker-b", name: multiName, points: [ChartPoint(timestamp: now, value: 20)], title: "Tokens/s", format: .number(fractionDigits: 0), role: .accent, at: now),
                    U.series(BuiltinMetrics.cpuSystem, 0.25, resource: "host"),
                ], hostResource: "host", at: now), [("Tokens/s", "10", nil), (sysTitle, "25%", systemDisplay.role)]),
            ] as [([MetricRef], AppSnapshot, [(String, String, ColorRole?)])] {
                legend.update(refs, snapshot: snap)
                XCTAssertEqual(legend.entries.count, 2)
                for (i, exp) in expected.enumerated() {
                    XCTAssertTrue([legend.entries[i].label, legend.entries[i].value] == [exp.0, exp.1] && (exp.2 == nil || legend.entries[i].role == exp.2))
                }
            }
        }

        let header = HeaderLeafView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 20))
        header.update(HeaderLeaf(title: .localized("popup.cpu"), readings: []), snapshot: .empty)
        XCTAssertTrue(try first(NSTextField.self, in: CardView(card: BuiltinCards.cpu())).textColor == DS.Color.label && DS.Color.label != DS.Color.data(.primary))
        let grid = try XCTUnwrap(U.rasterizeRGBA(header, appearance: .aqua)), band = NSRect(x: 16, y: 8, width: 64, height: 17)
        let neutral = grid.count(in: band) { $0.a > 127 && max($0.r, $0.g, $0.b) - min($0.r, $0.g, $0.b) < 21 }
        let saturated = grid.count(in: band) { $0.a > 127 && max($0.r, $0.g, $0.b) - min($0.r, $0.g, $0.b) >= 21 }
        XCTAssertTrue(neutral > 5 && saturated == 0)
    }

    func testReadingTextDegreesHandlesUnitsNonFiniteAndExtremeValues() throws {
        let savedUnits = MetricFormatter.currentUnits
        defer { MetricFormatter.currentUnits = savedUnits }
        let snapshot = U.snapshot([U.series(BuiltinMetrics.cpuTemperature, 61.4), U.series(BuiltinMetrics.gpuTemperature, 50.0)])
        let cpuCanvas = lay(BuiltinCards.cpu(), width: DS.Metrics.popupWidth, height: 120), tempCanvas = lay(BuiltinCards.temperature(), width: DS.Metrics.popupWidth, height: 88)
        let header = try first(HeaderLeafView.self, in: cpuCanvas), rings = tempCanvas.subviews.compactMap { $0 as? RingChartView }
        XCTAssertEqual(rings.count, 3)
        for (unit, samples, cpuText, gpuText) in [
            (TemperatureUnit.celsius, [(61.4, "61°"), (-0.1, "0°"), (.nan, MetricFormatter.missing), (.infinity, MetricFormatter.missing), (-.infinity, MetricFormatter.missing)], "61°", "50°"),
            (.fahrenheit, [(0.0, "32°"), (61.4, "143°"), (100.0, "212°")], "143°", "122°"), (.kelvin, [(0.0, "273K"), (61.4, "335K")], "335K", "323K"),
        ] {
            MetricFormatter.currentUnits = DisplayUnits(temperature: unit)
            for (input, expected) in samples { XCTAssertEqual(ReadingText.degrees(input), expected) }
            if unit == .celsius { XCTAssertTrue(ReadingText.degrees(1e20).hasSuffix("°") && ReadingText.degrees(1e20) != MetricFormatter.missing) }
            cpuCanvas.update(snapshot)
            tempCanvas.update(snapshot)
            XCTAssertEqual([header.detail, rings[0].valueText, rings[1].valueText], [cpuText, cpuText, gpuText], "\(unit)")
        }
    }

    func testBandwidthLeafWithholdsStaleNonFiniteAndAdaptsWidth() throws {
        let stale = U.stale(-300, at: now), view = BandwidthLeafView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 96))
        for (series, upText, downText, upPts, downPts) in [
            ([U.networkIO("transmit", 120_000, at: now, freshness: stale, pointCount: 3), U.networkIO("receive", 340_000, at: now, freshness: stale, pointCount: 3)], MetricFormatter.missing, MetricFormatter.missing, [] as [Double], [] as [Double]),
            ([U.networkIO("transmit", points: [(-2, 100), (0, .nan)], at: now), U.networkIO("receive", points: [(-2, 200), (0, .infinity)], at: now)], MetricFormatter.missing, MetricFormatter.missing, [], []),
            ([U.networkIO("transmit", points: [(-4, .nan), (-2, 50_000), (0, 100_000)], at: now), U.networkIO("receive", points: [(-4, .infinity), (0, 250_000)], at: now)], "100 KB/s", "250 KB/s", [50_000, 100_000], [250_000]),
        ] {
            view.update(bandwidthLeaf, snapshot: U.snapshot(series, at: now))
            XCTAssertTrue([view.upload, view.download] == [upText, downText] && [view.up.map(\.value), view.down.map(\.value)] == [upPts, downPts])
        }
        XCTAssertNotNil(U.renderBitmap(view, appearance: .darkAqua))

        let wideSnap = U.snapshot([U.networkIO("transmit", points: [(-2, 120_000), (0, 180_000)], at: now), U.networkIO("receive", points: [(-2, 240_000), (0, 320_000)], at: now)], at: now)
        let wide = BandwidthLeafView(frame: NSRect(x: 0, y: 0, width: 380, height: 96)), tiny = BandwidthLeafView(frame: NSRect(x: 0, y: 0, width: 10, height: 96))
        wide.update(bandwidthLeaf, snapshot: wideSnap)
        tiny.update(bandwidthLeaf, snapshot: wideSnap)
        let (rep, scale) = try U.renderScaledBitmap(wide, appearance: .aqua)
        XCTAssertTrue(U.opaquePixelCount(in: rep, xRange: Int((DS.Metrics.popupInset + DS.Metrics.blockContentWidth + 12) * scale)..<Int((380 - DS.Metrics.popupInset) * scale), yRange: Int(48 * scale)..<Int(90 * scale), minAlpha: 0.3) > 10 && U.renderBitmap(tiny, appearance: .aqua) != nil)
    }

    func testTinyBoundsInvalidWeightsAndVolumeListWidthNeverGoNegative() throws {
        for badWeights in [[-1.0, 3.0], [.nan, 1.0], [.infinity, 1.0], [1e308, 1e308]] {
            for sub in lay(Card(layout: .row([chart(.line, [cpu]), chart(.line, [gpu])], weights: badWeights))).subviews { XCTAssertEqual(sub.frame.width, 96, accuracy: 0.5) }
        }
        for node in [CardNode.row([chart(.line, [cpu]), chart(.line, [gpu])]), .column([chart(.line, [cpu]), chart(.line, [gpu])]), .grid(columns: 3, [chart(.line, [cpu]), chart(.line, [gpu]), chart(.line, [cpu]), chart(.line, [gpu])]), chart(.ring, [cpu]), chart(.ringGroup, [cpu, gpu])] {
            for size in [NSSize.zero, NSSize(width: 2, height: 2)] { XCTAssertTrue(U.descendants(of: lay(Card(layout: node), width: size.width, height: size.height)).allSatisfy { $0.frame.width >= 0 && $0.frame.height >= 0 }) }
        }
        for kind in [ChartKind.value, .ringGroup] {
            let canvas = try first(CardCanvasView.self, in: U.cardView(.singleChart(ChartBinding(chart: kind, metrics: [cpu, gpu])), width: 4, height: 4))
            XCTAssertTrue(canvas.frame.width >= 0 && canvas.frame.height >= 0)
        }
        XCTAssertTrue(VolumeListLeafView.activityDotX(width: 20, reservesTrailingClearance: false) == DS.Metrics.popupInset
                      && VolumeListLeafView.activityDotX(width: 180, reservesTrailingClearance: false) < VolumeListLeafView.activityDotX(width: DS.Metrics.popupWidth, reservesTrailingClearance: false)
                      && VolumeListLeafView.activityDotX(width: DS.Metrics.popupWidth, reservesTrailingClearance: true) < VolumeListLeafView.activityDotX(width: DS.Metrics.popupWidth, reservesTrailingClearance: false))
    }

    func testPowerCompositionBarKeepsAllComponentsAtLowWattageAndGuardsNonFiniteSum() throws {
        let ranges = CompositionLeafView.litRanges(watts: [2.0, 2.0, 1.0, 1.0], count: 44)
        XCTAssertTrue(ranges.map(\.index) == [0, 1, 2, 3] && [ranges.first?.range.lowerBound, ranges.last?.range.upperBound] == [0, SegmentedBar.litCount(total: 6.0 / 30.0, count: 44)])
        for invalid in [[0.0, 0, 0, 0], [1e308, 1e308]] { XCTAssertTrue(CompositionLeafView.litRanges(watts: invalid, count: 44).isEmpty) }
        try U.withVisualDefaults {
            let view = CompositionLeafView(frame: NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: 52))
            view.update(.local(BuiltinMetrics.powerComponents.name), snapshot: U.snapshot(U.powerComponents([("cpu", 2), ("gpu", 2), ("ane", 1), ("memory", 1)], at: now), at: now))
            let (rep, scale) = try U.renderScaledBitmap(view, appearance: .aqua)
            let ticks = SegmentedBar.tickFrames(in: NSRect(x: DS.Metrics.popupInset, y: 4, width: DS.Metrics.popupWidth - DS.Metrics.popupInset * 2, height: 12), count: 44, gap: 2.7)
            let tickColor: (Int) throws -> NSColor = { try U.srgbPixel(rep, scale: scale, ticks[$0].midX, ticks[$0].midY) }
            let cpuPixel = try tickColor(ranges[0].range.lowerBound), gpuPixel = try tickColor(ranges[1].range.lowerBound), unlitPixel = try tickColor(20)
            XCTAssertTrue(cpuPixel.alphaComponent > 0.5 && gpuPixel.alphaComponent > 0.5 && unlitPixel.alphaComponent < 0.3 && U.colorDistance(cpuPixel, gpuPixel) > 0.15)
        }
    }

    func testAppearanceChangesMarkCanvasModulePanelAndFocusRingDirty() throws {
        let canvas = lay(BuiltinCards.cpu(), width: DS.Metrics.popupWidth, height: 120), canvasWindow = U.hostWindow(for: canvas), canvasViews = U.descendants(of: canvas)
        canvasViews.forEach { $0.needsDisplay = false }
        applyDarkAppearance(canvas)
        XCTAssertTrue(canvasViews.allSatisfy(\.needsDisplay))
        withExtendedLifetime(canvasWindow) {}

        let panel = U.modulePanel(.cpu, snapshot: U.cpuSnapshot(), showsTrendViewport: true, hosted: true), viewport = try XCTUnwrap(panel.trendViewport)
        (panel.needsDisplay, viewport.needsDisplay) = (false, false)
        applyDarkAppearance(panel)
        XCTAssertTrue(panel.needsDisplay && viewport.needsDisplay)
        withExtendedLifetime(panel.window) {}

        try U.withVisualDefaults(theme: .monochrome) {
            let card = U.cardView(BuiltinCards.cpu(), height: 120), window = U.hostWindow(for: card)
            defer { window.close() }
            @MainActor func borderColor(for appearance: NSAppearance.Name) throws -> NSColor {
                card.appearance = try XCTUnwrap(NSAppearance(named: appearance))
                card.viewDidChangeEffectiveAppearance()
                return try XCTUnwrap(card.layer?.borderColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB))
            }
            card.keyboardFocusRing = true
            XCTAssertGreaterThan(U.colorDistance(try borderColor(for: .aqua), try borderColor(for: .darkAqua)), 0.2)
            card.keyboardFocusRing = false
            XCTAssertNil(card.layer?.borderColor)
        }
    }

    func testStaleVoiceOverBatteryAndNonSeriesGating() throws {
        let stale = U.stale(at: now), cpuCard = CardView(card: BuiltinCards.cpu())
        cpuCard.update(U.snapshot([s(BuiltinMetrics.cpuTemperature, 77, freshness: stale), s(BuiltinMetrics.cpuUser, 0.83, freshness: stale)], at: now))
        let cpuLabel = try XCTUnwrap(cpuCard.accessibilityLabel())
        XCTAssertTrue(cpuLabel.contains(MetricFormatter.missing) && !cpuLabel.contains("77") && !cpuLabel.contains("83"), cpuLabel)

        let memCard = CardView(card: BuiltinCards.memory())
        memCard.update(U.snapshot([s(BuiltinMetrics.memoryPressure, 0.44, freshness: stale), s(BuiltinMetrics.memoryUtilization, 0.65, freshness: stale), s(BuiltinMetrics.memoryLimit, 64e9, freshness: stale), s(BuiltinMetrics.memoryComposition, 23.9e9, attributes: ["component": "app"], freshness: stale)], at: now))
        let memLabel = try XCTUnwrap(memCard.accessibilityLabel())
        XCTAssertTrue(!memLabel.contains("23.9") && !memLabel.contains("44"), memLabel)

        let stopped = U.stale(reason: .sourceStopped, at: now), status = BatteryStatus(percent: 64, state: .charging, watts: 18, minutesRemaining: 42), rowHeight = DS.Metrics.powerBatteryRowHeight + DS.Metrics.powerBatteryRowGap
        func batterySnap(_ series: [ChartSeries] = []) -> AppSnapshot { AppSnapshot(series: series, hostResource: "local", battery: status, generatedAt: now) }
        let powerCard = CardView(card: BuiltinCards.power()), leaf = try first(BatteryLeafView.self, in: powerCard)
        for live in [batterySnap(), batterySnap([s(BuiltinMetrics.batteryLevel, 0.64), s(BuiltinMetrics.batteryPower, 18)])] {
            powerCard.update(live)
            XCTAssertTrue(try leaf.battery == status && !leaf.showsUnavailable && XCTUnwrap(powerCard.accessibilityLabel()).contains("64%"))
        }
        for bad in [batterySnap([s(BuiltinMetrics.batteryLevel, 0.64, freshness: stopped), s(BuiltinMetrics.batteryPower, 18, freshness: stopped)]), batterySnap([s(BuiltinMetrics.batteryLevel, 0.64, freshness: .unavailable(reason: .noData))]), batterySnap([s(BuiltinMetrics.batteryPower, 18, freshness: stopped)])] {
            powerCard.update(bad)
            let label = try XCTUnwrap(powerCard.accessibilityLabel())
            XCTAssertTrue(leaf.battery == nil && leaf.showsUnavailable && powerCard.cardHeight == BuiltinCards.Height.power + rowHeight && label.contains("\(L10n.shared.text("popup.power.battery")) \(MetricFormatter.missing)") && ["64%", "18 W", "0:42"].allSatisfy { !label.contains($0) }, label)
        }
        powerCard.frame = NSRect(x: 0, y: 0, width: DS.Metrics.popupWidth, height: powerCard.cardHeight)
        powerCard.layoutSubtreeIfNeeded()
        XCTAssertNotNil(U.renderBitmap(powerCard, appearance: .darkAqua))

        let activity = VolumeActivity(readBytesPerSecond: 120_000, writeBytesPerSecond: 0), totals = DiskByteTotals(read: 1_024, write: 2_048), network = NetworkDetails(interfaces: [U.iface("en0", ip: "10.0.0.2", wifi: true)], location: "Home"), rootAttrs: MetricAttributes = ["mount": "/", "volume": "Macintosh HD"]
        func diskNetSnap(freshness: Freshness?) -> AppSnapshot {
            AppSnapshot(series: [s(BuiltinMetrics.diskVolumeUtilization, 0.5, attributes: rootAttrs, freshness: freshness), s(BuiltinMetrics.diskVolumeAvailable, 100e9, attributes: rootAttrs, freshness: freshness), U.diskIO("read", 50_000, at: now, freshness: freshness), U.networkIO("receive", 10_000, at: now, freshness: freshness)], hostResource: "local", network: network, volumeActivity: ["/": activity], diskByteTotals: totals, generatedAt: now)
        }
        let live = diskNetSnap(freshness: nil), staleSnap = diskNetSnap(freshness: stopped)
        for snap in [AppSnapshot(network: network, volumeActivity: ["/": activity], diskByteTotals: totals, generatedAt: now), live] {
            XCTAssertTrue(snap.liveVolumeActivity == ["/": activity] && snap.liveDiskByteTotals == totals && snap.liveNetwork == network)
        }
        XCTAssertTrue(staleSnap.liveVolumeActivity.isEmpty && staleSnap.liveDiskByteTotals == nil && staleSnap.liveNetwork == nil)
        guard case .volumeList(let volLeaf) = BuiltinCards.disk().layout else { return XCTFail("expected volumeList") }
        let volumeView = VolumeListLeafView()
        for (snap, expected) in [(live, [activity] as [VolumeActivity?]), (staleSnap, [nil])] {
            volumeView.update(volLeaf, snapshot: snap)
            XCTAssertEqual(volumeView.rowActivities, expected)
        }
    }

    func testMultiHostCardAndCollidingOTLPLinePlotDisambiguation() throws {
        let metric = MetricName("ai.tokens.rate"), pts = U.points([(-4, 10), (-2, 20), (0, 30)], from: now)
        let card = CardView(card: .singleChart(ChartBinding(chart: .bars, metrics: [U.otlpRef(metric, resource: "host-a")]))), titleLabel = try first(NSTextField.self, in: card)
        let seriesA = U.tokenSeries(resource: "host-a", value: 42, at: now), seriesB = U.tokenSeries(resource: "host-b", value: 99, at: now)
        card.update(AppSnapshot(series: [seriesA], hostResource: "local", generatedAt: now))
        XCTAssertEqual(titleLabel.stringValue, "Tokens/s")
        card.update(AppSnapshot(series: [seriesA, seriesB], hostResource: "local", generatedAt: now))
        XCTAssertTrue(try titleLabel.stringValue == "Tokens/s · host-a" && XCTUnwrap(card.accessibilityLabel()).contains("Tokens/s · host-a"))

        let otlpCanvas = lay(.singleChart(ChartBinding(chart: .line, metrics: [MetricRef(source: "otlp", resource: .all, name: metric)])), width: 300, height: 100)
        let distinctCanvas = lay(.singleChart(ChartBinding(chart: .line, metrics: [.local(BuiltinMetrics.cpuUser.name), .local(BuiltinMetrics.cpuSystem.name)])), width: 300, height: 100)
        for (canvas, snap, labels, roles) in [
            (otlpCanvas, U.snapshot(["llama", "qwen", "mistral"].map { U.customSeries(resource: "worker-1", name: metric, points: pts, title: "Tokens/s", role: .primary, attributes: ["env": "prod", "model": $0], at: now) }, at: now), ["Tokens/s · llama", "Tokens/s · qwen", "Tokens/s · mistral"], [ColorRole.primary, .secondary, .tertiary]),
            (otlpCanvas, U.snapshot(["host-a", "host-b"].map { U.customSeries(resource: $0, name: metric, points: pts, title: "Tokens/s", role: .primary, attributes: ["model": "llama"], at: now) }, at: now), ["Tokens/s · llama · host-a", "Tokens/s · llama · host-b"], [.primary, .secondary]),
            (distinctCanvas, U.snapshot([U.series(BuiltinMetrics.cpuUser, points: pts, at: now), U.series(BuiltinMetrics.cpuSystem, points: pts, at: now)], at: now), [L10n.shared.text(BuiltinMetrics.cpuUser.display.title), L10n.shared.text(BuiltinMetrics.cpuSystem.display.title)], [BuiltinMetrics.cpuUser.display.role, BuiltinMetrics.cpuSystem.display.role]),
        ] {
            canvas.update(snap)
            let plot = try first(PlotChartView.self, in: canvas)
            XCTAssertTrue(plot.legendLabels == labels && plot.reading?.series.map(\.display.role) == roles)
        }
    }

    func testMemoryVoiceOverDoesNotDuplicateCompositionSeries() throws {
        try U.withLanguage(.english) {
            let memCard = CardView(card: BuiltinCards.memory())
            memCard.update(U.snapshot([
                s(BuiltinMetrics.memoryPressure, 0.44), s(BuiltinMetrics.memoryUtilization, 0.65), s(BuiltinMetrics.memoryLimit, 64e9),
                s(BuiltinMetrics.memoryComposition, 23.9e9, attributes: ["component": "app"]),
                s(BuiltinMetrics.memoryComposition, 4.2e9, attributes: ["component": "wired"]),
                s(BuiltinMetrics.memoryComposition, 8.1e9, attributes: ["component": "compressed"]),
            ], at: now))
            let label = try XCTUnwrap(memCard.accessibilityLabel())
            for (name, formatted) in [("App", MetricFormatter.shared.string(value: 23.9e9, format: .bytes)),
                                      ("Wired", MetricFormatter.shared.string(value: 4.2e9, format: .bytes)),
                                      ("Compressed", MetricFormatter.shared.string(value: 8.1e9, format: .bytes))] {
                XCTAssertTrue(label.contains("\(name) \(formatted)"), label)
                XCTAssertEqual(label.components(separatedBy: formatted).count - 1, 1, "duplicated \(name) in \(label)")
            }
        }
    }
}

/// Edit-mode remove-badge trailing clearance on composed cards, disk activity dots, and single-chart titles.
@MainActor
final class CardHeaderClearanceTests: XCTestCase {
    func testEditBadgeTrailingClearanceAcrossHeadersVolumesAndSingleChartCards() throws {
        let width = DS.Metrics.popupWidth, badgeClearance = DS.Metrics.popupRemoveBadgeSize + 6, badgeLeft = width - DS.Metrics.popupRemoveBadgeInset - DS.Metrics.popupRemoveBadgeSize
        let normal = HeaderLeafView.readingRect(width: width, reservesTrailingClearance: false), editing = HeaderLeafView.readingRect(width: width, reservesTrailingClearance: true)
        XCTAssertTrue([normal.maxX, editing.maxX, editing.minX] == [width - DS.Metrics.popupInset, normal.maxX - badgeClearance, normal.minX] && editing.maxX <= badgeLeft - 2)

        let overlap = HeaderLeafView.layoutRects(width: width, title: "Very Long Metric Title", primaryText: "99.9%", detail: "3.45 GHz · 88°", reservesTrailingClearance: true)
        let titleOnly = HeaderLeafView.layoutRects(width: width, title: "Very Long Metric Title", detail: "3.45 GHz · 88°", reservesTrailingClearance: true)
        XCTAssertEqual(overlap.detail.maxX, editing.maxX, accuracy: 0.01)
        XCTAssertTrue(try overlap.title.maxX <= overlap.detail.minX - 6 + 0.01 && XCTUnwrap(overlap.primary).maxX <= overlap.detail.minX - 6 + 0.01 && titleOnly.title.maxX <= titleOnly.detail.minX - 6 + 0.01)
        // Baseline alignment: title, primary reading, and detail share the same baseline.
        let primaryRect = try XCTUnwrap(overlap.primary)
        U.assertApprox([(overlap.title.minY + DS.Font.body.ascender, primaryRect.minY + DS.Font.headerReading.ascender),
                        (overlap.detail.minY + DS.Font.headerDetail.ascender, primaryRect.minY + DS.Font.headerReading.ascender)], accuracy: 0.05)

        let cpuSnap = U.snapshot([U.series(BuiltinMetrics.cpuFrequency, 3_200_000_000), U.series(BuiltinMetrics.cpuTemperature, 58)])
        let cpuCard = U.cardView(BuiltinCards.cpu(), snapshot: cpuSnap), header = try XCTUnwrap(U.views(of: HeaderLeafView.self, in: cpuCard).first)
        XCTAssertFalse(header.reservesTrailingClearance)
        cpuCard.reservesHeaderTrailingClearance = true
        cpuCard.update(cpuSnap)
        XCTAssertTrue(header.reservesTrailingClearance)

        let diskCard = U.cardView(BuiltinCards.disk()), volumeList = try XCTUnwrap(U.views(of: VolumeListLeafView.self, in: diskCard).first)
        let restingX = VolumeListLeafView.activityDotX(reservesTrailingClearance: false), editingX = VolumeListLeafView.activityDotX(reservesTrailingClearance: true)
        XCTAssertFalse(volumeList.reservesTrailingClearance)
        diskCard.reservesHeaderTrailingClearance = true
        XCTAssertTrue(volumeList.reservesTrailingClearance && editingX + DS.Metrics.activityDot < badgeLeft)
        U.assertApprox([(restingX, DS.Metrics.popupInset + DS.Metrics.blockContentWidth - DS.Metrics.activityDot), (editingX, restingX - DS.Metrics.popupRemoveBadgeSize - DS.Metrics.popupRemoveBadgeInset)], accuracy: 0.01)

        let single = U.cardView(.singleChart(ChartBinding(chart: .value, metrics: [.local(BuiltinMetrics.cpuUtilization.name)], title: .literal("Very Long Single Chart Metric Title"))))
        let titleLabel = try XCTUnwrap(U.views(of: NSTextField.self, in: single).first), restingMaxX = titleLabel.frame.maxX
        single.reservesHeaderTrailingClearance = true
        single.layoutSubtreeIfNeeded()
        U.assertApprox([(restingMaxX, width - DS.Metrics.popupInset), (titleLabel.frame.maxX, restingMaxX - DS.Metrics.popupRemoveBadgeSize - DS.Metrics.popupRemoveBadgeInset)], accuracy: 0.01)
        XCTAssertLessThanOrEqual(titleLabel.frame.maxX, badgeLeft - 2)
    }
}

/// The energy card's battery row: desktop stays 76pt, battery grows by rowHeight, missing pieces stay omitted.
@MainActor
final class BatteryRowTests: XCTestCase {
    private let rowHeight = DS.Metrics.powerBatteryRowHeight + DS.Metrics.powerBatteryRowGap
    private func battery(_ percent: Int?, _ state: BatteryStatus.State, watts: Double? = nil, minutes: Int? = nil) -> BatteryStatus { BatteryStatus(percent: percent, state: state, watts: watts, minutesRemaining: minutes) }

    func testBatteryRowLayoutFormattingClampingAndRendering() throws {
        let laptop = battery(64, .charging, watts: 18, minutes: 42), cards = [BuiltinCards.cpu(), BuiltinCards.memory(), BuiltinCards.power()].map(CardView.init(card:))
        cards.forEach { $0.update(AppSnapshot(battery: nil)) }
        let desktopHeights = cards.map(\.cardHeight)
        XCTAssertTrue(desktopHeights[2] == 76 && U.views(of: BatteryLeafView.self, in: cards[2]).first?.frame.height == 0)
        cards.forEach { $0.update(AppSnapshot(battery: laptop)) }
        XCTAssertEqual(cards.map(\.cardHeight), [desktopHeights[0], desktopHeights[1], desktopHeights[2] + rowHeight])
        cards[2].frame = NSRect(x: 0, y: 0, width: 301, height: cards[2].cardHeight)
        cards[2].layoutSubtreeIfNeeded()
        XCTAssertEqual(U.views(of: BatteryLeafView.self, in: cards[2]).first?.frame.height, rowHeight)

        let l10n = L10n.shared
        for (sample, expected) in [
            (laptop, l10n.text("battery.charging", "18 W") + " · " + l10n.text("battery.time.toFull", "0:42")),
            (battery(82, .discharging, watts: -12.4, minutes: 221), l10n.text("battery.discharging", "12 W") + " · " + l10n.text("battery.time.remaining", "3:41")),
            (battery(100, .charged, watts: 0), l10n.text("battery.charged")), (battery(80, .pluggedIn), l10n.text("battery.pluggedIn")), (battery(nil, .discharging), l10n.text("battery.discharging.short")),
        ] { XCTAssertEqual(BatteryLeafView.detail(sample), expected) }
        XCTAssertEqual([BatteryLeafView.percentText(nil), BatteryLeafView.percentText(64)], [MetricFormatter.missing, "64%"])

        let savedLocale = MetricFormatter.currentLocale, german = Locale(identifier: "de_DE")
        defer { MetricFormatter.currentLocale = savedLocale }
        MetricFormatter.currentLocale = german
        XCTAssertEqual(BatteryLeafView.watts(1_250), "\(MetricFormatter(locale: german).string(value: 1_250, format: .number(fractionDigits: 0))) W")
        MetricFormatter.currentLocale = savedLocale

        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(BatteryLeafView.watts(bad), MetricFormatter.missing)
            for (sample, expected) in [
                (battery(64, .charging, watts: bad, minutes: 42), l10n.text("battery.charging.short") + " · " + l10n.text("battery.time.toFull", "0:42")),
                (battery(80, .discharging, watts: bad), l10n.text("battery.discharging.short")), (battery(80, .pluggedIn, watts: bad), l10n.text("battery.pluggedIn")), (battery(50, .unknown, watts: bad), l10n.text("battery.unknown")),
            ] { XCTAssertEqual(BatteryLeafView.detail(sample), expected) }
            for state in [BatteryStatus.State.charging, .discharging, .charged, .pluggedIn, .unknown] {
                let row = BatteryLeafView.rowText(battery(50, state, watts: bad)).lowercased()
                XCTAssertFalse(row.contains("nan") || row.contains("inf"), "non-finite watts leaked: \(row)")
            }
        }
        let readings = [battery(78, .charging, watts: 36, minutes: 38), battery(78, .discharging, watts: -36, minutes: 221)]
        for language in [AppLanguage.english, .simplifiedChinese] {
            U.withLanguage(language) { for r in readings { XCTAssertLessThanOrEqual(TextDraw.size(BatteryLeafView.rowText(r), font: DS.Font.blockLegendValue).width, DS.Metrics.blockContentWidth, language.rawValue) } }
        }
        let maxInner = DS.Metrics.batteryGlyphWidth - 3
        for (percent, expected) in [(nil, 0.0), (-10, 0.0), (0, 0.0), (50, maxInner * 0.5), (100, maxInner), (140, maxInner)] as [(Int?, CGFloat)] {
            XCTAssertEqual(BatteryLeafView.fillWidth(for: percent), expected, accuracy: 0.001)
        }
        try U.withVisualDefaults {
            let leaf = BatteryLeafView(frame: NSRect(x: 0, y: 0, width: 301, height: rowHeight))
            leaf.update(battery(150, .charging, watts: 24, minutes: 30))
            let rep = try XCTUnwrap(U.renderBitmap(leaf, appearance: .darkAqua))
            let rowMidY = 0.5 + DS.Metrics.powerBatteryRowGap + (DS.Metrics.powerBatteryRowHeight - DS.Metrics.powerBatteryRowGap - 0.5) / 2
            XCTAssertGreaterThan(U.inkCount(in: rep, viewWidth: 301, rect: NSRect(x: DS.Metrics.popupInset + DS.Metrics.batteryGlyphWidth + 4, y: rowMidY - 6, width: 10, height: 12), minAlpha: 0.1), 0)
        }
    }
}

/// Time-slot bar and sparkline gap rendering on offscreen card bitmaps.
@MainActor
final class BarColumnRenderTests: XCTestCase {
    private let cardWidth: CGFloat = 301, start = Date(timeIntervalSince1970: 10_000)
    private var contentWidth: CGFloat { cardWidth - DS.Metrics.popupInset * 2 }

    private func columns(_ series: [ChartSeries]) -> Int { BarColumns.fittingColumns(series: series, maximum: max(1, Int(contentWidth / DS.Metrics.barPitch))) }
    private func series(_ points: [ChartPoint], name: String, role: ColorRole) -> ChartSeries {
        U.customSeries(source: "local", resource: "local", name: MetricName(rawValue: name), points: points, title: name, format: .percent(fractionDigits: 0), role: role)
    }
    private func renderCPUCard(_ resolved: [ChartSeries]) throws -> NSBitmapImageRep {
        let body = U.cardView(BuiltinCards.cpu(), width: cardWidth, height: 120)
        body.drawsSurface = false
        body.update(U.snapshot(resolved, at: start))
        body.layoutSubtreeIfNeeded()
        return try XCTUnwrap(U.renderBitmap(body))
    }
    private func hasInk(_ rep: NSBitmapImageRep, column: Int, series: [ChartSeries]) -> Bool {
        let factor = CGFloat(rep.pixelsWide) / cardWidth, step = contentWidth / CGFloat(columns(series))
        let top = Int((CGFloat(rep.pixelsHigh) / factor - 94) * factor), bottom = Int((CGFloat(rep.pixelsHigh) / factor - 24) * factor)
        let left = Int((DS.Metrics.popupInset + CGFloat(column) * step) * factor), right = Int((DS.Metrics.popupInset + CGFloat(column + 1) * step - 1) * factor)
        return U.opaquePixelCount(in: rep, xRange: left..<(max(left, right) + 1), yRange: top..<bottom, minAlpha: 0.35) > 0
    }
    private func cpuSeries(_ user: [ChartPoint], _ system: [ChartPoint]) -> [ChartSeries] {
        [series(user, name: "system.cpu.user.utilization", role: .primary), series(system, name: "system.cpu.system.utilization", role: .secondary)]
    }

    func testTheCPUHistogramLeavesAGapEmptyAndDrawsContinuousSeries() throws {
        let gappedTicks = (0..<60).filter { !(20..<35).contains($0) }, user = U.points(gappedTicks.map { (Double($0) * 2, 30) }, from: start), system = U.points(gappedTicks.map { (Double($0) * 2, 20) }, from: start)
        let resolved = cpuSeries(user, system), rep = try renderCPUCard(resolved), columnCount = columns(resolved), layout = BarColumns.make(points: [user, system], columns: columnCount)
        var runs: [[Int]] = []
        for column in 0..<columnCount where !layout.isFilled(column) {
            if runs.last?.last == column - 1 { runs[runs.count - 1].append(column) } else { runs.append([column]) }
        }
        let hole = try XCTUnwrap(runs.first { $0.count >= 5 && $0.first! > 0 && $0.last! + 1 < columnCount && layout.isFilled($0.first! - 1) && layout.isFilled($0.last! + 1) })
        XCTAssertTrue(hole.count == 15 && hole.dropFirst().dropLast().allSatisfy { !hasInk(rep, column: $0, series: resolved) } && [hole.first! - 1, hole.last! + 1].allSatisfy { hasInk(rep, column: $0, series: resolved) })

        let continuous = U.points((0..<60).map { (Double($0) * 2, 30) }, from: start), contResolved = cpuSeries(continuous, continuous), contRep = try renderCPUCard(contResolved), contColumns = columns(contResolved)
        let filled = (0..<contColumns).filter { BarColumns.make(points: [continuous, continuous], columns: contColumns).isFilled($0) }
        XCTAssertTrue(filled.count > 30 && filled.allSatisfy { hasInk(contRep, column: $0, series: contResolved) })
    }

    func testTheSparklineBreaksAtAGap() throws {
        let view = PlotChartView(kind: .sparkline, frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        let samples: [(TimeInterval, Double)] = (0..<60)
            .filter { !(20..<35).contains($0) }
            .map { (Double($0) * 2.0, 0.4 + 0.1 * sin(Double($0))) }
        let points = U.points(samples, from: start)
        view.reading = ChartReading(series: [series(points, name: "system.cpu.utilization", role: .primary)])
        let rep = try XCTUnwrap(U.renderBitmap(view)), factor = CGFloat(rep.pixelsWide) / 240
        func columnHasInk(_ column: Int) -> Bool {
            let x = Int((CGFloat(column) + 0.5) * 240 / 59 * factor)
            return stride(from: 0, to: rep.pixelsHigh, by: 2).contains { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.35 }
        }
        XCTAssertTrue((22..<33).allSatisfy { !columnHasInk($0) } && columnHasInk(15) && columnHasInk(40))
    }
}

/// Aged and stale reading ink verification on value and ring chart views.
@MainActor
final class FreshnessRenderTests: XCTestCase {
    private func agedSeries(freshness: Freshness? = nil, expectedInterval: TimeInterval? = nil) -> ChartSeries {
        let points = (0..<30).map { ChartPoint(timestamp: canvasNow.addingTimeInterval(Double($0) * 60 - 1_800), value: Double($0 % 10) * 4) }
        return U.customSeries(name: "custom.push", points: points, title: "Push", format: .percent(fractionDigits: 0), at: canvasNow, freshness: freshness ?? Freshness.evaluate(lastSeen: points.last?.timestamp, cadence: .unknown, now: canvasNow), expectedInterval: expectedInterval)
    }

    func testAgedAndStaleInkOnValueAndRingViews() throws {
        let leftRect = NSRect(x: 0, y: 0, width: 140, height: 28), rightRect = NSRect(x: 140, y: 0, width: 140, height: 28)
        let valueView = PlotChartView(kind: .value, frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        valueView.reading = ChartReading(series: [agedSeries()])
        let valueInk = U.inkCount(in: try XCTUnwrap(U.renderBitmap(valueView)), viewWidth: 280, rect: leftRect)
        valueView.qualifierText = "12m ago"
        let withAge = try XCTUnwrap(U.renderBitmap(valueView))
        XCTAssertTrue(valueInk > 0 && U.inkCount(in: withAge, viewWidth: 280, rect: rightRect) > 0 && U.inkCount(in: withAge, viewWidth: 280, rect: leftRect) == valueInk)

        let stale = agedSeries(freshness: U.stale(at: canvasNow), expectedInterval: 2)
        (valueView.reading, valueView.reasonText, valueView.qualifierText) = (ChartReading(series: [stale]), L10n(language: .english).text(for: stale.freshness), "12m ago")
        XCTAssertTrue(try !stale.isAvailable && U.inkCount(in: XCTUnwrap(U.renderBitmap(valueView)), viewWidth: 280, rect: rightRect) == 0)

        let ring = RingChartView(frame: NSRect(x: 0, y: 0, width: 96, height: 96)), band = NSRect(x: 0, y: 61, width: 96, height: 16)
        ring.reading = ChartReading(series: [agedSeries()])
        let plain = try XCTUnwrap(U.renderBitmap(ring))
        ring.qualifierText = "2h ago"
        XCTAssertTrue(try U.inkCount(in: plain, viewWidth: 96, rect: NSRect(x: 20, y: 39, width: 56, height: 18)) > 0
                      && U.inkCount(in: XCTUnwrap(U.renderBitmap(ring)), viewWidth: 96, rect: band) > U.inkCount(in: plain, viewWidth: 96, rect: band))
    }
}
