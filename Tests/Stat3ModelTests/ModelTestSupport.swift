import Foundation
import XCTest
@testable import Stat3Model

/// Shared JSON round-trip, descriptor, layout, and assertion helpers for `Stat3ModelTests`.
enum ModelTestSupport {
    static let referenceDate = Date(timeIntervalSince1970: 1_000)

    static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    static func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    static func canonicalJSON(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func jsonObject(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    @discardableResult
    static func assertStableRoundTrip<T: Codable>(
        _ value: T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> T {
        let first = try canonicalJSON(value)
        let decoded = try JSONDecoder().decode(T.self, from: first)
        XCTAssertEqual(try canonicalJSON(decoded), first, file: file, line: line)
        return decoded
    }

    static func assertThrows<E: Error & Equatable>(
        _ expression: @autoclosure () throws -> some Any,
        _ expected: E,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            XCTAssertEqual(error as? E, expected, file: file, line: line)
        }
    }

    static func identity(
        source: SourceID = "local",
        resource: ResourceID = "host-1",
        name: MetricName = "system.cpu.utilization"
    ) -> MetricIdentity {
        MetricIdentity(source: source, resource: resource, name: name)
    }

    static func descriptor(
        identity: MetricIdentity? = nil,
        source: SourceID = "local",
        resource: ResourceID = "host-1",
        name: MetricName = "system.cpu.utilization",
        instrument: Instrument = .gauge,
        temporality: Temporality = .unspecified,
        isMonotonic: Bool = false,
        unit: MetricUnit = .percent,
        shape: MetricShape = .scalar,
        semantics: MetricSemantics = .utilization
    ) throws -> MetricDescriptor {
        try MetricDescriptor(
            identity: identity ?? self.identity(source: source, resource: resource, name: name),
            instrument: instrument, temporality: temporality, isMonotonic: isMonotonic,
            unit: unit, shape: shape, semantics: semantics
        )
    }

    static func builtinDescriptors(
        source: SourceID = "local",
        resource: ResourceID = "host-1",
        metrics: [BuiltinMetric] = BuiltinMetrics.all
    ) throws -> [MetricIdentity: MetricDescriptor] {
        Dictionary(uniqueKeysWithValues: try metrics.map {
            let descriptor = try $0.descriptor(source: source, resource: resource)
            return (descriptor.identity, descriptor)
        })
    }

    static func binding(
        _ chart: ChartKind,
        _ metrics: [MetricRef],
        title: DisplayText? = nil
    ) -> ChartBinding {
        ChartBinding(chart: chart, metrics: metrics, title: title)
    }

    static func singleCard(_ metric: BuiltinMetric, chart: ChartKind = .value) -> Card {
        .singleChart(binding(chart, [.local(metric.name)]))
    }

    static func chartCard(
        _ chart: ChartKind,
        _ metrics: [MetricRef],
        title: DisplayText? = nil,
        origin: String? = nil
    ) -> Card {
        .singleChart(binding(chart, metrics, title: title), origin: origin)
    }
}
