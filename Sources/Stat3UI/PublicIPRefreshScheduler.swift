import Foundation
import Stat3Model
import Stat3Sources

/// Schedules opt-in public IP refreshes with network-change invalidation, unreachable retry
/// backoff, and generation-scoped cancellation.
struct PublicIPRefreshScheduler {
    private struct ConnectedInterfaceSignature: Equatable { let name: String, addresses: [NetworkAddress] }
    private static let refreshInterval: TimeInterval = 300
    private static let unreachableRetryInterval: TimeInterval = 30

    private(set) var isEnabled = false
    private(set) var addresses: PublicIPAddresses?
    private var fetchedAt: Date = .distantPast
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var connectedNetworkSignature: [ConnectedInterfaceSignature]?

    init() {}

    mutating func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            cancel()
            (addresses, fetchedAt) = (nil, .distantPast)
        }
    }

    mutating func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    mutating func handleNetworkChange(_ network: NetworkDetails) {
        let signature = network.connected.map { ConnectedInterfaceSignature(name: $0.name, addresses: $0.addresses) }
        let changed = connectedNetworkSignature.map { $0 != signature } ?? (addresses?.isEmpty == true && !signature.isEmpty)
        connectedNetworkSignature = signature
        if changed {
            cancel()
            fetchedAt = .distantPast
        }
    }

    mutating func scheduleIfNeeded(
        source: any MetricSource, now: Date = Date(),
        onComplete: @escaping @Sendable (PublicIPAddresses?, UInt64) async -> Void
    ) {
        let backoff = (addresses?.isEmpty == true) ? Self.unreachableRetryInterval : Self.refreshInterval
        let elapsed = now.timeIntervalSince(fetchedAt)
        guard isEnabled, task == nil, elapsed >= backoff || elapsed < 0 else { return }
        let generation = self.generation
        task = Task(priority: .utility) {
            let result = await source.fetchPublicIP()
            guard !Task.isCancelled else { return }
            await onComplete(result, generation)
        }
    }

    /// Applies an async fetch result if it matches the active generation; returns `true` when
    /// `addresses` changed and the caller should publish a snapshot or bump revision.
    mutating func didFinishFetch(_ result: PublicIPAddresses?, generation: UInt64, now: Date = Date()) -> Bool {
        guard generation == self.generation else { return false }
        task = nil
        guard isEnabled else { return false }
        fetchedAt = now
        guard let result else { return false }
        addresses = result
        return true
    }
}
