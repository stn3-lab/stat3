import Foundation

/// A place that can show charts. Detail panels are part of the popup surface, not a fifth surface.
public enum SurfaceKind: String, CaseIterable, Codable, Sendable {
    case menuBar, popup, edgeStrip, dock
    public var placement: Placement { Placement(rawValue: rawValue) ?? .popup }
}

public struct SurfaceLayout: Hashable, Sendable {
    public var surface: SurfaceKind, cards: [Card]
    /// Per-card menu bar display modes and options, keyed by card id; default options are omitted on disk.
    public var menuBarModes: [String: MenuBarMode], menuBarOptions: [String: MenuBarOptions]

    public init(
        surface: SurfaceKind, cards: [Card] = [],
        menuBarModes: [String: MenuBarMode] = [:], menuBarOptions: [String: MenuBarOptions] = [:]
    ) {
        (self.surface, self.cards, self.menuBarModes, self.menuBarOptions) = (surface, cards, menuBarModes, menuBarOptions)
    }

    public var metrics: [MetricRef] { cards.flatMap(\.layout.metricRefs) }
    public func menuBarMode(for id: UUID) -> MenuBarMode? { menuBarModes[id.uuidString] }
    public mutating func setMenuBarMode(_ mode: MenuBarMode, for id: UUID) { menuBarModes[id.uuidString] = mode }
    public func menuBarOptions(for id: UUID) -> MenuBarOptions? { menuBarOptions[id.uuidString] }
    public mutating func setMenuBarOptions(_ options: MenuBarOptions, for id: UUID) { menuBarOptions[id.uuidString] = options.isDefault ? nil : options }
    public var isValid: Bool { Set(cards.map(\.id)).count == cards.count && cards.allSatisfy { $0.issues(on: surface.placement).isEmpty } }

    private func editingCards(_ transform: (inout [Card]) -> Void) -> SurfaceLayout {
        var copy = self
        transform(&copy.cards)
        return copy
    }

    /// Moves one card so it lands before `to` in the original ordering. `to == cards.count` appends; invalid indices are a no-op.
    public func movingCard(from: Int, to: Int) -> SurfaceLayout {
        guard cards.indices.contains(from), (0...cards.count).contains(to) else { return self }
        return editingCards {
            let card = $0.remove(at: from)
            $0.insert(card, at: min(to > from ? to - 1 : to, $0.count))
        }
    }

    /// Reorders cards to match `ids`. Returns `nil` unless `ids` is an exact permutation of the current card ids.
    public func reordered(by ids: [UUID]) -> SurfaceLayout? {
        let uniqueIDs = Set(ids)
        guard ids.count == cards.count, uniqueIDs.count == ids.count, uniqueIDs == Set(cards.map(\.id)) else { return nil }
        let byID = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return editingCards { $0 = ids.compactMap { byID[$0] } }
    }

    public func removingCard(at index: Int) -> SurfaceLayout {
        guard cards.indices.contains(index) else { return self }
        var copy = self
        let id = copy.cards.remove(at: index).id.uuidString
        copy.menuBarModes.removeValue(forKey: id)
        copy.menuBarOptions.removeValue(forKey: id)
        return copy
    }

    public func addingCard(_ card: Card) -> SurfaceLayout { editingCards { $0.append(card) } }

    public func insertingCard(_ card: Card, at index: Int) -> SurfaceLayout {
        editingCards { $0.insert(card, at: min(max(index, 0), $0.count)) }
    }
}

extension SurfaceLayout: Codable {
    private struct LegacySlot: Codable { let id: UUID, binding: ChartBinding, origin: String? }
    private struct Wire: Codable {
        var surface: SurfaceKind, cards: [Card]?, slots: [LegacySlot]?
        var menuBarModes: [String: MenuBarMode]?, menuBarOptions: [String: MenuBarOptions]?
    }

    public init(from decoder: Decoder) throws {
        let w = try Wire(from: decoder)
        guard let cards = w.cards ?? w.slots?.map({ .singleChart($0.binding, id: $0.id, origin: $0.origin) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "surface layout needs cards or slots"))
        }
        self.init(surface: w.surface, cards: cards, menuBarModes: w.menuBarModes ?? [:], menuBarOptions: w.menuBarOptions ?? [:])
    }

    public func encode(to encoder: Encoder) throws {
        try Wire(
            surface: surface, cards: cards, slots: nil,
            menuBarModes: menuBarModes.isEmpty ? nil : menuBarModes,
            menuBarOptions: menuBarOptions.isEmpty ? nil : menuBarOptions
        ).encode(to: encoder)
    }
}

/// The user's layout. History is in SQLite; this is the small, portable part.
public struct Configuration: Hashable, Sendable, Codable {
    /// 1: single-chart positions (`slots`). 2: cards (`cards`). v1 files still decode on upgrade.
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int, layouts: [SurfaceLayout]
    /// Declaration origins (`source|chart`) already installed, so deleted charts do not reappear.
    public var installedDeclarations: [String]

    public init(
        schemaVersion: Int = Configuration.currentSchemaVersion,
        layouts: [SurfaceLayout], installedDeclarations: [String] = []
    ) {
        (self.schemaVersion, self.layouts, self.installedDeclarations) = (schemaVersion, layouts, installedDeclarations)
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, layouts, installedDeclarations }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        self.init(
            schemaVersion: version == 1 ? Self.currentSchemaVersion : version,
            layouts: try c.decode([SurfaceLayout].self, forKey: .layouts),
            installedDeclarations: try c.decodeIfPresent([String].self, forKey: .installedDeclarations) ?? []
        )
    }

    public func layout(for surface: SurfaceKind) -> SurfaceLayout? { layouts.first { $0.surface == surface } }

    public mutating func setLayout(_ layout: SurfaceLayout) {
        if let index = layouts.firstIndex(where: { $0.surface == layout.surface }) { layouts[index] = layout }
        else { layouts.append(layout) }
    }

    public var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion
            && Set(layouts.map(\.surface)).count == layouts.count
            && layouts.allSatisfy(\.isValid)
    }

    public static var factory: Configuration {
        func card(_ chart: ChartKind, _ metrics: [MetricRef], _ title: LocalizationKey) -> Card {
            .singleChart(ChartBinding(chart: chart, metrics: metrics, title: .localized(title)))
        }
        let m = BuiltinMetrics.self, cpu = m.cpuUtilization.ref()
        return Configuration(layouts: [
            SurfaceLayout(surface: .menuBar, cards: [
                card(.mirroredBars, [
                    m.networkIO.ref(attributes: ["direction": "transmit"]),
                    m.networkIO.ref(attributes: ["direction": "receive"]),
                ], "menu.network"),
                card(.stackedBars, [m.cpuUser.ref(), m.cpuSystem.ref()], "menu.cpu"),
            ]),
            SurfaceLayout(surface: .popup, cards: [
                BuiltinCards.gpu(), BuiltinCards.cpu(), BuiltinCards.power(), BuiltinCards.temperature(),
            ]),
            SurfaceLayout(surface: .edgeStrip, cards: [
                card(.ringGroup, [cpu, m.memoryPressure.ref(), m.gpuUtilization.ref(), m.cpuTemperature.ref()], "edge.rings"),
            ]),
            SurfaceLayout(surface: .dock, cards: [card(.value, [cpu], "dock.cpu")]),
        ])
    }
}

/// A finished built-in card the popup's Add menu can place; each `card()` gets a fresh id.
public struct CardPreset: Hashable, Sendable, Identifiable {
    public let id: String, title: DisplayText, layout: CardNode, height: CGFloat?

    public init(id: String, title: DisplayText, layout: CardNode, height: CGFloat? = nil) {
        (self.id, self.title, self.layout, self.height) = (id, title, layout, height)
    }

    public func card() -> Card { Card(title: title, layout: layout, height: height) }
    public func isAvailable(on surface: SurfaceKind) -> Bool { card().isPlaceable(on: surface.placement) }
}

/// The seven migrated built-ins, matching the factory layout trees.
public enum CardLibrary {
    public static let presets: [CardPreset] = [
        ("cpu.card", BuiltinCards.cpu()), ("gpu.card", BuiltinCards.gpu()), ("power.card", BuiltinCards.power()),
        ("memory.card", BuiltinCards.memory()), ("disk.card", BuiltinCards.disk()),
        ("network.card", BuiltinCards.network()), ("temperature.card", BuiltinCards.temperature()),
    ].map { id, card in CardPreset(id: id, title: card.title ?? .literal(id), layout: card.layout, height: card.height) }

    public static func presets(for surface: SurfaceKind) -> [CardPreset] { presets.filter { $0.isAvailable(on: surface) } }
}

/// Moving a card between surfaces. Cards are surface-neutral; only the destination surface changes.
public enum SurfaceTransfer {
    public static func destinations(for card: Card) -> [SurfaceKind] {
        [.menuBar, .edgeStrip].filter { card.isPlaceable(on: $0.placement) }
    }

    public static func moving(
        slot id: UUID, from source: SurfaceLayout, to destination: SurfaceLayout
    ) -> (source: SurfaceLayout, destination: SurfaceLayout)? {
        guard source.surface != destination.surface,
              let index = source.cards.firstIndex(where: { $0.id == id }),
              !destination.cards.contains(where: { $0.id == id }),
              destinations(for: source.cards[index]).contains(destination.surface) else { return nil }
        return (source.removingCard(at: index), destination.addingCard(source.cards[index]))
    }
}

// MARK: - Built-in Cards

/// Built-in popup cards expressed as layout trees.
public enum BuiltinCards {
    /// Measured popup card heights, in points. Each built-in card carries its own, so a
    /// composed or renamed card can never inherit one by accident.
    public enum Height {
        public static let cpu: CGFloat = 120, gpu: CGFloat = 105, power: CGFloat = 76
        public static let memory: CGFloat = 112, disk: CGFloat = 84, network: CGFloat = 100, temperature: CGFloat = 88
    }

    private typealias M = BuiltinMetrics

    public static func gpu(id: UUID = UUID(), origin: String? = nil) -> Card {
        card("popup.gpu", layout: .column([
            .row([ring(M.gpuUtilization, "metric.gpu.short"), ring(M.gpuMemoryUtilization, "metric.gpu.memory.short"), ring(M.gpuFrequency, "metric.gpu.frequency.short", value: .gigahertz)]),
            .reading(M.powerComponents.ref(attributes: ["component": "ane"]), label: .localized("panel.ane.short")),
        ]), height: Height.gpu, id: id, origin: origin)
    }
    public static func cpu(id: UUID = UUID(), origin: String? = nil) -> Card {
        let user = M.cpuUser.ref(), system = M.cpuSystem.ref()
        return card("popup.cpu", layout: .column([
            .header(HeaderLeaf(title: .localized("popup.cpu"), readings: [HeaderReading(metric: M.cpuFrequency.ref()), HeaderReading(metric: M.cpuTemperature.ref(), value: .degrees)], primary: M.cpuUtilization.ref())),
            .chart(ChartBinding(chart: .stackedBars, metrics: [user, system])),
            .legendRow([user, system]),
        ]), height: Height.cpu, id: id, origin: origin)
    }
    public static func power(id: UUID = UUID(), origin: String? = nil) -> Card {
        card("popup.power", layout: .column([
            .header(HeaderLeaf(title: .localized("popup.power.total"), readings: [HeaderReading(metric: M.powerTotal.ref())], kind: .total)),
            .composition(M.powerComponents.ref()),
            // Drawn only on machines with a battery, otherwise has no height and keeps the 76pt block.
            .battery,
        ]), height: Height.power, id: id, origin: origin)
    }
    public static func memory(id: UUID = UUID(), origin: String? = nil) -> Card {
        card("popup.memory", layout: .row([
            ring(M.memoryPressure, "metric.memory.pressure.short", size: .large),
            ring(M.memoryUtilization, "metric.memory.title", size: .large, composition: RingComposition(metric: M.memoryComposition.ref(), denominator: M.memoryLimit.ref())),
        ]), height: Height.memory, id: id, origin: origin)
    }
    public static func disk(
        utilization: MetricRef = .local(BuiltinMetrics.diskVolumeUtilization.name), available: MetricRef = .local(BuiltinMetrics.diskVolumeAvailable.name),
        activity: [MetricRef] = [.local(BuiltinMetrics.diskIO.name, attributes: ["direction": "read"]), .local(BuiltinMetrics.diskIO.name, attributes: ["direction": "write"])],
        id: UUID = UUID(), origin: String? = nil
    ) -> Card {
        card("popup.disk", layout: .volumeList(VolumeListLeaf(utilization: utilization, available: available, activity: activity)), height: Height.disk, id: id, origin: origin)
    }
    public static func network(
        transmit: MetricRef = .local(BuiltinMetrics.networkIO.name, attributes: ["direction": "transmit"]),
        receive: MetricRef = .local(BuiltinMetrics.networkIO.name, attributes: ["direction": "receive"]),
        id: UUID = UUID(), origin: String? = nil
    ) -> Card {
        card("popup.network", layout: .bandwidth(BandwidthLeaf(transmit: transmit, receive: receive)), height: Height.network, id: id, origin: origin)
    }
    public static func temperature(id: UUID = UUID(), origin: String? = nil) -> Card {
        card("popup.temperature", layout: .row([
            ring(M.cpuTemperature, "popup.temperature.cpu", value: .degrees, labelBelow: false, detail: M.cpuFrequency),
            ring(M.gpuTemperature, "popup.temperature.gpu", value: .degrees, labelBelow: false, detail: M.gpuFrequency),
            ring(M.fanUtilization, "popup.temperature.fans", attributes: ["fan": "0"], value: .fraction, labelBelow: false),
        ]), height: Height.temperature, id: id, origin: origin)
    }

    private static func card(_ title: LocalizationKey, layout: CardNode, height: CGFloat, id: UUID, origin: String?) -> Card {
        Card(id: id, title: .localized(title), layout: layout, origin: origin, height: height)
    }

    private static func ring(
        _ metric: BuiltinMetric, _ label: LocalizationKey, attributes: MetricAttributes? = nil,
        size: RingLeaf.Size = .small, value: RingLeaf.Value = .metric, labelBelow: Bool = true,
        detail: BuiltinMetric? = nil, composition: RingComposition? = nil
    ) -> CardNode {
        .ring(RingLeaf(
            metric: metric.ref(attributes: attributes), label: .localized(label), size: size,
            value: value, labelBelow: labelBelow, detail: detail.map { RingDetail(metric: $0.ref()) }, composition: composition
        ))
    }
}
