import XCTest
@testable import Stat3Model

final class ConfigurationTests: XCTestCase {
    private typealias M = ModelTestSupport

    func testFactoryConfigurationIsValidAndCoversEverySurface() {
        let configuration = Configuration.factory
        XCTAssertTrue(configuration.isValid)
        for surface in SurfaceKind.allCases {
            XCTAssertNotNil(configuration.layout(for: surface), surface.rawValue)
        }

        XCTAssertEqual(configuration.layout(for: .popup)?.cards.count, 4)
        XCTAssertEqual(configuration.layout(for: .edgeStrip)?.cards.first?.primaryChart?.chart, .ringGroup)
        let menuBar = configuration.layout(for: .menuBar)?.cards
        XCTAssertEqual(menuBar?.count, 2)
        XCTAssertEqual(menuBar?.first?.primaryChart?.chart, .mirroredBars)
        XCTAssertEqual(menuBar?.first?.primaryChart?.metrics.count, 2)
        XCTAssertEqual(menuBar?.last?.primaryChart?.chart, .stackedBars)
        XCTAssertEqual(menuBar?.last?.primaryChart?.metrics.count, 2)
        XCTAssertEqual(configuration.layout(for: .dock)?.cards.first?.primaryChart?.chart, .value)
    }

    func testEveryFactoryCardPassesValidationAndReferencesKnownMetrics() throws {
        let knownNames = Set(try M.builtinDescriptors().keys.map(\.name))
        for layout in Configuration.factory.layouts {
            for card in layout.cards {
                let issues = card.issues(on: layout.surface.placement)
                XCTAssertTrue(issues.isEmpty, "\(layout.surface.rawValue): \(issues)")
            }
            for ref in layout.metrics {
                XCTAssertTrue(knownNames.contains(ref.name), "\(layout.surface.rawValue): unknown \(ref.name.rawValue)")
            }
        }
    }

    func testConfigurationRoundTrips() throws {
        let decoded = try M.roundTrip(Configuration.factory)
        XCTAssertEqual(decoded.schemaVersion, Configuration.currentSchemaVersion)
        XCTAssertEqual(decoded.layouts.count, SurfaceKind.allCases.count)
        XCTAssertTrue(decoded.isValid)
    }

    func testAnEdgeLayoutKeepsEverySlotThroughAFileRoundTrip() throws {
        let metrics = [BuiltinMetrics.cpuUtilization, BuiltinMetrics.memoryPressure, BuiltinMetrics.gpuUtilization]
        let refs = metrics.map { MetricRef.local($0.name) }
        let cards = metrics.map { M.singleCard($0, chart: .ringGroup) }
        let decoded = try M.roundTrip(Configuration(layouts: [SurfaceLayout(surface: .edgeStrip, cards: cards)]))

        let edge = try XCTUnwrap(decoded.layout(for: .edgeStrip))
        XCTAssertEqual(edge.cards.count, 3, "a second or third edge card is not dropped")
        XCTAssertEqual(edge.cards.compactMap(\.primaryChart).flatMap(\.metrics), refs)
    }

    func testSetLayoutReplacesTheSurfaceInPlace() {
        var configuration = Configuration.factory
        configuration.setLayout(SurfaceLayout(surface: .dock, cards: []))
        XCTAssertEqual(configuration.layout(for: .dock)?.cards.count, 0)
        XCTAssertEqual(configuration.layouts.filter { $0.surface == .dock }.count, 1)
    }

    func testDuplicateSurfacesAndDuplicateSlotIDsAreRejected() {
        let card = M.singleCard(BuiltinMetrics.cpuUtilization)
        XCTAssertFalse(SurfaceLayout(surface: .dock, cards: [card, card]).isValid)
        XCTAssertFalse(Configuration(layouts: [
            SurfaceLayout(surface: .dock, cards: []), SurfaceLayout(surface: .dock, cards: []),
        ]).isValid)
    }

    func testUnsupportedSchemaVersionIsRejected() {
        XCTAssertFalse(Configuration(schemaVersion: 99, layouts: []).isValid)
    }

    /// The version-1 wire shape, kept here so the upgrade is tested against a schema v1 file.
    private struct VersionOneFile: Encodable { var schemaVersion = 1, layouts: [VersionOneLayout] }
    private struct VersionOneSlot: Encodable { var id = UUID(), binding: ChartBinding, origin: String? }
    private struct VersionOneLayout: Encodable { var surface: SurfaceKind, slots: [VersionOneSlot] }

    func testAVersionOneFileUpgradesEachSlotToASingleChartCard() throws {
        let slot = VersionOneSlot(binding: M.binding(.value, [.local(BuiltinMetrics.cpuUtilization.name)], title: .literal("CPU")), origin: "local|demo")
        let decoded = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(VersionOneFile(layouts: [.init(surface: .dock, slots: [slot])])))
        XCTAssertEqual(decoded.schemaVersion, Configuration.currentSchemaVersion)
        XCTAssertTrue(decoded.isValid)
        let card = try XCTUnwrap(decoded.layout(for: .dock)?.cards.first)
        XCTAssertEqual(card.id, slot.id)
        XCTAssertEqual(card.primaryChart, slot.binding)
        XCTAssertEqual(card.title, slot.binding.title)
        XCTAssertEqual(card.origin, "local|demo")
    }

    func testALayoutIsWrittenWithCardsNotSlots() throws {
        let json = try M.jsonObject(Configuration.factory)
        XCTAssertEqual(json["schemaVersion"] as? Int, 2)
        for layout in try XCTUnwrap(json["layouts"] as? [[String: Any]]) {
            XCTAssertNotNil(layout["cards"], "\(layout["surface"] ?? "?")")
            XCTAssertNil(layout["slots"], "\(layout["surface"] ?? "?")")
        }
    }
}

final class MachineSupportTests: XCTestCase {
    func testAppleSiliconClassificationAndCurrentHost() {
        for (arm64, machine, supported) in [(Int32(1) as Int32?, "arm64" as String?, true), (0, "x86_64", false), (nil, "x86_64", false), (nil, nil, false)] {
            XCTAssertEqual(MachineSupport.classify(optionalARM64: arm64, machine: machine).isSupported, supported)
        }
        let intel = MachineSupport.classify(optionalARM64: 0, machine: "x86_64"), unknown = MachineSupport.classify(optionalARM64: nil, machine: nil)
        XCTAssertEqual([intel.machineName, unknown.machineName], ["x86_64", ""])
        XCTAssertNotNil(intel.reasonKey)
        XCTAssertNotNil(unknown.reasonKey)
        XCTAssertNil(MachineSupport.appleSilicon.reasonKey)
        XCTAssertTrue(MachineSupport.current().isSupported)
    }

    func testTheMachineIdentitySummaryNamesTheHostCpuAndOS() {
        let identity = MachineIdentity.current()
        XCTAssertFalse(identity.hostName.isEmpty)
        XCTAssertTrue(identity.summary.contains(identity.architecture))
        XCTAssertTrue(identity.summary.contains(identity.osVersion))
        XCTAssertTrue(identity.summary.contains(identity.cpuModel))
    }
}
