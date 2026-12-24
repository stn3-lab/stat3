import Foundation
import Stat3Model

/// The local machine. It samples on a fixed interval and yields batches; the coordinator owns the
/// store. The first CPU sample is absent by design (no tick baseline yet), so the UI can say why.
public actor LocalSystemSource: MetricSource {
    struct LoopClock: Sendable {
        let now: @Sendable () -> ContinuousClock.Instant
        let sleep: @Sendable (ContinuousClock.Instant, Duration) async throws -> Void

        static let live: LoopClock = {
            let clock = ContinuousClock()
            return LoopClock(now: { clock.now }, sleep: { try await clock.sleep(until: $0, tolerance: $1) })
        }()
    }

    public nonisolated let id: SourceID = "local", kind: SourceKind = .local
    public nonisolated let resource: ResourceID

    private let interval: TimeInterval, loopClock: LoopClock, lowPowerModeProvider: @Sendable () -> Bool
    private let samplerFactory: @Sendable () -> SystemSampler, publicIPService = PublicIPService()
    private let stream: AsyncStream<SourceBatch>, continuation: AsyncStream<SourceBatch>.Continuation
    private var lowPowerModeOverride: Bool?, sampler: SystemSampler?, processSampler: ProcessSampler?, networkDetailsSampler: NetworkDetailsSampler?
    private var task: Task<Void, Never>?, sleepTask: Task<Void, Error>?, pauseWaiter: CheckedContinuation<Void, Never>?
    private var isStopped = false, isPaused = false, needsOriginReset = false, monitorsFrequency = true
    private var demand = CollectionDemand.all
    /// Grid slot the slow lane last ran in; `nil` forces the next tick to run slow immediately.
    private var lastSlowSlot: Int?

    public init(resource: ResourceID = "local", interval: TimeInterval = 1, bufferSize: Int = 2) {
        let effectiveInterval = max(interval, 0.1)
        self.init(
            resource: resource, interval: effectiveInterval, bufferSize: bufferSize,
            samplerFactory: { SystemSampler(resource: resource, interval: effectiveInterval) }
        )
    }

    init(
        resource: ResourceID = "local", interval: TimeInterval = 1, bufferSize: Int = 2,
        sampler: sending SystemSampler? = nil, processSampler: ProcessSampler? = nil,
        networkDetailsSampler: NetworkDetailsSampler? = nil, loopClock: LoopClock = .live,
        lowPowerModeProvider: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        samplerFactory: @escaping @Sendable () -> SystemSampler
    ) {
        (self.resource, self.interval, self.loopClock, self.lowPowerModeProvider) =
            (resource, max(interval, 0.1), loopClock, lowPowerModeProvider)
        (self.sampler, self.processSampler, self.networkDetailsSampler, self.samplerFactory) =
            (sampler, processSampler, networkDetailsSampler, samplerFactory)
        (self.stream, self.continuation) = AsyncStream.makeStream(
            of: SourceBatch.self, bufferingPolicy: .bufferingNewest(max(bufferSize, 1))
        )
    }

    var isSamplerInitialized: Bool { sampler != nil }
    var isProcessSamplerInitialized: Bool { processSampler != nil }
    var isNetworkDetailsSamplerInitialized: Bool { networkDetailsSampler != nil }
    var isSuspendedInPauseGate: Bool { pauseWaiter != nil }
    var effectiveLowPowerMode: Bool { lowPowerModeOverride ?? lowPowerModeProvider() }
    func cancelLoopForTesting() { task?.cancel() }

    deinit { continuation.finish() }
    public nonisolated var batches: AsyncStream<SourceBatch> { stream }

    public func start() async throws {
        guard !isStopped, task == nil else { return }
        task = Task(priority: .utility) { [weak self] in await self?.run() }
    }

    private var isActive: Bool { !isStopped && !Task.isCancelled }

    private func cancelSleep() {
        sleepTask?.cancel()
        sleepTask = nil
    }

    public func setPaused(_ paused: Bool) async {
        let wasPaused = isPaused
        isPaused = paused
        if paused {
            // Cancel any armed sleep immediately so system/display sleep does not inherit a timer wake.
            cancelSleep()
        } else {
            // Whatever ran before the pause is older than one multiple by now.
            lastSlowSlot = nil
            if wasPaused { needsOriginReset = true }
            resumePauseWaiter()
        }
    }

    public func setLowPowerMode(_ enabled: Bool) async { lowPowerModeOverride = enabled }

    public func setDemand(_ demand: CollectionDemand) async {
        let previous = self.demand
        self.demand = demand
        let slowRaised = demand.watchesSlowMetrics && !previous.watchesSlowMetrics
        if slowRaised { lastSlowSlot = nil }
        let raised = slowRaised
            || (demand.watchesNetworkDetails && !previous.watchesNetworkDetails)
            || (demand.watchesWiFiRadio && !previous.watchesWiFiRadio)
        if raised, !isStopped, !isPaused, task != nil { cancelSleep() }
    }

    public func setMonitoringFrequency(_ monitored: Bool) async {
        guard monitored != monitorsFrequency else { return }
        monitorsFrequency = monitored
        sampler?.resetFrequencyBaseline()
        guard monitored, !isStopped, !isPaused, task != nil else { return }
        lastSlowSlot = nil
        cancelSleep()
    }

    /// The slow lane: four seconds while a surface shows temperature, power, frequency or the GPU,
    /// eight while none does (doubled gently in Low Power Mode when idle), and never faster than
    /// the fast lane. It is always a whole number of fast ticks, so slow samples land on the grid.
    public static func slowInterval(fast: TimeInterval, watched: Bool, lowPowerMode: Bool = false) -> TimeInterval {
        fast * Double(slowMultiple(fast: fast, watched: watched, lowPowerMode: lowPowerMode))
    }

    /// The slow lane's cadence in fast ticks. A base that does not divide the wanted interval takes
    /// the next whole tick, so a 3 s base idles at 9 s rather than an unaligned 8 s.
    public static func slowMultiple(fast: TimeInterval, watched: Bool, lowPowerMode: Bool = false) -> Int {
        let wanted = max(watched ? max(fast * 2, 4) : max(8, fast), fast)
        let multiple = CollectionGrid.multiple(for: wanted, base: fast)
        return (!watched && lowPowerMode) ? (multiple > Int.max / 2 ? Int.max : multiple * 2) : multiple
    }

    /// Coalescing tolerance for the sampling timer so the kernel can align wakes with other timers.
    /// Normally 10% of the sampling interval clamped to [50ms, 500ms]; gently widened in Low Power Mode.
    public static func sleepTolerance(for interval: TimeInterval, lowPowerMode: Bool = false) -> Duration {
        let clamped = max(interval, 0.1), scale = lowPowerMode ? 2.0 : 1.0
        let raw = min(max(clamped * 0.10 * scale, 0.05 * scale), 0.5 * scale)
        return .milliseconds(Int((min(raw, clamped * 0.5) * 1_000).rounded()))
    }

    /// Sampled on demand: a process table costs a pass over every pid, so it runs only while a
    /// process row is on screen.
    public func sampleProcesses() async -> [ProcessSample]? {
        await lazyInstance(&processSampler, make: ProcessSampler.init).sample()
    }

    public nonisolated func bootTime() -> Date? { SystemSampler.bootTime() }

    /// The opt-in public-address lookup. The coordinator decides when to call it; this method
    /// itself never runs on the sampling cadence.
    public func fetchPublicIP() async -> PublicIPAddresses? { await publicIPService.fetch() }

    public func stop() async {
        isStopped = true
        cancelSleep()
        resumePauseWaiter()
        let running = task
        task?.cancel()
        task = nil
        continuation.finish()
        await running?.value
    }

    private func lazyInstance<T>(_ storage: inout T?, make: () -> T) -> T {
        if let existing = storage { return existing }
        let created = make()
        storage = created
        return created
    }

    private func waitUntilUnpaused() async {
        while isPaused && isActive {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard isPaused && isActive else { return continuation.resume() }
                    assert(pauseWaiter == nil, "LocalSystemSource.run() has only one pause waiter")
                    pauseWaiter = continuation
                }
            } onCancel: { Task(priority: .utility) { await self.resumePauseWaiter() } }
        }
    }

    private func resumePauseWaiter() {
        let waiter = pauseWaiter
        pauseWaiter = nil
        waiter?.resume()
    }

    private func sleepUntil(_ deadline: ContinuousClock.Instant, tolerance: Duration) async -> Bool {
        guard isActive else { return false }
        guard !isPaused else { return true }
        let sleep = loopClock.sleep
        let sleeper = Task(priority: .utility) { try await sleep(deadline, tolerance) }
        sleepTask = sleeper
        return await withTaskCancellationHandler {
            defer { if sleepTask == sleeper { sleepTask = nil } }
            do {
                try await sleeper.value
                return true
            } catch is CancellationError { return isActive } // Pause or rising demand cancels the armed sleep so the loop parks or samples immediately.
            catch { return false }
        } onCancel: { sleeper.cancel() }
    }

    private func run() async {
        var monotonicOrigin = loopClock.now()
        let grid = CollectionGrid(base: interval)
        while isActive {
            if isPaused {
                await waitUntilUnpaused()
                guard isActive else { break }
            }
            if needsOriginReset {
                // Re-anchor the grid on resume so the first sample runs immediately and the next
                // tick lands one clean interval later without burst catch-up.
                needsOriginReset = false
                monotonicOrigin = loopClock.now()
                lastSlowSlot = nil
                sampler?.resetBaselines()
                networkDetailsSampler?.invalidateCache()
                if let processSampler {
                    await processSampler.resetBaselines()
                    guard isActive else { break }
                    if isPaused || needsOriginReset { continue }
                }
            }
            // Defer SMCReader, dlopen(IOReport), and CoreTopology walks until sampling begins off-main.
            let sampler = lazyInstance(&self.sampler, make: samplerFactory)
            let slot = grid.slot(at: loopClock.now(), origin: monotonicOrigin)
            let multiple = Self.slowMultiple(fast: interval, watched: demand.watchesSlowMetrics, lowPowerMode: effectiveLowPowerMode)
            let includeSlow = grid.isDue(slot: slot, every: multiple, lastSlowSlot: lastSlowSlot)
            if includeSlow { lastSlowSlot = slot }
            var batch = sampler.sample(
                now: Date(), includeSlow: includeSlow,
                slowInterval: interval * Double(multiple), monitorsFrequency: monitorsFrequency
            )
            batch.details = SourceDetails(
                network: demand.watchesNetworkDetails
                    ? lazyInstance(&networkDetailsSampler, make: NetworkDetailsSampler.init).sample(includeWiFi: demand.watchesWiFiRadio)
                    : nil,
                volumeClasses: sampler.volumeClasses, volumeActivity: sampler.volumeActivity,
                diskByteTotals: .some(sampler.diskByteTotals), battery: .some(sampler.batteryStatus)
            )
            continuation.yield(batch)

            if isPaused { continue }
            let next = grid.nextTick(after: loopClock.now(), origin: monotonicOrigin)
            if await !sleepUntil(next, tolerance: Self.sleepTolerance(for: interval, lowPowerMode: effectiveLowPowerMode)) { break }
        }
    }
}

/// Fixed-interval sampling grid for the local source: prevents drift, skips missed sleep slots, and aligns slow lanes.
public struct CollectionGrid: Equatable, Sendable {
    public let origin: Date
    public let base: TimeInterval

    public init(origin: Date = Date(), base: TimeInterval) {
        (self.origin, self.base) = (origin, max(base, 0.1))
    }

    public func slot(elapsed: TimeInterval) -> Int {
        let scaled = (elapsed / base).rounded(.down)
        return scaled.isNaN ? 0 : (scaled >= Double(Int.max) ? Int.max - 1 : (scaled <= Double(Int.min) ? Int.min : Int(scaled)))
    }
    public func slot(at date: Date) -> Int { slot(elapsed: date.timeIntervalSince(origin)) }
    public func slot(at instant: ContinuousClock.Instant, origin: ContinuousClock.Instant) -> Int {
        slot(elapsed: Self.seconds(origin.duration(to: instant)))
    }

    public func nextTickOffset(after elapsed: TimeInterval) -> TimeInterval { Double(slot(elapsed: elapsed) + 1) * base }
    public func nextTick(after date: Date) -> Date { origin.addingTimeInterval(nextTickOffset(after: date.timeIntervalSince(origin))) }
    public func nextTick(after instant: ContinuousClock.Instant, origin: ContinuousClock.Instant) -> ContinuousClock.Instant {
        origin.advanced(by: .seconds(nextTickOffset(after: Self.seconds(origin.duration(to: instant)))))
    }

    public func isDue(slot: Int, every multiple: Int, lastSlowSlot: Int?) -> Bool {
        guard let lastSlowSlot else { return true }
        return slot < lastSlowSlot || slot - lastSlowSlot >= max(multiple, 1)
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) * 1e-18
    }

    /// Whole number of base ticks covering `interval`, rounding up so a lane never runs faster than asked.
    public static func multiple(for interval: TimeInterval, base: TimeInterval) -> Int {
        guard base.isFinite, interval.isFinite, base > 0, interval > 0 else { return 1 }
        let ratio = interval / base, nearest = ratio.rounded()
        let ticks = abs(ratio - nearest) < 1e-6 ? nearest : ratio.rounded(.up)
        guard ticks.isFinite, ticks < Double(Int.max) else { return Int.max }
        return max(1, Int(ticks))
    }
}
