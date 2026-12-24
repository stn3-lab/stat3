import XCTest
@testable import Stat3Model

final class MenuBarModeTests: XCTestCase {
    private typealias M = ModelTestSupport
    private let resource: ResourceID = "host"

    private func choices(
        _ metric: BuiltinMetric, attributes: MetricAttributes? = nil,
        history: Bool = true, all: [BuiltinMetric] = BuiltinMetrics.all
    ) throws -> [MenuBarMode] {
        try MenuBarModeCatalog.choices(
            for: [.local(metric.name, attributes: attributes)],
            descriptors: M.builtinDescriptors(resource: resource, metrics: all),
            hasHistory: history
        )
    }

    func testTheChoicesFollowTheDataTheMetricHas() throws {
        let cases: [(BuiltinMetric, MetricAttributes?, [MenuBarMode], [MenuBarMode])] = [
            (BuiltinMetrics.cpuUtilization, nil, [.cores, .pie, .graph], [.bandwidth, .usedFree]),
            (BuiltinMetrics.networkIO, ["direction": "receive"], [.bandwidth, .networkStatus, .activity], [.cores]),
            (BuiltinMetrics.memoryUtilization, nil, [.usedFree, .pie], []),
            (BuiltinMetrics.cpuTemperature, nil, [.value, .label], [.cores, .pie]),
        ]
        for (metric, attrs, required, forbidden) in cases {
            let list = try choices(metric, attributes: attrs)
            for mode in required { XCTAssertTrue(list.contains(mode), "\(metric.name): expected \(mode)") }
            for mode in forbidden { XCTAssertFalse(list.contains(mode), "\(metric.name): unexpected \(mode)") }
        }
    }

    func testTheChoicesKeepTheReferenceOrder() throws {
        let cpu = try choices(BuiltinMetrics.cpuUtilization)
        let expected = MenuBarMode.referenceOrder.filter(cpu.contains)
        XCTAssertEqual(cpu, expected)
    }

    /// The network element lists Bandwidth third, before History; the CPU element's
    /// order has no such form. A single universal order put Bandwidth sixth on the network menu.
    func testTheNetworkChoicesUseTheNetworksOwnOrder() throws {
        let network = try choices(BuiltinMetrics.networkIO, attributes: ["direction": "receive"])
        XCTAssertEqual(network, MenuBarMode.networkOrder.filter(network.contains))
        XCTAssertEqual(Array(network.prefix(4)), [.label, .icon, .bandwidth, .history])
    }

    func testAStoredModeTheMetricCannotFeedFallsBackToTheChartDefault() {
        XCTAssertEqual(
            MenuBarModeCatalog.resolved(stored: .cores, chart: .mirroredBars, choices: [.value, .bandwidth]),
            .bandwidth
        )
        XCTAssertEqual(
            MenuBarModeCatalog.resolved(stored: nil, chart: .bars, choices: [.value]), .value,
            "the chart's default is not offered, so the list's first honest fallback wins"
        )
    }

    private func menuBarLayout(chart: ChartKind = .ring) -> (Card, SurfaceLayout) {
        let card = M.singleCard(BuiltinMetrics.cpuUtilization, chart: chart)
        return (card, SurfaceLayout(surface: .menuBar, cards: [card]))
    }

    func testAModeStoredOnTheSurfaceSurvivesAFileRoundTrip() throws {
        var (card, layout) = menuBarLayout()
        layout.setMenuBarMode(.cores, for: card.id)
        let decoded = try M.roundTrip(layout)
        XCTAssertEqual(decoded.menuBarMode(for: card.id), .cores)
        XCTAssertEqual(decoded.cards.map(\.id), [card.id])
    }

    func testMovingACardOffTheMenuBarDropsItsMode() {
        var (card, menuBar) = menuBarLayout()
        menuBar.setMenuBarMode(.cores, for: card.id)
        let moved = SurfaceTransfer.moving(slot: card.id, from: menuBar, to: SurfaceLayout(surface: .edgeStrip))
        XCTAssertEqual(moved?.source.menuBarMode(for: card.id), nil)
        XCTAssertEqual(moved?.destination.cards.map(\.id), [card.id])
    }

    func testElementOptionsSurviveAFileRoundTripAndDefaultsAreNotWritten() throws {
        var (card, layout) = menuBarLayout(chart: .bars)
        layout.setMenuBarOptions(.default, for: card.id)
        XCTAssertNil(layout.menuBarOptions(for: card.id))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(layout), as: UTF8.self).contains("menuBarOptions"))

        var options = MenuBarOptions()
        options.cpuBreakdown = .performanceAndEfficiencyCores
        options.network.units = .magnitude
        options.network.decimals = .two
        options.network.primaryInterface = "en0"
        options.diskActivityThreshold = .tenKB
        options.volume = "/Volumes/Data"
        options.sensor = "Tp01"
        layout.setMenuBarOptions(options, for: card.id)
        XCTAssertEqual(try M.roundTrip(layout).menuBarOptions(for: card.id), options)
    }

    func testMovingACardOffTheMenuBarDropsItsElementOptions() {
        var (card, menuBar) = menuBarLayout(chart: .bars)
        var options = MenuBarOptions()
        options.network.showArrows = false
        menuBar.setMenuBarOptions(options, for: card.id)
        let moved = SurfaceTransfer.moving(slot: card.id, from: menuBar, to: SurfaceLayout(surface: .edgeStrip))
        XCTAssertNil(moved?.source.menuBarOptions(for: card.id))
    }

    func testActivityThresholdsUseTheReferenceLadder() {
        let cases: [(ActivityThreshold, Double)] = [
            (.automatic, 1_024), (.oneKB, 1_024), (.tenKB, 10 * 1_024), (.hundredKB, 100 * 1_024), (.oneMB, 1_024 * 1_024),
        ]
        for (threshold, expected) in cases { XCTAssertEqual(threshold.bytesPerSecond, expected) }
    }

    func testCapabilitiesMatchResourceSelectorAndOTLPRatioSemantics() throws {
        let ratio = try M.descriptor(source: "otlp", resource: "worker-a", name: "ai.cache.hit", unit: .one, semantics: .ratio)
        let count = try M.descriptor(source: "otlp", resource: "worker-b", name: "ai.cache.hit", unit: .one, semantics: .count)
        let descriptors = [ratio.identity: ratio, count.identity: count]

        let ratioRef = MetricRef(source: "otlp", resource: .id("worker-a"), name: "ai.cache.hit")
        let countRef = MetricRef(source: "otlp", resource: .id("worker-b"), name: "ai.cache.hit")
        let ratioChoices = MenuBarModeCatalog.choices(for: [ratioRef], descriptors: descriptors, hasHistory: true)
        let countChoices = MenuBarModeCatalog.choices(for: [countRef], descriptors: descriptors, hasHistory: true)

        XCTAssertTrue(ratioChoices.contains(.bar), "OTLP .ratio semantics must offer fraction modes")
        XCTAssertTrue(ratioChoices.contains(.pie))
        XCTAssertFalse(countChoices.contains(.bar), "resource-matched .count descriptor must not borrow another resource's .ratio capability")
        XCTAssertFalse(countChoices.contains(.pie))
    }
}
