import CoreFoundation
import Foundation
import IOKit

public struct FrequencySnapshot: Equatable, Sendable {
    public let eCoreMHz, pCoreMHz: Double?
    /// The single CPU frequency shown in the card header: all cores pooled, DOWN/IDLE skipped.
    public let cpuMHz: Double?
    /// GPU's highest active DVFS step, formatted as GHz.
    public let gpuMHz: Double?
}

/// CPU and GPU frequency from IOReport residency counters and the device tree's DVFS tables.
public final class FrequencySampler {
    public typealias Unavailable = IOReportUnavailable
    enum Domain: Hashable, Sendable { case eCPU, pCPU, gpu }
    enum ChannelRole: Equatable, Sendable {
        case cluster(domain: Domain, clusterName: String, priority: Int)
        case perCore(domain: Domain)
    }
    struct ChannelResidency: Equatable, Sendable {
        let subgroup, name: String
        let stateNames: [String]?
        let residencies: [Int64]
    }
    typealias ChannelPair = (domain: Domain, previous: ChannelResidency, current: ChannelResidency)

    struct DVFSTables: Equatable, Sendable {
        let byDomain: [Domain: [[Double]]], byCluster: [String: [[Double]]], byKey: [String: [Double]]

        private static let domainMappings: [(key: String, domain: Domain, clusters: [String])] = [
            ("voltage-states1-sram", .eCPU, ["ECPU", "ECPU0"]), ("voltage-states5-sram", .pCPU, ["PCPU", "PCPU0"]),
            ("voltage-states13-sram", .pCPU, ["PCPU1"]), ("voltage-states9-sram", .gpu, ["GPUPH"]), ("voltage-states14-sram", .gpu, ["GPUPH"]),
        ]
        private static let knownKeyDomains = Dictionary(uniqueKeysWithValues: domainMappings.map { ($0.key, $0.domain) })

        static func parse(pmgrProperties: [String: Data]) -> DVFSTables {
            var byKey: [String: [Double]] = [:], byDomain: [Domain: [[Double]]] = [:], byCluster: [String: [[Double]]] = [:]
            for (key, data) in pmgrProperties where key.hasPrefix("voltage-states") && key.hasSuffix("-sram") {
                if let frequencies = parseTable(data) { byKey[key] = frequencies }
            }
            for (key, domain, clusters) in domainMappings {
                guard let table = byKey[key] else { continue }
                byDomain[domain, default: []].append(table)
                for cluster in clusters { byCluster[cluster, default: []].append(table) }
            }
            return DVFSTables(byDomain: byDomain, byCluster: byCluster, byKey: byKey)
        }

        /// Parses a `voltage-states*-sram` blob into strictly positive MHz values.
        static func parseTable(_ data: Data) -> [Double]? {
            let wordCount = data.count / 4
            guard wordCount >= 2 else { return nil }
            let rawFrequencies = data.withUnsafeBytes { buffer in
                stride(from: 0, to: wordCount - 1, by: 2).map { Double(buffer.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
            }
            guard let peak = rawFrequencies.max(), peak.isFinite, peak > 0 else { return nil }
            let divisor: Double = peak > 1e8 ? 1e6 : 1e3
            let frequencies = rawFrequencies.map { $0 / divisor }.filter { $0.isFinite && $0 > 0 }
            return frequencies.isEmpty ? nil : frequencies
        }

        /// Resolves the DVFS frequency table for a channel without colliding across domains.
        func frequencies(for channelName: String, domain: Domain, activeStateCount: Int) -> [Double]? {
            guard activeStateCount > 0 else { return nil }
            let normalized = IOReportLibrary.stripDiePrefix(channelName)
            let match: ([[Double]]?) -> [Double]? = { $0?.first { $0.count == activeStateCount } }
            if let exact = match(byCluster[normalized]) { return exact }
            if let cluster = matchingClusterPrefix(for: normalized, domain: domain), let specific = match(byCluster[cluster]) { return specific }
            if let domainTables = byDomain[domain], !domainTables.isEmpty { return match(domainTables) }
            // Fallback for future SoCs that renumber `voltage-statesN-sram`: refuse ambiguous matches.
            let candidates = byKey.compactMap { key, freqs -> [Double]? in
                (Self.knownKeyDomains[key] ?? domain) == domain && freqs.count == activeStateCount ? freqs : nil
            }
            guard let first = candidates.first, candidates.allSatisfy({ $0 == first }) else { return nil }
            return first
        }

        private func matchingClusterPrefix(for normalized: String, domain: Domain) -> String? {
            guard let prefix = domain == .eCPU ? "ECPU" : domain == .pCPU ? "PCPU" : nil,
                  normalized.hasPrefix(prefix) else { return nil }
            // Per-core names on multi-cluster chips embed the cluster digit first (e.g. PCPU100 -> PCPU1).
            let suffix = normalized.dropFirst(prefix.count)
            guard suffix.count >= 2, let clusterDigit = suffix.first else { return nil }
            return "\(prefix)\(clusterDigit)"
        }
    }

    private static let inactiveExact: Set<String> = ["", "IDLE", "DOWN", "OFF", "NON_IDLE"]
    private static let inactiveTokens = ["IDLE", "OFF", "DOWN"]

    private struct ChannelCacheKey: Hashable { let subgroup, name: String, stateCount: Int }

    private let channelName: IOReportLibrary.ChannelStringFn, channelSubGroup: IOReportLibrary.ChannelStringFn?
    private let stateCount: IOReportLibrary.StateCountFn, stateName: IOReportLibrary.StateNameFn?
    private let stateResidency: IOReportLibrary.IndexedInt64Fn
    private let subscriptions: [IOReportLibrary.Subscription], tables: DVFSTables
    private var baseline = RateCounter<[ChannelResidency]>()
    private var activeIndicesCache: [ChannelCacheKey: [Int32]] = [:]

    public init() throws {
        let base = try IOReportLibrary.loadBaseSymbols()
        let subGroupFn = IOReportLibrary.symbol("IOReportChannelGetSubGroup", as: IOReportLibrary.ChannelStringFn.self)
        channelName = base.channelName
        channelSubGroup = subGroupFn
        stateCount = try IOReportLibrary.requireSymbol("IOReportStateGetCount", as: IOReportLibrary.StateCountFn.self)
        stateName = IOReportLibrary.symbol("IOReportStateGetNameForIndex", as: IOReportLibrary.StateNameFn.self)
        stateResidency = try IOReportLibrary.requireSymbol("IOReportStateGetResidency", as: IOReportLibrary.IndexedInt64Fn.self)
        subscriptions = try Self.collectSubscriptions(groups: ["CPU Stats", "GPU Stats"]) { group in
            guard let channels = base.copyChannels(inGroup: group) else { return .failure(.channels) }
            var relevant: [NSDictionary] = []
            _ = IOReportLibrary.forEachChannel(in: channels) { channel in
                guard let name = base.name(of: channel) else { return }
                let subgroup = IOReportLibrary.string(subGroupFn, channel) ?? ""
                if Self.classifyChannel(subgroup: subgroup, name: name) != nil {
                    relevant.append(channel as NSDictionary)
                }
            }
            if !relevant.isEmpty, let filtered = base.subscribe(template: channels, channels: relevant) {
                return .success(filtered)
            }
            return base.subscribe(to: channels).map(Result.success) ?? .failure(.subscription)
        }
        tables = Self.readDVFSTables()
    }

    /// Subscribes to each channel group independently so partial hardware support (for example
    /// `CPU Stats` present without `GPU Stats`) still delivers readings for the available domain.
    static func collectSubscriptions<S>(groups: [String], subscribe: (String) -> Result<S, Unavailable>) throws -> [S] {
        var collected: [S] = [], sawSubscriptionFailure = false
        for group in groups {
            switch subscribe(group) {
            case .success(let entry): collected.append(entry)
            case .failure(.subscription): sawSubscriptionFailure = true
            case .failure: continue
            }
        }
        guard !collected.isEmpty else { throw sawSubscriptionFailure ? Unavailable.subscription : Unavailable.channels }
        return collected
    }

    public func resetBaselines() { baseline.reset() }

    /// The first call returns nil: residency is cumulative, so there is no baseline yet.
    public func sample() -> FrequencySnapshot? {
        guard let current = readResidencies(), let step = baseline.step(to: current) else { return nil }
        return Self.computeSnapshot(previous: step.previous, current: step.current, tables: tables)
    }

    // MARK: - Pure Frequency Computation

    /// Returns true for non-active residency states (`IDLE`, `DOWN`, `OFF`, etc.) that must be
    /// excluded before aligning active states against the domain's DVFS frequency table.
    static func isInactiveStateName(_ name: String) -> Bool {
        let upper = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return inactiveExact.contains(upper)
            || inactiveTokens.contains { upper.hasPrefix("\($0)_") || upper.hasSuffix("_\($0)") }
    }

    /// Filters a channel's residency vector down to active states only using `stateNames`.
    /// When `stateNames` is nil (e.g. symbol unavailable), returns `residencies` unchanged so
    /// callers match only exact-length DVFS tables without assuming a fixed idle-state count.
    static func activeResidencies(stateNames: [String]?, residencies: [Int64]) -> [Int64]? {
        guard !residencies.isEmpty else { return nil }
        guard let stateNames else { return residencies }
        guard stateNames.count == residencies.count else { return nil }
        let active = zip(stateNames, residencies).compactMap { isInactiveStateName($0) ? nil : $1 }
        return active.isEmpty ? nil : active
    }

    /// Classifies an IOReport channel into cluster-level vs per-core role using subgroup and name.
    static func classifyChannel(subgroup: String, name: String) -> ChannelRole? {
        let normalized = IOReportLibrary.stripDiePrefix(name)

        if subgroup == "GPU Performance States" || (subgroup.isEmpty && normalized.hasPrefix("GPUPH")) {
            guard normalized.hasPrefix("GPUPH"), normalized.dropFirst(5).allSatisfy(\.isNumber) else { return nil }
            return .cluster(domain: .gpu, clusterName: name, priority: 2)
        }

        guard let domain = cpuDomain(for: normalized) else { return nil }
        return switch subgroup {
        case "CPU Core Performance States": .perCore(domain: domain)
        case "CPU Complex Performance States": .cluster(domain: domain, clusterName: name, priority: 2)
        case "CPU Complex Voltage States": .cluster(domain: domain, clusterName: name, priority: 1)
        case "": normalized.dropFirst(4).count >= 2 ? .perCore(domain: domain) : .cluster(domain: domain, clusterName: name, priority: 1)
        default: nil
        }
    }

    private static func cpuDomain(for normalizedName: String) -> Domain? {
        guard normalizedName.dropFirst(4).allSatisfy(\.isNumber) else { return nil }
        return normalizedName.hasPrefix("ECPU") ? .eCPU : (normalizedName.hasPrefix("PCPU") ? .pCPU : nil)
    }

    /// Computes a full `FrequencySnapshot` from two consecutive residency snapshots and parsed
    /// `pmgr` DVFS tables. Multi-cluster domains (`ECPU0`/`ECPU1`, `PCPU0`/`PCPU1`/...) are
    /// combined by active-residency-weighted averaging.
    static func computeSnapshot(
        previous: [ChannelResidency], current: [ChannelResidency], tables: DVFSTables
    ) -> FrequencySnapshot? {
        struct ChannelKey: Hashable { let subgroup, name: String }
        struct ClusterKey: Hashable { let domain: Domain, clusterName: String }

        let baselineByKey = Dictionary(previous.map { (ChannelKey(subgroup: $0.subgroup, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first })
        var clusters: [ClusterKey: (priority: Int, previous: ChannelResidency, current: ChannelResidency)] = [:], perCorePairs: [ChannelPair] = []
        for channel in current {
            guard let baseline = baselineByKey[ChannelKey(subgroup: channel.subgroup, name: channel.name)],
                  let role = classifyChannel(subgroup: channel.subgroup, name: channel.name) else { continue }
            switch role {
            case let .cluster(domain, clusterName, priority):
                let clusterKey = ClusterKey(domain: domain, clusterName: clusterName)
                if clusters[clusterKey].map({ $0.priority < priority }) ?? true { clusters[clusterKey] = (priority, baseline, channel) }
            case let .perCore(domain): perCorePairs.append((domain, baseline, channel))
            }
        }

        func clusterPairs(for domain: Domain) -> [ChannelPair] {
            clusters.compactMap { $0.key.domain == domain ? (domain, $0.value.previous, $0.value.current) : nil }
        }
        func cpuAverage(for domain: Domain) -> Double? {
            weightedAverage(pairs: clusterPairs(for: domain), tables: tables)
                ?? weightedAverage(pairs: perCorePairs.filter { $0.domain == domain }, tables: tables)
        }

        let eCore = cpuAverage(for: .eCPU), pCore = cpuAverage(for: .pCPU)
        let cpu = weightedAverage(pairs: perCorePairs, tables: tables) ?? [eCore, pCore].compactMap { $0 }.max()
        let gpu = highestActiveFrequency(pairs: clusterPairs(for: .gpu), tables: tables)
        guard eCore != nil || pCore != nil || cpu != nil || gpu != nil else { return nil }
        return FrequencySnapshot(eCoreMHz: eCore, pCoreMHz: pCore, cpuMHz: cpu, gpuMHz: gpu)
    }

    /// Residency-weighted average frequency across one or more channels (single-domain or pooled).
    static func weightedAverage(pairs: [ChannelPair], tables: DVFSTables) -> Double? {
        var weighted = 0.0, total = 0.0
        forActiveStates(pairs: pairs, tables: tables) { delta, freq in
            weighted += Double(delta) * freq
            total += Double(delta)
        }
        guard total > 0, weighted.isFinite, total.isFinite else { return nil }
        let average = weighted / total
        return average.isFinite && average > 0 ? average : nil
    }

    /// Highest active DVFS frequency step with positive residency delta across GPU channels.
    static func highestActiveFrequency(pairs: [ChannelPair], tables: DVFSTables) -> Double? {
        var highest: Double?
        forActiveStates(pairs: pairs, tables: tables) { _, freq in highest = highest.map { max($0, freq) } ?? freq }
        return highest
    }

    private static func forActiveStates(
        pairs: [ChannelPair], tables: DVFSTables, _ visit: (_ delta: Int64, _ frequencyMHz: Double) -> Void
    ) {
        for pair in pairs {
            guard let prevActive = activeResidencies(stateNames: pair.previous.stateNames, residencies: pair.previous.residencies),
                  let currActive = activeResidencies(stateNames: pair.current.stateNames, residencies: pair.current.residencies),
                  prevActive.count == currActive.count,
                  let frequencies = tables.frequencies(for: pair.current.name, domain: pair.domain, activeStateCount: currActive.count),
                  frequencies.count == currActive.count else { continue }
            for index in currActive.indices {
                if let delta = RateCounter.positiveDelta(from: prevActive[index], to: currActive[index]),
                   frequencies[index].isFinite, frequencies[index] > 0 { visit(delta, frequencies[index]) }
            }
        }
    }

    // MARK: - Live IOReport & IORegistry Reading

    /// Computes active state indices once for a channel so repeated ticks skip string bridging and uppercasing.
    static func activeStateIndices(count: Int, stateNameAt: ((Int32) -> String?)?) -> [Int32] {
        guard count > 0 else { return [] }
        guard let stateNameAt else { return (0..<count).map(Int32.init) }
        return (0..<count).compactMap { idx -> Int32? in
            let index = Int32(idx)
            return isInactiveStateName(stateNameAt(index) ?? "") ? nil : index
        }
    }

    private func readResidencies() -> [ChannelResidency]? {
        var channels: [ChannelResidency] = []
        if !activeIndicesCache.isEmpty { channels.reserveCapacity(activeIndicesCache.count) }
        for subscription in subscriptions {
            _ = subscription.forEachSampleChannel { channel in
                guard let name = IOReportLibrary.string(channelName, channel) else { return }
                let subgroup = IOReportLibrary.string(channelSubGroup, channel) ?? ""
                guard Self.classifyChannel(subgroup: subgroup, name: name) != nil else { return }
                let count = Int(stateCount(channel))
                guard count > 0 else { return }
                let cacheKey = ChannelCacheKey(subgroup: subgroup, name: name, stateCount: count)
                let activeIndices: [Int32]
                if let cached = activeIndicesCache[cacheKey] {
                    activeIndices = cached
                } else {
                    let resolved = Self.activeStateIndices(count: count, stateNameAt: stateName.map { getName in
                        { index in getName(channel, index) as String? }
                    })
                    activeIndicesCache[cacheKey] = resolved
                    activeIndices = resolved
                }
                guard !activeIndices.isEmpty else { return }
                let residencies = activeIndices.map { stateResidency(channel, $0) }
                channels.append(ChannelResidency(subgroup: subgroup, name: name, stateNames: nil, residencies: residencies))
            }
        }
        return channels.isEmpty ? nil : channels
    }

    private static func readDVFSTables() -> DVFSTables {
        let raw = IOKitSupport.properties(matching: IOServiceNameMatching("pmgr")) ?? [:]
        return DVFSTables.parse(pmgrProperties: raw.compactMapValues { $0 as? Data })
    }
}
