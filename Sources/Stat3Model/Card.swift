import Foundation

/// A card is the unit of composition and placement on a surface.
public struct Card: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID
    public var title: DisplayText?, layout: CardNode, subCard: String?, origin: String?, height: CGFloat?

    public init(
        id: UUID = UUID(), title: DisplayText? = nil, layout: CardNode,
        subCard: String? = nil, origin: String? = nil, height: CGFloat? = nil
    ) {
        (self.id, self.title, self.layout, self.subCard, self.origin, self.height) =
            (id, title, layout, subCard, origin, height)
    }

    public static func singleChart(_ binding: ChartBinding, id: UUID = UUID(), origin: String? = nil) -> Card {
        Card(id: id, title: binding.title, layout: .chart(binding, subCard: nil), origin: origin)
    }

    public var charts: [ChartBinding] { layout.charts }

    public var primaryChart: ChartBinding? {
        if let chart = charts.first { return chart }
        if case .ring(let leaf)? = layout.leaves.first(where: \.isRing) {
            return ChartBinding(chart: .ring, metrics: [leaf.metric], title: leaf.label)
        }
        return layout.metricRefs.first.map { ChartBinding(chart: .value, metrics: [$0], title: title) }
    }

    public var placements: Set<Placement> {
        var allowed = layout.placements
        if !layout.isSingleChart { allowed.formIntersection([.popup, .panel]) }
        if namesSubCard { allowed.formIntersection([.popup]) }
        return allowed
    }

    public func isPlaceable(on placement: Placement) -> Bool { placements.contains(placement) }
    public var namesSubCard: Bool { subCard != nil || layout.namesSubCard }

    public static let maxHeight: CGFloat = 10_000

    public func issues(on placement: Placement) -> [CardIssue] {
        var issues: [CardIssue] = []
        if let height, !(height.isFinite && height > 0 && height <= Self.maxHeight) {
            issues.append(.invalidHeight)
        }
        let layoutIssues = layout.issues(path: "layout", placement: placement)
        issues.append(contentsOf: layoutIssues)
        guard !layoutIssues.contains(where: \.isMaxDepthExceeded) else { return issues }
        if layout.leaves.isEmpty, !issues.contains(.emptyLayout) { issues.append(.emptyLayout) }
        if namesSubCard, placement != .popup {
            issues.append(.subCardNeedsPopup)
        } else if !placements.contains(placement) {
            issues.append(.unsupportedPlacement(path: "layout", chart: primaryChart?.chart ?? .value, placement: placement))
        }
        return issues
    }
}

/// One node of a card's layout tree.
public indirect enum CardNode: Hashable, Sendable {
    case row([CardNode], weights: [Double]? = nil)
    case column([CardNode], weights: [Double]? = nil)
    case grid(columns: Int, [CardNode])
    case chart(ChartBinding, subCard: String? = nil)
    case ring(RingLeaf)
    case reading(MetricRef, label: DisplayText? = nil)
    case composition(MetricRef)
    case battery
    case header(HeaderLeaf)
    case legendRow([MetricRef])
    case volumeList(VolumeListLeaf)
    case bandwidth(BandwidthLeaf)
}

/// The third line of a ring: another reading, printed the ring's way.
public struct RingDetail: Hashable, Sendable, Codable {
    public enum Style: String, CaseIterable, Codable, Sendable { case gigahertz }
    public var metric: MetricRef
    @Defaulted public var style: Style
    public init(metric: MetricRef, style: Style = .gigahertz) { (self.metric, self.style) = (metric, style) }
}

/// One ring of a measured ring row.
public struct RingLeaf: Hashable, Sendable, Codable {
    public enum Size: String, CaseIterable, Codable, Sendable { case small, large }
    public enum Value: String, CaseIterable, Codable, Sendable { case metric, gigahertz, degrees, fraction }

    public var metric: MetricRef, label: DisplayText?
    @Defaulted public var size: Size
    @Defaulted public var value: Value
    @DefaultTrue public var labelBelow: Bool
    public var detail: RingDetail?, composition: RingComposition?

    private enum CodingKeys: String, CodingKey {
        case metric = "ring", label, size, value, labelBelow, detail, composition
    }

    public init(
        metric: MetricRef, label: DisplayText? = nil, size: Size = .small,
        value: Value = .metric, labelBelow: Bool = true,
        detail: RingDetail? = nil, composition: RingComposition? = nil
    ) {
        (self.metric, self.label, self.size, self.value, self.labelBelow, self.detail, self.composition) =
            (metric, label, size, value, labelBelow, detail, composition)
    }
}

public struct HeaderReading: Hashable, Sendable, Codable {
    public enum Value: String, CaseIterable, Codable, Sendable { case metric, degrees }
    public var metric: MetricRef
    @Defaulted public var value: Value
    public init(metric: MetricRef, value: Value = .metric) { (self.metric, self.value) = (metric, value) }
}

public struct HeaderLeaf: Hashable, Sendable, Codable {
    public enum Kind: String, CaseIterable, Codable, Sendable { case detail, total }
    public var title: DisplayText?, readings: [HeaderReading]
    @Defaulted public var kind: Kind
    public var primary: MetricRef?

    public init(title: DisplayText?, readings: [HeaderReading], kind: Kind = .detail, primary: MetricRef? = nil) {
        (self.title, self.readings, self.kind, self.primary) = (title, readings, kind, primary)
    }
}

public struct RingComposition: Hashable, Sendable, Codable {
    public var metric: MetricRef, denominator: MetricRef
    public init(metric: MetricRef, denominator: MetricRef) { (self.metric, self.denominator) = (metric, denominator) }
}

public struct VolumeListLeaf: Hashable, Sendable, Codable {
    public var utilization: MetricRef, available: MetricRef, activity: [MetricRef]
    public init(utilization: MetricRef, available: MetricRef, activity: [MetricRef]) {
        (self.utilization, self.available, self.activity) = (utilization, available, activity)
    }
}

public struct BandwidthLeaf: Hashable, Sendable, Codable {
    public var transmit: MetricRef, receive: MetricRef
    public init(transmit: MetricRef, receive: MetricRef) { (self.transmit, self.receive) = (transmit, receive) }
}

public enum CardIssue: Hashable, Sendable, CustomStringConvertible {
    case emptyLayout, invalidHeight, subCardNeedsPopup
    case maxDepthExceeded(path: String), gridNeedsColumns(path: String), tooManyGridColumns(path: String)
    case weightsMismatch(path: String), invalidWeight(path: String), invalidMetric(path: String)
    case wrongArity(path: String, expected: ClosedRange<Int>, actual: Int)
    case unsupportedPlacement(path: String, chart: ChartKind, placement: Placement)

    var isMaxDepthExceeded: Bool { if case .maxDepthExceeded = self { true } else { false } }

    public var description: String {
        switch self {
        case .emptyLayout: "a card needs at least one chart"
        case .maxDepthExceeded(let path): "\(path): layout nesting exceeds maximum depth (\(CardNode.maxDepth))"
        case .gridNeedsColumns(let path): "\(path): a grid needs at least one column"
        case .tooManyGridColumns(let path): "\(path): a grid may have at most \(CardNode.maxGridColumns) columns"
        case .weightsMismatch(let path): "\(path): weights must match the number of children"
        case .invalidWeight(let path): "\(path): weights must be finite, positive, and have a finite sum"
        case .invalidHeight: "card height must be finite, positive, and at most \(Int(Card.maxHeight))"
        case .invalidMetric(let path): "\(path): invalid metric reference"
        case .wrongArity(let path, let expected, let actual): "\(path): \(actual) metrics bound where the chart expects \(expected)"
        case .unsupportedPlacement(let path, let chart, let placement): "\(path): \(chart.rawValue) cannot live on \(placement.rawValue)"
        case .subCardNeedsPopup: "a card with a sub-card can only live on the popup"
        }
    }
}

// MARK: - Traversal and validation

public extension CardNode {
    private var containerChildren: [CardNode]? {
        switch self {
        case .row(let children, _), .column(let children, _), .grid(_, let children): children
        default: nil
        }
    }

    var charts: [ChartBinding] {
        if case .chart(let binding, _) = self { return [binding] }
        return containerChildren?.flatMap(\.charts) ?? []
    }

    var namesSubCard: Bool {
        if case .chart(_, let subCard) = self { return subCard != nil }
        return containerChildren?.contains(where: \.namesSubCard) ?? false
    }

    var leaves: [CardNode] { containerChildren?.flatMap(\.leaves) ?? [self] }

    var metricRefs: [MetricRef] {
        if let children = containerChildren { return children.flatMap(\.metricRefs) }
        switch self {
        case .chart(let binding, _): return binding.metrics
        case .ring(let leaf):
            return [leaf.metric]
                + (leaf.detail.map { [$0.metric] } ?? [])
                + (leaf.composition.map { [$0.metric, $0.denominator] } ?? [])
        case .reading(let ref, _), .composition(let ref): return [ref]
        case .legendRow(let refs): return refs
        case .header(let leaf): return (leaf.primary.map { [$0] } ?? []) + leaf.readings.map(\.metric)
        case .volumeList(let leaf): return [leaf.utilization, leaf.available] + leaf.activity
        case .bandwidth(let leaf): return [leaf.transmit, leaf.receive]
        case .battery, .row, .column, .grid: return []
        }
    }

    var placements: Set<Placement> {
        if let children = containerChildren {
            return children.reduce(Set(Placement.allCases)) { $0.intersection($1.placements) }
        }
        switch self {
        case .chart(let binding, _): return ChartRegistry.capability(for: binding.chart).placements
        case .ring: return ChartRegistry.capability(for: .ring).placements
        default: return Set(Placement.allCases)
        }
    }

    var isSingleChart: Bool { if case .chart = self { true } else { isRing } }
    var isRing: Bool { if case .ring = self { true } else { false } }

    static let maxDepth = 16, maxGridColumns = 64

    func issues(path: String, placement: Placement? = nil) -> [CardIssue] { issues(path: path, placement: placement, depth: 0) }

    private func issues(path: String, placement: Placement?, depth: Int) -> [CardIssue] {
        guard depth <= Self.maxDepth else { return [.maxDepthExceeded(path: path)] }
        func childIssues(_ children: [CardNode], leading: [CardIssue] = [], format: (Int) -> String) -> [CardIssue] {
            (children.isEmpty ? [.emptyLayout] : []) + leading
                + children.enumerated().flatMap { $1.issues(path: format($0), placement: placement, depth: depth + 1) }
        }
        switch self {
        case .row(let children, let weights), .column(let children, let weights):
            var weightIssues: [CardIssue] = []
            if let weights {
                if weights.count != children.count { weightIssues.append(.weightsMismatch(path: path)) }
                if weights.contains(where: { !($0.isFinite && $0 > 0) }) || !weights.reduce(0, +).isFinite {
                    weightIssues.append(.invalidWeight(path: path))
                }
            }
            return childIssues(children, leading: weightIssues) { "\(path)[\($0)]" }
        case .grid(let columns, let children):
            let header: [CardIssue] = columns < 1 ? [.gridNeedsColumns(path: path)]
                : columns > Self.maxGridColumns ? [.tooManyGridColumns(path: path)] : []
            return header + childIssues(children) { "\(path).grid[\($0)]" }
        case .chart(let binding, _):
            let arity = (binding.chart == .value && placement == .dock) ? 1...2 : ChartRegistry.capability(for: binding.chart).arity
            return (arity.contains(binding.metrics.count) ? [] : [.wrongArity(path: "\(path).chart", expected: arity, actual: binding.metrics.count)])
                + (binding.metrics.allSatisfy(\.isValid) ? [] : [.invalidMetric(path: path)])
        default:
            return metricRefs.allSatisfy(\.isValid) ? [] : [.invalidMetric(path: path)]
        }
    }
}

// MARK: - Codable

extension CardNode: Codable {
    private enum RingKey: String, CodingKey { case ring }
    private struct Wire: Codable {
        var row: [CardNode]? = nil, column: [CardNode]? = nil, grid: [CardNode]? = nil
        var chart: ChartKind? = nil, metrics: [MetricRef]? = nil, title: DisplayText? = nil, label: DisplayText? = nil, subCard: String? = nil
        var reading: MetricRef? = nil, composition: MetricRef? = nil, legendRow: [MetricRef]? = nil
        var details: String? = nil, header: HeaderLeaf? = nil, volumes: VolumeListLeaf? = nil, bandwidth: BandwidthLeaf? = nil
        var weights: [Double]? = nil, columns: Int? = nil
    }

    public init(from decoder: Decoder) throws {
        if try decoder.container(keyedBy: RingKey.self).contains(.ring) {
            self = .ring(try RingLeaf(from: decoder))
            return
        }
        let w = try Wire(from: decoder)
        func corrupt(_ message: String) -> DecodingError {
            .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: message))
        }
        func required<T>(_ value: T?, _ name: String) throws -> T {
            guard let value else { throw corrupt("missing \(name)") }
            return value
        }
        if let children = w.row { self = .row(children, weights: w.weights) }
        else if let children = w.column { self = .column(children, weights: w.weights) }
        else if let children = w.grid { self = .grid(columns: try required(w.columns, "columns"), children) }
        else if let chart = w.chart { self = .chart(ChartBinding(chart: chart, metrics: try required(w.metrics, "metrics"), title: w.title), subCard: w.subCard) }
        else if let ref = w.reading { self = .reading(ref, label: w.label) }
        else if let refs = w.legendRow { self = .legendRow(refs) }
        else if let ref = w.composition { self = .composition(ref) }
        else if let detail = w.details {
            guard detail == "battery" else { throw corrupt("unsupported details kind: \(detail)") }
            self = .battery
        } else if let leaf = w.header { self = .header(leaf) }
        else if let leaf = w.volumes { self = .volumeList(leaf) }
        else if let leaf = w.bandwidth { self = .bandwidth(leaf) }
        else { throw corrupt("a card node needs one of: row, column, grid, chart, ring, reading, legendRow, composition, details, header, volumes, bandwidth") }
    }

    public func encode(to encoder: Encoder) throws {
        let wire: Wire
        switch self {
        case .ring(let leaf): return try leaf.encode(to: encoder)
        case .row(let children, let weights): wire = Wire(row: children, weights: weights)
        case .column(let children, let weights): wire = Wire(column: children, weights: weights)
        case .grid(let columns, let children): wire = Wire(grid: children, columns: columns)
        case .chart(let binding, let subCard): wire = Wire(chart: binding.chart, metrics: binding.metrics, title: binding.title, subCard: subCard)
        case .reading(let ref, let label): wire = Wire(label: label, reading: ref)
        case .legendRow(let refs): wire = Wire(legendRow: refs)
        case .composition(let ref): wire = Wire(composition: ref)
        case .battery: wire = Wire(details: "battery")
        case .header(let leaf): wire = Wire(header: leaf)
        case .volumeList(let leaf): wire = Wire(volumes: leaf)
        case .bandwidth(let leaf): wire = Wire(bandwidth: leaf)
        }
        try wire.encode(to: encoder)
    }
}
