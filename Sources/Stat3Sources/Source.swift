import Foundation
import Stat3Model

public enum SourceKind: String, Codable, Sendable { case local, otlp, remote }

/// The structured, non-series data a batch carries: interfaces, volume classes and activity,
/// cumulative disk bytes and the battery. It is a value, so a source hands it over with the batch
/// that observed it instead of the coordinator probing the source for each capability afterwards.
/// A `nil` collection or a `nil` outer capability means "this source does not provide it", so the
/// coordinator keeps the last value instead of replacing it with an empty one.
public struct SourceDetails: Sendable, Equatable {
    public let network: NetworkDetails?, volumeClasses: [String: VolumeClass]?, volumeActivity: [String: VolumeActivity]?
    /// Double optional on purpose: outer `nil` means no byte-counter/battery capability, while `.some(nil)` means supported with none reported.
    public let diskByteTotals: DiskByteTotals??, battery: BatteryStatus??

    public init(
        network: NetworkDetails? = nil, volumeClasses: [String: VolumeClass]? = nil, volumeActivity: [String: VolumeActivity]? = nil,
        diskByteTotals: DiskByteTotals?? = nil, battery: BatteryStatus?? = nil
    ) {
        (self.network, self.volumeClasses, self.volumeActivity, self.diskByteTotals, self.battery) =
            (network, volumeClasses, volumeActivity, diskByteTotals, battery)
    }
}

public struct SourceBatch: Sendable {
    public let descriptors: [MetricDescriptor], samples: [Sample]
    public let expectedIntervals: [SeriesKey: TimeInterval], unavailable: [MetricIdentity: UnavailableReason]
    /// What the source observed beside the samples. `nil` means this batch cannot describe the
    /// machine's structured data; the coordinator then keeps the last values it had.
    public var details: SourceDetails?

    public init(
        descriptors: [MetricDescriptor], samples: [Sample],
        expectedIntervals: [SeriesKey: TimeInterval] = [:],
        unavailable: [MetricIdentity: UnavailableReason] = [:],
        details: SourceDetails? = nil
    ) {
        (self.descriptors, self.samples, self.expectedIntervals, self.unavailable, self.details) =
            (descriptors, samples, expectedIntervals, unavailable, details)
    }

    public var isEmpty: Bool { samples.isEmpty && unavailable.isEmpty }
}

/// What an external source can say about its own delivery, beyond the values it sends. A push source
/// knows things a poller does not: whether its queue overflowed, and how far its timestamps sit from
/// our clock.
public struct SourceHealth: Hashable, Sendable {
    public var droppedBatches: Int, receivedBatches: Int, timestampLag: TimeInterval?
    public static let lagTolerance: TimeInterval = 5

    public init(receivedBatches: Int = 0, droppedBatches: Int = 0, timestampLag: TimeInterval? = nil) {
        (self.receivedBatches, self.droppedBatches, self.timestampLag) = (receivedBatches, droppedBatches, timestampLag)
    }

    /// Dropped batches come first (they hide data), clock lag is next, and received count is context for both.
    public var notice: Notice { droppedBatches > 0 ? .dropped : (timestampLag.map { abs($0) > Self.lagTolerance } == true ? .lagged : .healthy) }

    public enum Notice: Hashable, Sendable { case healthy, dropped, lagged }
}

/// A producer of metrics. Sources never write the store and never touch AppKit; the coordinator
/// decides where a batch goes. Optional capabilities have default no-op / `nil` / empty
/// implementations below so a source only overrides what it actually provides.
public protocol MetricSource: AnyObject, Sendable {
    var id: SourceID { get }
    var kind: SourceKind { get }
    /// `stop` ends the source for good: `batches` finishes and a later `start` on the same instance
    /// is not expected to work. A restart builds a new source.
    var batches: AsyncStream<SourceBatch> { get }
    func start() async throws
    func stop() async

    var healthBySource: [SourceID: SourceHealth] { get }
    var listenerState: OTLPListenerState? { get }
    func bootTime() -> Date?

    func setPaused(_ paused: Bool) async
    func setDemand(_ demand: CollectionDemand) async
    func setMonitoringFrequency(_ monitored: Bool) async
    func sampleProcesses() async -> [ProcessSample]?
    func fetchPublicIP() async -> PublicIPAddresses?
}

public extension MetricSource {
    var healthBySource: [SourceID: SourceHealth] { [:] }
    var listenerState: OTLPListenerState? { nil }
    func bootTime() -> Date? { nil }

    func setPaused(_ paused: Bool) async {}
    func setDemand(_ demand: CollectionDemand) async {}
    func setMonitoringFrequency(_ monitored: Bool) async {}
    func sampleProcesses() async -> [ProcessSample]? { nil }
    func fetchPublicIP() async -> PublicIPAddresses? { nil }
}

/// What the visible surfaces currently need. The UI recomputes it from what is on screen and the
/// coordinator forwards it; a source may use it to slow down work that nothing is looking at.
public struct CollectionDemand: Sendable, Equatable {
    public var watchesSlowMetrics: Bool, watchesNetworkDetails: Bool, watchesWiFiRadio: Bool

    public init(watchesSlowMetrics: Bool = true, watchesNetworkDetails: Bool = true, watchesWiFiRadio: Bool = false) {
        (self.watchesSlowMetrics, self.watchesNetworkDetails, self.watchesWiFiRadio) =
            (watchesSlowMetrics, watchesNetworkDetails, watchesWiFiRadio)
    }

    public static let all = CollectionDemand(watchesSlowMetrics: true, watchesNetworkDetails: true, watchesWiFiRadio: true)
    public static let idle = CollectionDemand(watchesSlowMetrics: false, watchesNetworkDetails: false, watchesWiFiRadio: false)
}

/// Monotonic-uptime baseline tracker for cumulative counters; emits a step once `interval > minimumInterval`.
struct RateCounter<Value> {
    struct Step {
        let previous, current: Value
        let interval: TimeInterval
    }

    var minimumInterval: TimeInterval = 0.2
    var last: (value: Value, at: TimeInterval)?

    mutating func reset() { last = nil }

    /// Untimed baseline step for samplers whose deltas are ratios, page counts, or residencies.
    mutating func step(to value: Value) -> (previous: Value, current: Value)? {
        defer { last = (value, 0) }
        return last.map { ($0.value, value) }
    }

    mutating func advance(to value: Value, uptime now: TimeInterval) -> Step? {
        guard let previous = last, now >= previous.at else {
            last = (value, now)
            return nil
        }
        let interval = now - previous.at
        guard interval > minimumInterval else { return nil }
        last = (value, now)
        return Step(previous: previous.value, current: value, interval: interval)
    }
}

extension RateCounter where Value == (UInt64, UInt64) {
    mutating func advanceRates(to current: (UInt64, UInt64), uptime now: TimeInterval) -> (Double, Double)? {
        advance(to: current, uptime: now).flatMap { Self.pairRates(from: $0.previous, to: $0.current, interval: $0.interval) }
    }

    static func rate(from previous: UInt64, to current: UInt64, interval: TimeInterval) -> Double? {
        guard interval > 0, current >= previous else { return nil }
        let value = Double(current - previous) / interval
        return value.isFinite && value >= 0 ? value : nil
    }

    static func pairRates(from previous: (UInt64, UInt64), to current: (UInt64, UInt64), interval: TimeInterval) -> (Double, Double)? {
        guard let first = rate(from: previous.0, to: current.0, interval: interval),
              let second = rate(from: previous.1, to: current.1, interval: interval) else { return nil }
        return (first, second)
    }

    static func rate(from previous: Double, to current: Double, interval: TimeInterval, divisor: Double = 1) -> Double? {
        guard interval > 0, divisor > 0, current >= previous else { return nil }
        let value = (current - previous) / divisor / interval
        return value.isFinite && value >= 0 ? value : nil
    }

    static func monotonicDelta(from previous: UInt64?, to current: UInt64) -> UInt64 {
        previous.map { current >= $0 ? current - $0 : current } ?? 0
    }

    static func positiveDelta(from previous: Int64, to current: Int64) -> Int64? {
        let (delta, overflow) = current.subtractingReportingOverflow(previous)
        return !overflow && delta > 0 ? delta : nil
    }
}

/// Runs the local source and any opted-in receivers as one stream while preserving each batch's original descriptors.
public actor MultiplexedSource: MetricSource {
    private enum LifecycleState { case idle, starting, running, stopped }

    public nonisolated let id: SourceID = "composite", kind: SourceKind = .local
    public nonisolated let batches: AsyncStream<SourceBatch>

    private let sources: [any MetricSource]
    private let continuation: AsyncStream<SourceBatch>.Continuation
    private var forwarders: [Task<Void, Never>] = []
    private var state: LifecycleState = .idle
    private var stopTask: Task<Void, Never>?

    public init(sources: [any MetricSource], bufferSize: Int = 16) {
        self.sources = sources
        (self.batches, self.continuation) = AsyncStream.makeStream(
            of: SourceBatch.self, bufferingPolicy: .bufferingNewest(max(bufferSize, 1))
        )
    }

    deinit { continuation.finish() }
    var activeForwarderCount: Int { forwarders.count }

    public func start() async throws {
        guard state == .idle else { return }
        state = .starting
        var firstError: Error?
        for source in sources {
            guard state == .starting else { return }
            do { try await source.start() } catch { firstError = firstError ?? error }
            if state == .stopped {
                await source.stop()
                return
            }
        }
        guard state == .starting else { return }
        state = .running
        let continuation = self.continuation
        forwarders = sources.map { source in
            Task(priority: .utility) { for await batch in source.batches { continuation.yield(batch) } }
        }
        if let firstError { throw firstError }
    }

    public func stop() async {
        state = .stopped
        forwarders.forEach { $0.cancel() }
        forwarders.removeAll()
        continuation.finish()
        let task = stopTask ?? Task { [sources] in for source in sources { await source.stop() } }
        stopTask = task
        await task.value
    }

    public nonisolated var listenerState: OTLPListenerState? { sources.lazy.compactMap(\.listenerState).first }
    public nonisolated var healthBySource: [SourceID: SourceHealth] {
        sources.reduce(into: [:]) { $0.merge($1.healthBySource) { _, newer in newer } }
    }
    public nonisolated func bootTime() -> Date? { sources.lazy.compactMap { $0.bootTime() }.first }
    public func setPaused(_ paused: Bool) async { for source in sources { await source.setPaused(paused) } }
    public func setDemand(_ demand: CollectionDemand) async { for source in sources { await source.setDemand(demand) } }
    public func setMonitoringFrequency(_ monitored: Bool) async { for source in sources { await source.setMonitoringFrequency(monitored) } }
    public func sampleProcesses() async -> [ProcessSample]? { await firstResult { await $0.sampleProcesses() } }
    public func fetchPublicIP() async -> PublicIPAddresses? { await firstResult { await $0.fetchPublicIP() } }

    private func firstResult<T: Sendable>(_ query: (any MetricSource) async -> T?) async -> T? {
        for source in sources { if let value = await query(source) { return value } }
        return nil
    }
}
