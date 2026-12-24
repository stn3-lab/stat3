import Foundation

/// Priority of a menu bar cell when the item runs out of room (first cell P0, second P1, rest P2).
public enum MenuBarPriority: Int, Sendable, Comparable, CaseIterable, Codable {
    case p0 = 0, p1, p2, p3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    /// P0 is the floor: it may be squeezed, never dropped.
    public var canHide: Bool { self != .p0 }

    public static func at(position: Int) -> MenuBarPriority { position <= 0 ? .p0 : position == 1 ? .p1 : .p2 }
}

/// Presentation ladder: as the item runs out of room a cell gets smaller before disappearing.
public enum MenuBarPresentation: Int, Sendable, CaseIterable, Comparable, Codable {
    case full = 0, compact, abbreviated, iconOnly, hidden

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var isVisible: Bool { self != .hidden }
}

/// Which presentation each menu bar cell gets in the width the system leaves us.
public enum MenuBarBudget {
    /// Extra room required before a degraded cell may climb back one step (prevents oscillation).
    public static let hysteresis: Double = 40

    public struct Cell: Sendable, Hashable {
        public let id: UUID, priority: MenuBarPriority
        /// Width measured by the renderer for each step. Missing steps fall back to `.full`.
        public let widths: [MenuBarPresentation: Double]

        public init(id: UUID, priority: MenuBarPriority, widths: [MenuBarPresentation: Double]) {
            (self.id, self.priority, self.widths) = (id, priority, widths)
        }

        public func width(at presentation: MenuBarPresentation) -> Double {
            presentation == .hidden ? 0 : (widths[presentation] ?? widths[.full] ?? 0)
        }
    }

    /// Width of the item at one plan, including the gaps between visible cells.
    public static func totalWidth(_ cells: [Cell], at plan: [UUID: MenuBarPresentation], gap: Double) -> Double {
        let visible = cells.filter { (plan[$0.id] ?? .full).isVisible }
        guard !visible.isEmpty else { return 0 }
        return visible.reduce(0) { $0 + $1.width(at: plan[$1.id] ?? .full) }
            + max(0, gap) * Double(visible.count - 1)
    }

    /// Returns the step every cell should use. `available == nil` keeps every cell `.full`.
    public static func plan(_ cells: [Cell], gap: Double, available: Double?) -> [UUID: MenuBarPresentation] {
        func makePlan(_ step: (Cell) -> MenuBarPresentation) -> [UUID: MenuBarPresentation] {
            Dictionary(cells.map { ($0.id, step($0)) }, uniquingKeysWith: { first, _ in first })
        }
        guard let available, !cells.isEmpty else { return makePlan { _ in .full } }
        if available <= 0 { return makePlan { $0.priority.canHide ? .hidden : .iconOnly } }

        var plan = makePlan { _ in .full }
        while totalWidth(cells, at: plan, gap: gap) > available {
            guard let victim = cells.compactMap({ cell -> (id: UUID, priority: MenuBarPriority, width: Double, next: MenuBarPresentation)? in
                let current = plan[cell.id] ?? .full
                return nextStep(cell, from: current).map { (cell.id, cell.priority, cell.width(at: current), $0) }
            }).max(by: { $0.priority != $1.priority ? $0.priority < $1.priority : $0.width < $1.width }) else { break }
            plan[victim.id] = victim.next
        }
        return plan
    }

    /// The next step that actually saves width, or `nil` when nothing narrower exists.
    static func nextStep(_ cell: Cell, from current: MenuBarPresentation) -> MenuBarPresentation? {
        let floor: MenuBarPresentation = cell.priority.canHide ? .hidden : .iconOnly
        guard current < floor else { return nil }
        return MenuBarPresentation.allCases.first {
            $0 > current && $0 <= floor && cell.width(at: $0) < cell.width(at: current) - 0.01
        }
    }

    /// A degraded cell may climb back one step only once the item has real extra room.
    public static func canUpgrade(
        _ cells: [Cell], current: [UUID: MenuBarPresentation], available: Double, gap: Double = 0
    ) -> Bool {
        plan(cells, gap: gap, available: available) != current
            && available - totalWidth(cells, at: current, gap: gap) >= hysteresis
    }
}

/// Applies 300ms debounce plus 40pt hysteresis to menu bar width plans.
public struct MenuBarStabilizer: Sendable {
    public static let debounce: TimeInterval = 0.3

    public private(set) var applied: [UUID: MenuBarPresentation] = [:]
    private var pending: (plan: [UUID: MenuBarPresentation], since: TimeInterval)?

    public init() {}

    public mutating func reset() { (applied, pending) = ([:], nil) }

    /// Feeds in the step wanted right now and returns the step that should be drawn.
    public mutating func settle(
        wanted: [UUID: MenuBarPresentation], cells: [MenuBarBudget.Cell],
        available: Double, now: TimeInterval, gap: Double = 0,
        debounce: TimeInterval = MenuBarStabilizer.debounce
    ) -> [UUID: MenuBarPresentation] {
        // Adopt the first frame immediately so the user does not see a blank item first.
        if applied.isEmpty, !wanted.isEmpty {
            (applied, pending) = (wanted, nil)
            return applied
        }
        let isUpgrade = cells.contains { (wanted[$0.id] ?? .full) < (applied[$0.id] ?? .full) }
        if wanted == applied || (isUpgrade && !MenuBarBudget.canUpgrade(cells, current: applied, available: available, gap: gap)) {
            pending = nil
        } else if let pending, pending.plan == wanted, now - pending.since >= debounce {
            (applied, self.pending) = (wanted, nil)
        } else if pending?.plan != wanted {
            pending = (wanted, now)
        }
        return applied
    }

    public func presentation(_ id: UUID) -> MenuBarPresentation { applied[id] ?? .full }
}

/// Keeps a cell's slot at its widest recent reading for `hold` seconds to prevent jitter.
public struct MenuBarWidthReserve: Sendable {
    /// How long a wider reading may hold the slot before a narrower one reclaims it.
    public static let hold: TimeInterval = 10
    /// Hard cap so 24/7 layout or external-metric churn never leaks reserve entries.
    public static let maximumEntries = 256

    private struct Entry: Sendable { var width: Double, since: TimeInterval, lastUsed: TimeInterval }

    private var entries: [String: Entry] = [:]

    public init() {}
    public var count: Int { entries.count }

    /// Records one frame's measured width and returns the width to lay the cell out at.
    public mutating func reserve(key: String, measured: Double, now: TimeInterval) -> Double {
        let updated = if let entry = entries[key], measured < entry.width, now - entry.since < Self.hold {
            Entry(width: entry.width, since: entry.since, lastUsed: now)
        } else {
            Entry(width: measured, since: now, lastUsed: now)
        }
        entries[key] = updated
        if entries.count > Self.maximumEntries { prune(keeping: key, now: now) }
        return updated.width
    }

    private mutating func prune(keeping activeKey: String, now: TimeInterval) {
        entries = entries.filter { $0.key == activeKey || now - $0.value.lastUsed < Self.hold }
        guard entries.count > Self.maximumEntries else { return }
        let victims = entries.filter { $0.key != activeKey }
            .sorted { $0.value.lastUsed != $1.value.lastUsed ? $0.value.lastUsed < $1.value.lastUsed : $0.key < $1.key }
            .prefix(entries.count - Self.maximumEntries)
        for victim in victims { entries.removeValue(forKey: victim.key) }
    }

    /// The width this key is currently laid out at, or `nil` before its first frame.
    public func width(for key: String) -> Double? { entries[key]?.width }
}
