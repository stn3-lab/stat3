import XCTest
@testable import Stat3Model

/// A card is the unit of composition: a small layout tree plus an optional sub-card. These tests
/// pin the tree, where a card may live, and the wire format a declaration or a layout file uses.
final class CardTests: XCTestCase {
    private typealias M = ModelTestSupport
    private let cpu = MetricRef.local("system.cpu.utilization")
    private let gpu = MetricRef.local("system.gpu.utilization")
    private let memory = MetricRef.local("system.memory.pressure")

    private func ring(_ ref: MetricRef, subCard: String? = nil) -> CardNode {
        .chart(M.binding(.ring, [ref]), subCard: subCard)
    }

    private func assertInvalid(_ card: Card, issue: CardIssue, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(card.issues(on: .popup).contains(issue), message, file: file, line: line)
        XCTAssertFalse(SurfaceLayout(surface: .popup, cards: [card]).isValid, message, file: file, line: line)
    }

    func testAGPUCardComposesARowOfRingsOverAReading() throws {
        let card = Card(layout: .column([.row([ring(cpu), ring(gpu), ring(memory)]), .reading(cpu, label: .literal("CPU"))]))
        XCTAssertEqual([card.charts.count, card.layout.leaves.count], [3, 4])
        try M.assertStableRoundTrip(card.layout)
    }

    func testEveryBuiltInCardCarriesItsMeasuredBlock() {
        for (card, height) in [
            (BuiltinCards.cpu(), CGFloat(120)), (BuiltinCards.gpu(), 105), (BuiltinCards.power(), 76),
            (BuiltinCards.memory(), 112), (BuiltinCards.disk(), 84), (BuiltinCards.network(), 100), (BuiltinCards.temperature(), 88),
        ] { XCTAssertEqual(card.height, height) }
    }

    func testAHandComposedCardDeclaresNoHeightOfItsOwn() {
        let rings: CardNode = .row([
            .ring(RingLeaf(metric: BuiltinMetrics.cpuTemperature.ref())),
            .ring(RingLeaf(metric: BuiltinMetrics.gpuTemperature.ref())),
        ])
        XCTAssertNil(Card(layout: rings).height, "only a built-in declares a block")
        XCTAssertNil(Card(layout: .column([rings, .reading(cpu)])).height)
    }

    func testACardLivesOnlyWhereEveryChartLives() {
        let sparkline: CardNode = .chart(M.binding(.sparkline, [cpu])), line: CardNode = .chart(M.binding(.line, [cpu, gpu]))
        let cases: [(CardNode, Set<Placement>)] = [
            (sparkline, [.menuBar, .popup, .panel]), (line, [.popup, .panel]), (.column([sparkline, line]), [.popup, .panel]),
        ]
        for (node, expected) in cases { XCTAssertEqual(Card(layout: node).placements, expected) }
        XCTAssertFalse(Card(layout: .column([sparkline, line])).isPlaceable(on: .menuBar))
    }

    func testARingGroupCardReachesTheEdgeStripAndTheDock() {
        XCTAssertEqual(M.chartCard(.ringGroup, [cpu]).placements, [.popup, .panel, .edgeStrip, .dock])
    }

    func testACardWithASubCardIsPopupOnly() {
        let card = Card(layout: ring(cpu), subCard: "cpu.list")
        XCTAssertTrue(card.namesSubCard)
        XCTAssertEqual(card.placements, [.popup])
        XCTAssertTrue(card.issues(on: .menuBar).contains(.subCardNeedsPopup))
        XCTAssertTrue(card.issues(on: .popup).isEmpty, "\(card.issues(on: .popup))")
    }

    func testAChartInsideTheCardCanNameItsOwnSubCard() {
        let card = Card(layout: .row([ring(cpu, subCard: "cpu.cores"), ring(gpu)]))
        XCTAssertTrue(card.namesSubCard)
        XCTAssertEqual(card.placements, [.popup])
    }

    func testAnOrdinaryCardsSubCardPresenceIsDerived() {
        XCTAssertNil(Card(layout: ring(cpu)).subCard)
        XCTAssertFalse(Card(layout: ring(cpu)).namesSubCard)
    }

    func testValidationCatchesArityAndContainerMistakes() {
        XCTAssertEqual(M.chartCard(.mirroredBars, [cpu]).issues(on: .popup), [.wrongArity(path: "layout.chart", expected: 2...2, actual: 1)])
        for (node, expected) in [
            (CardNode.row([ring(cpu), ring(gpu)], weights: [1]), CardIssue.weightsMismatch(path: "layout")),
            (.grid(columns: 0, [ring(cpu)]), .gridNeedsColumns(path: "layout")),
            (.reading(MetricRef(source: "", resource: .all, name: "x")), .invalidMetric(path: "layout")),
        ] { XCTAssertTrue(Card(layout: node).issues(on: .popup).contains(expected)) }
    }

    func testAChartThatCannotLiveOnTheSurfaceIsReported() {
        XCTAssertEqual(M.chartCard(.mirroredBars, [cpu, gpu]).issues(on: .edgeStrip), [
            .unsupportedPlacement(path: "layout", chart: .mirroredBars, placement: .edgeStrip),
        ])
    }

    func testTheWireFormatStaysSmallForAHandWrittenFile() throws {
        let json = try M.jsonObject(CardNode.chart(M.binding(.value, [cpu], title: .literal("CPU"))))
        XCTAssertEqual(json["chart"] as? String, "value")
        XCTAssertNotNil(json["metrics"])
        XCTAssertNil(json["id"])
    }

    func testASingleChartCardKeepsItsTitleAndOrigin() {
        let binding = M.binding(.value, [cpu], title: .literal("CPU")), card = Card.singleChart(binding, origin: "otlp|build")
        XCTAssertTrue(card.title == binding.title && card.origin == "otlp|build" && card.charts == [binding] && card.issues(on: .menuBar).isEmpty)
    }

    func testACardRoundTripsThroughJSON() throws {
        let card = Card(layout: .grid(columns: 2, [ring(cpu), .legendRow([cpu, gpu])]), subCard: nil, origin: "local|demo")
        let decoded = try M.assertStableRoundTrip(card)
        XCTAssertTrue(decoded.id == card.id && decoded.origin == card.origin && decoded.charts.map(\.chart) == card.charts.map(\.chart))
    }

    func testARingLeafCarriesItsLabelStyleAndSize() throws {
        let node = CardNode.ring(RingLeaf(metric: gpu, label: .literal("FREQ"), size: .large, value: .gigahertz, labelBelow: false))
        try M.assertStableRoundTrip(node)
        let json = try M.jsonObject(node)
        XCTAssertTrue(json["size"] as? String == "large" && json["value"] as? String == "gigahertz" && json["labelBelow"] as? Bool == false && json["metric"] == nil)
    }

    /// The built-in GPU card is a composition, so it can only live on the popup; a single ring is
    /// still a card the edge strip and Dock can draw.
    func testTheBuiltInGPUCardIsPopupOnly() {
        let card = BuiltinCards.gpu()
        XCTAssertTrue(card.layout.leaves.count == 4 && card.placements == [.popup, .panel] && card.issues(on: .popup).isEmpty)
        XCTAssertEqual(Card(layout: .ring(RingLeaf(metric: gpu))).placements, [.menuBar, .popup, .panel, .edgeStrip, .dock])
    }

    func testSingleChartFactoryWrapsBindingWithoutUpgrading() {
        let binding = M.binding(.ringGroup, [BuiltinMetrics.gpuUtilization.ref(), BuiltinMetrics.gpuMemoryUtilization.ref(), BuiltinMetrics.gpuFrequency.ref()], title: .localized("popup.gpu"))
        let id = UUID(), card = Card.singleChart(binding, id: id, origin: "local|gpu")
        XCTAssertTrue(card.id == id && card.origin == "local|gpu" && card.title == .localized("popup.gpu") && card.layout == .chart(binding, subCard: nil) && card.height == nil)
    }

    func testTheBuiltInTemperatureCardUsesItsRingRow() {
        let card = BuiltinCards.temperature()
        XCTAssertTrue(card.layout.leaves.count == 3 && card.issues(on: .popup).isEmpty)
        guard case .ring(let second) = card.layout.leaves[1] else { return XCTFail("expected a ring leaf") }
        XCTAssertTrue(second.value == .degrees && !second.labelBelow && second.detail?.metric.name == BuiltinMetrics.gpuFrequency.name)
    }

    func testSurfaceLayoutMetricsIncludesAllComposedCardRefs() {
        let cpuFreq = BuiltinMetrics.cpuFrequency.ref(), cpuTemp = BuiltinMetrics.cpuTemperature.ref()
        let gpuFreq = BuiltinMetrics.gpuFrequency.ref(), memComp = BuiltinMetrics.memoryComposition.ref()
        let memLimit = BuiltinMetrics.memoryLimit.ref(), power = BuiltinMetrics.powerTotal.ref()
        let composed = Card(layout: .column([
            .header(HeaderLeaf(title: .literal("CPU"), readings: [HeaderReading(metric: cpuFreq), HeaderReading(metric: cpuTemp, value: .degrees)], primary: cpu)),
            .row([
                .ring(RingLeaf(metric: gpu, detail: RingDetail(metric: gpuFreq), composition: RingComposition(metric: memComp, denominator: memLimit))),
                .reading(power, label: .literal("Power")),
            ]),
            .legendRow([memory]),
        ]))
        let metrics = SurfaceLayout(surface: .popup, cards: [composed, BuiltinCards.cpu()]).metrics
        for expected in [cpu, cpuFreq, cpuTemp, gpu, gpuFreq, memComp, memLimit, power, memory] { XCTAssertTrue(metrics.contains(expected)) }

        // Built-in CPU card exposes its header slow metrics (frequency & temperature) to demand gating.
        let cpuMetricNames = Set(SurfaceLayout(surface: .popup, cards: [BuiltinCards.cpu()]).metrics.map(\.name))
        for expected in [BuiltinMetrics.cpuUtilization.name, BuiltinMetrics.cpuFrequency.name, BuiltinMetrics.cpuTemperature.name] {
            XCTAssertTrue(cpuMetricNames.contains(expected))
        }
    }

    func testHostileCardValidationEnforcesBoundsAndWiresIntoSurfaceLayout() {
        var nested: CardNode = ring(cpu)
        for _ in 0..<(CardNode.maxDepth + 1) { nested = .column([nested]) }
        let deepCard = Card(layout: nested)
        XCTAssertTrue(deepCard.issues(on: .popup).contains(where: \.isMaxDepthExceeded))
        XCTAssertFalse(SurfaceLayout(surface: .popup, cards: [deepCard]).isValid)

        assertInvalid(Card(layout: .grid(columns: -2, [ring(cpu)])), issue: .gridNeedsColumns(path: "layout"))
        assertInvalid(Card(layout: .grid(columns: CardNode.maxGridColumns + 1, [ring(cpu)])), issue: .tooManyGridColumns(path: "layout"))
        let emptyRow = Card(layout: .row([]))
        XCTAssertEqual(emptyRow.issues(on: .popup).filter { $0 == .emptyLayout }.count, 1)
        XCTAssertFalse(SurfaceLayout(surface: .popup, cards: [emptyRow]).isValid)

        for badHeight in [CGFloat.nan, .infinity, -.infinity, 0, -10, 1e20, Card.maxHeight + 1] {
            assertInvalid(Card(layout: ring(cpu), height: badHeight), issue: .invalidHeight, "height \(badHeight)")
        }
        XCTAssertTrue(SurfaceLayout(surface: .popup, cards: [Card(layout: ring(cpu), height: 120)]).isValid)

        for badWeights in [[Double.nan, 1], [.infinity, 1], [0, 1], [-1, 1], [1e308, 1e308]] {
            assertInvalid(Card(layout: .row([ring(cpu), ring(gpu)], weights: badWeights)), issue: .invalidWeight(path: "layout"), "weights \(badWeights)")
        }
        XCTAssertTrue(SurfaceLayout(surface: .popup, cards: [Card(layout: .row([ring(cpu), ring(gpu)], weights: [1, 2]))]).isValid)

        let wrongSurface = M.chartCard(.mirroredBars, [cpu, gpu])
        XCTAssertFalse(SurfaceLayout(surface: .edgeStrip, cards: [wrongSurface]).isValid)
        XCTAssertFalse(Configuration(layouts: [SurfaceLayout(surface: .edgeStrip, cards: [wrongSurface])]).isValid)
    }

    func testDualDockValueCardAcceptsTwoMetricsOnDockOnly() {
        let dual = M.chartCard(.value, [cpu, memory])
        XCTAssertTrue(dual.issues(on: .dock).isEmpty, "\(dual.issues(on: .dock))")
        XCTAssertTrue(SurfaceLayout(surface: .dock, cards: [dual]).isValid)

        for other in Placement.allCases where other != .dock {
            XCTAssertEqual(dual.issues(on: other), [.wrongArity(path: "layout.chart", expected: 1...1, actual: 2)])
        }

        let triple = M.chartCard(.value, [cpu, gpu, memory])
        XCTAssertEqual(triple.issues(on: .dock), [.wrongArity(path: "layout.chart", expected: 1...2, actual: 3)])
        XCTAssertFalse(SurfaceLayout(surface: .dock, cards: [triple]).isValid)
    }

    func testBatteryLeafPreservesDetailsWireFormat() throws {
        let json = try M.jsonObject(CardNode.battery)
        XCTAssertEqual(json["details"] as? String, "battery")
        try M.assertStableRoundTrip(CardNode.battery)

        XCTAssertEqual(try M.decode(CardNode.self, #"{"details":"battery"}"#), .battery)
        XCTAssertThrowsError(try M.decode(CardNode.self, #"{"details":"location"}"#))
    }
}

final class BindingTests: XCTestCase {
    private typealias M = ModelTestSupport

    func testCapabilitiesSelectorsAndMetricRefValidation() throws {
        let ringGroup = ChartRegistry.capability(for: .ringGroup)
        XCTAssertTrue(ringGroup.arity == 1...8 && !ringGroup.placements.contains(.menuBar) && ringGroup.placements.contains(.edgeStrip))
        XCTAssertEqual([ChartRegistry.capability(for: .mirroredBars).arity, ChartRegistry.capability(for: .value).arity], [2...2, 1...1])
        XCTAssertTrue(ChartRegistry.capability(for: .value).placements.contains(.dock))

        for selector in [ResourceSelector.thisHost, .all, .id("host-1")] { XCTAssertEqual(try M.roundTrip(selector), selector) }
        for (ref, expected) in [
            (MetricRef.local("system.cpu.utilization"), true),
            (MetricRef(source: "local", resource: .id("host-1"), name: "system.cpu.utilization"), true),
            (MetricRef(source: "", resource: .thisHost, name: "system.cpu.utilization"), false),
        ] { XCTAssertEqual(ref.isValid, expected) }
    }

    func testMatchingListsCompatibleChartKindsPerSurfaceShapeAndHistory() throws {
        let descriptor = try M.descriptor(), multiSeries = try M.descriptor(name: "system.disk.io.rate", unit: .bytesPerSecond, shape: .multiSeries, semantics: .rate)
        let cases: [(MetricDescriptor, Placement, Bool, Set<ChartKind>)] = [
            (descriptor, .menuBar, true, [.value, .ring, .sparkline, .bars, .mirroredBars, .stackedBars]),
            (descriptor, .edgeStrip, true, [.value, .ring, .ringGroup]),
            (multiSeries, .popup, true, [.line, .detailCard]),
            (descriptor, .menuBar, false, [.value, .ring]),
        ]
        for (desc, placement, history, expected) in cases {
            XCTAssertEqual(Set(ChartRegistry.matching(descriptor: desc, on: placement, history: history)), expected)
        }
        let popup = ChartRegistry.matching(descriptor: descriptor, on: .popup)
        XCTAssertTrue(popup.contains(.line) && popup.contains(.stackedBars))
    }
}
