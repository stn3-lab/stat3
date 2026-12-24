import Foundation

public enum Instrument: String, CaseIterable, Codable, Sendable { case gauge, sum, histogram }
public enum Temporality: String, CaseIterable, Codable, Sendable { case cumulative, delta, unspecified }

public enum MetricShape: String, CaseIterable, Codable, Sendable {
    case scalar, multiSeries, distribution

    func effective(hasAttributes: Bool, aggregation: Aggregation) -> MetricShape {
        self == .multiSeries && (hasAttributes || aggregation != .single) ? .scalar : self
    }
}

public enum MetricSemantics: String, CaseIterable, Codable, Sendable {
    case utilization, memory, rate, temperature, power, frequency, count, duration, ratio, pressure, state, load, other
}

/// Source + resource + metric name. Point attributes belong to `SeriesKey`, not here.
public struct MetricIdentity: Hashable, Sendable, Codable {
    public let source: SourceID, resource: ResourceID, name: MetricName
    public init(source: SourceID, resource: ResourceID, name: MetricName) {
        (self.source, self.resource, self.name) = (source, resource, name)
    }
    public var isValid: Bool { source.isValid && resource.isValid && name.isValid }
}

/// Shared OpenTelemetry specification fields and invariants for `MetricDescriptor` and `MetricTemplate`.
public struct MetricSpec: Hashable, Sendable, Codable {
    enum IDKey: String, CodingKey { case identity, name }
    public let instrument: Instrument, temporality: Temporality, isMonotonic: Bool
    public let unit: MetricUnit, shape: MetricShape, semantics: MetricSemantics

    func validated() throws -> MetricSpec {
        if (instrument == .histogram) != (shape == .distribution) {
            throw instrument == .histogram ? MetricDescriptorError.histogramRequiresDistribution : .distributionRequiresHistogram
        }
        if isMonotonic && instrument != .sum { throw MetricDescriptorError.onlySumsCanBeMonotonic }
        if instrument == .sum && temporality == .unspecified { throw MetricDescriptorError.sumRequiresTemporality }
        if instrument == .gauge && temporality != .unspecified { throw MetricDescriptorError.gaugeHasNoTemporality }
        if instrument == .sum && isMonotonic && !unit.ucum.hasSuffix("/s") { throw MetricDescriptorError.rateRequiresPerSecondUnit }
        return self
    }

    static func validated(
        instrument: Instrument, temporality: Temporality, isMonotonic: Bool,
        unit: MetricUnit, shape: MetricShape, semantics: MetricSemantics
    ) throws -> MetricSpec {
        try MetricSpec(instrument: instrument, temporality: temporality, isMonotonic: isMonotonic, unit: unit, shape: shape, semantics: semantics).validated()
    }

    static func decode<ID: Decodable, Result>(
        from decoder: Decoder, key: IDKey, isValid: (ID) -> Bool, build: (ID, MetricSpec) -> Result
    ) throws -> Result {
        let id = try decoder.container(keyedBy: IDKey.self).decode(ID.self, forKey: key)
        do {
            guard isValid(id) else { throw MetricDescriptorError.invalidIdentity }
            return build(id, try MetricSpec(from: decoder).validated())
        } catch let error as MetricDescriptorError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: error.description))
        }
    }

    func encode<ID: Encodable>(id: ID, forKey key: IDKey, to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: IDKey.self)
        try container.encode(id, forKey: key)
        try encode(to: encoder)
    }
}

/// The OpenTelemetry core of a metric, with no display policy attached.
@dynamicMemberLookup
public struct MetricDescriptor: Hashable, Sendable, Codable {
    public let identity: MetricIdentity
    fileprivate let spec: MetricSpec

    public subscript<T>(dynamicMember keyPath: KeyPath<MetricSpec, T>) -> T { spec[keyPath: keyPath] }
    /// A monotonic sum is stored as its per-second rate in `unit` (`By/s`); non-monotonic sums store levels.
    public var storesRate: Bool { spec.instrument == .sum && spec.isMonotonic }

    fileprivate init(_ identity: MetricIdentity, _ spec: MetricSpec) { (self.identity, self.spec) = (identity, spec) }

    public init(
        identity: MetricIdentity, instrument: Instrument, temporality: Temporality = .unspecified,
        isMonotonic: Bool = false, unit: MetricUnit, shape: MetricShape, semantics: MetricSemantics
    ) throws {
        guard identity.isValid else { throw MetricDescriptorError.invalidIdentity }
        self.init(identity, try MetricSpec.validated(
            instrument: instrument, temporality: temporality, isMonotonic: isMonotonic,
            unit: unit, shape: shape, semantics: semantics
        ))
    }

    public func withShape(_ shape: MetricShape) -> MetricDescriptor? {
        (try? MetricSpec.validated(
            instrument: spec.instrument, temporality: spec.temporality, isMonotonic: spec.isMonotonic,
            unit: spec.unit, shape: shape, semantics: spec.semantics
        )).map { MetricDescriptor(identity, $0) }
    }

    public init(from decoder: Decoder) throws { self = try MetricSpec.decode(from: decoder, key: .identity, isValid: \.isValid, build: Self.init) }
    public func encode(to encoder: Encoder) throws { try spec.encode(id: identity, forKey: .identity, to: encoder) }
}

/// An identity-free metric definition used by built-in collectors.
@dynamicMemberLookup
public struct MetricTemplate: Hashable, Sendable, Codable {
    public let name: MetricName
    fileprivate let spec: MetricSpec

    public subscript<T>(dynamicMember keyPath: KeyPath<MetricSpec, T>) -> T { spec[keyPath: keyPath] }

    fileprivate init(_ name: MetricName, _ spec: MetricSpec) { (self.name, self.spec) = (name, spec) }

    public init(
        name: MetricName, instrument: Instrument, temporality: Temporality = .unspecified,
        isMonotonic: Bool = false, unit: MetricUnit, shape: MetricShape, semantics: MetricSemantics
    ) throws {
        guard name.isValid else { throw MetricDescriptorError.invalidIdentity }
        self.init(name, try MetricSpec.validated(
            instrument: instrument, temporality: temporality, isMonotonic: isMonotonic,
            unit: unit, shape: shape, semantics: semantics
        ))
    }

    init(uncheckedGauge name: MetricName, unit: MetricUnit, shape: MetricShape, semantics: MetricSemantics) {
        precondition(name.isValid && shape != .distribution, "invalid built-in gauge template for \(name.rawValue)")
        self.init(name, MetricSpec(instrument: .gauge, temporality: .unspecified, isMonotonic: false, unit: unit, shape: shape, semantics: semantics))
    }

    public func descriptor(source: SourceID, resource: ResourceID) throws -> MetricDescriptor {
        let identity = MetricIdentity(source: source, resource: resource, name: name)
        guard identity.isValid else { throw MetricDescriptorError.invalidIdentity }
        return MetricDescriptor(identity, spec)
    }

    public init(from decoder: Decoder) throws { self = try MetricSpec.decode(from: decoder, key: .name, isValid: \.isValid, build: Self.init) }
    public func encode(to encoder: Encoder) throws { try spec.encode(id: name, forKey: .name, to: encoder) }
}

public enum MetricDescriptorError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidIdentity, histogramRequiresDistribution, distributionRequiresHistogram
    case onlySumsCanBeMonotonic, sumRequiresTemporality, gaugeHasNoTemporality, rateRequiresPerSecondUnit

    public var description: String {
        switch self {
        case .invalidIdentity: "metric identity needs a valid source, resource and name"
        case .histogramRequiresDistribution: "a histogram must have distribution shape"
        case .distributionRequiresHistogram: "only a histogram can have distribution shape"
        case .onlySumsCanBeMonotonic: "only sums can be monotonic"
        case .sumRequiresTemporality: "a sum must declare cumulative or delta temporality"
        case .gaugeHasNoTemporality: "a gauge has no aggregation temporality"
        case .rateRequiresPerSecondUnit: "a monotonic sum is stored as a rate and needs a per-second unit"
        }
    }
}

// MARK: - Chart Bindings & Capabilities

/// Which resource inside a source a metric reference points at.
public enum ResourceSelector: Hashable, Sendable, Codable {
    case thisHost
    case id(ResourceID)
    case all

    private enum CodingKeys: String, CodingKey { case id }

    public init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            if value == "thisHost" { self = .thisHost }
            else if value == "all" { self = .all }
            else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown resource selector: \(value)")) }
            return
        }
        self = .id(try decoder.container(keyedBy: CodingKeys.self).decode(ResourceID.self, forKey: .id))
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .thisHost, .all:
            var c = encoder.singleValueContainer()
            try c.encode(self == .thisHost ? "thisHost" : "all")
        case .id(let resource):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(resource, forKey: .id)
        }
    }
}

/// How multiple series selected by a reference are combined before a chart sees them.
public enum Aggregation: String, CaseIterable, Codable, Sendable {
    case single, sum, average, maximum, minimum
}

/// A reference to the data a chart shows.
public struct MetricRef: Hashable, Sendable, Codable {
    public let source: SourceID, resource: ResourceSelector, name: MetricName
    public let attributes: MetricAttributes?, aggregation: Aggregation

    public init(
        source: SourceID, resource: ResourceSelector, name: MetricName,
        attributes: MetricAttributes? = nil, aggregation: Aggregation = .single
    ) {
        (self.source, self.resource, self.name, self.attributes, self.aggregation) =
            (source, resource, name, attributes, aggregation)
    }

    public var isValid: Bool {
        guard source.isValid, name.isValid else { return false }
        if case .id(let resource) = resource { return resource.isValid }
        return true
    }

    public static func local(
        _ name: MetricName, attributes: MetricAttributes? = nil, aggregation: Aggregation = .single
    ) -> MetricRef {
        MetricRef(source: "local", resource: .thisHost, name: name, attributes: attributes, aggregation: aggregation)
    }
}

public enum ChartKind: String, CaseIterable, Codable, Sendable {
    case value, ring, ringGroup, sparkline, line, bars, stackedBars, mirroredBars, detailCard
}

public enum Placement: String, CaseIterable, Codable, Sendable {
    case menuBar, popup, panel, edgeStrip, dock
}

/// What a chart kind can accept. Validation happens before rendering, so a misconfigured binding is
/// a typed issue rather than a blank chart.
public struct ChartCapability: Hashable, Sendable {
    public let kind: ChartKind, arity: ClosedRange<Int>
    public let shapes: Set<MetricShape>, placements: Set<Placement>, requiresHistory: Bool

    public init(
        kind: ChartKind, arity: ClosedRange<Int>, shapes: Set<MetricShape>,
        placements: Set<Placement>, requiresHistory: Bool
    ) {
        (self.kind, self.arity, self.shapes, self.placements, self.requiresHistory) =
            (kind, arity, shapes, placements, requiresHistory)
    }
}

public enum ChartRegistry {
    private static let allPlacements = Set(Placement.allCases)
    private static let barPlacements: Set<Placement> = [.menuBar, .popup, .panel]

    private static func capability(
        _ kind: ChartKind, _ arity: ClosedRange<Int>,
        shapes: Set<MetricShape> = [.scalar], placements: Set<Placement> = allPlacements, history: Bool = false
    ) -> ChartCapability {
        ChartCapability(kind: kind, arity: arity, shapes: shapes, placements: placements, requiresHistory: history)
    }

    public static func capability(for kind: ChartKind) -> ChartCapability {
        switch kind {
        case .value, .ring: capability(kind, 1...1)
        case .ringGroup:    capability(kind, 1...8, placements: [.popup, .panel, .edgeStrip, .dock])
        case .sparkline:    capability(kind, 1...1, placements: barPlacements, history: true)
        case .line:         capability(kind, 1...8, shapes: [.scalar, .multiSeries], placements: [.popup, .panel], history: true)
        case .bars:         capability(kind, 1...1, placements: barPlacements, history: true)
        case .stackedBars:  capability(kind, 2...8, placements: barPlacements, history: true)
        case .mirroredBars: capability(kind, 2...2, placements: barPlacements, history: true)
        case .detailCard:   capability(kind, 1...8, shapes: [.scalar, .multiSeries], placements: [.popup, .panel])
        }
    }

    /// The chart kinds a metric can be drawn with on a surface.
    public static func matching(shape: MetricShape, on placement: Placement, history: Bool = true) -> [ChartKind] {
        ChartKind.allCases.filter { kind in
            let cap = capability(for: kind)
            return cap.placements.contains(placement) && cap.shapes.contains(shape) && (!cap.requiresHistory || history)
        }
    }

    public static func matching(descriptor: MetricDescriptor, on placement: Placement, history: Bool = true) -> [ChartKind] {
        matching(shape: descriptor.shape, on: placement, history: history)
    }
}

public struct ChartBinding: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID, chart: ChartKind, metrics: [MetricRef], title: DisplayText?

    public init(id: UUID = UUID(), chart: ChartKind, metrics: [MetricRef], title: DisplayText? = nil) {
        (self.id, self.chart, self.metrics, self.title) = (id, chart, metrics, title)
    }
}
