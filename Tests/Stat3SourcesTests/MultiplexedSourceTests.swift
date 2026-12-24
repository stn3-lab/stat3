import Foundation
import XCTest
import Stat3Model
@testable import Stat3Sources

/// The composite is what the coordinator talks to when an external source is on. Its structured
/// reads have to reach through it: before these forwarders existed, enabling OTLP silently dropped
/// the uptime card's boot instant, the disk totals and the volume activity dots.
final class MultiplexedSourceTests: XCTestCase {
    /// Unified mock `MetricSource` covering batch delivery, structured reads, demand recording,
    /// lifecycle counting, and gated start races.
    private actor MockMetricSource: MetricSource {
        struct Lifecycle: Equatable { let starts, stops: Int, isRunning: Bool }

        nonisolated let id: SourceID, kind: SourceKind, batches: AsyncStream<SourceBatch>
        nonisolated let boot: Date?, publicIP: PublicIPAddresses?
        private let continuation: AsyncStream<SourceBatch>.Continuation, gateStart: Bool
        private var startCount = 0, stopCount = 0, isRunning = false, enteredStart = false
        private(set) var recordedDemands: [CollectionDemand] = []
        private var enteredWaiter: CheckedContinuation<Void, Never>?, releaseStartContinuation: CheckedContinuation<Void, Never>?

        var lifecycle: Lifecycle { Lifecycle(starts: startCount, stops: stopCount, isRunning: isRunning) }

        init(id: SourceID = "mock", kind: SourceKind = .local, boot: Date? = nil, publicIP: PublicIPAddresses? = nil, finishStream: Bool = false, gateStart: Bool = false) {
            (self.id, self.kind, self.boot, self.publicIP, self.gateStart) = (id, kind, boot, publicIP, gateStart)
            let (stream, continuation) = AsyncStream.makeStream(of: SourceBatch.self)
            if finishStream { continuation.finish() }
            (self.batches, self.continuation) = (stream, continuation)
        }

        nonisolated func bootTime() -> Date? { boot }
        func fetchPublicIP() async -> PublicIPAddresses? { publicIP }
        nonisolated func send(_ batch: SourceBatch) { continuation.yield(batch) }
        func setDemand(_ demand: CollectionDemand) async { recordedDemands.append(demand) }

        func start() async throws {
            startCount += 1
            if gateStart {
                enteredStart = true
                enteredWaiter?.resume()
                enteredWaiter = nil
                await withCheckedContinuation { releaseStartContinuation = $0 }
            }
            isRunning = true
        }
        func stop() async {
            stopCount += 1
            isRunning = false
            continuation.finish()
        }
        func waitUntilStartEntered() async { if !enteredStart { await withCheckedContinuation { enteredWaiter = $0 } } }
        func releaseStart() {
            releaseStartContinuation?.resume()
            releaseStartContinuation = nil
        }
    }

    private func sendAndReceiveDetails(_ details: SourceDetails) async throws -> SourceDetails {
        let child = MockMetricSource(id: "batch")
        let composite = MultiplexedSource(sources: [child])
        try await composite.start()
        var iterator = composite.batches.makeAsyncIterator()
        child.send(SourceBatch(descriptors: [], samples: [], details: details))
        let received = await iterator.next()
        await composite.stop()
        return try XCTUnwrap(received?.details)
    }

    /// A child batch's structured details are a value on the batch, so the composite forwards them
    /// untouched instead of the coordinator asking every capability through the composite.
    func testABatchKeepsItsStructuredDetailsThroughTheComposite() async throws {
        let details = SourceDetails(
            network: NetworkDetails(interfaces: [], location: "Office"),
            volumeClasses: ["/": .local, "/Volumes/share": .network],
            volumeActivity: ["/": VolumeActivity(readBytesPerSecond: 10, writeBytesPerSecond: 20)],
            diskByteTotals: DiskByteTotals(read: 1_000, write: 2_000),
            battery: BatteryStatus(percent: 64, state: .charging, watts: 18, minutesRemaining: 42)
        )
        let received = try await sendAndReceiveDetails(details)
        XCTAssertEqual(received, details)
    }

    /// A child that owns only one capability sends only that field. The rest stay unprovided, so a
    /// later consumer can tell "not mine" from "mine, and empty".
    func testAPartialChildDetailKeepsItsUnprovidedFieldsNil() async throws {
        let partial = SourceDetails(volumeClasses: ["/": .local])
        let details = try await sendAndReceiveDetails(partial)
        XCTAssertEqual(details, partial)
        XCTAssertNil(details.network)
        XCTAssertNil(details.volumeActivity)
        XCTAssertTrue(details.diskByteTotals == nil, "no byte-counter capability was provided")
        XCTAssertTrue(details.battery == nil, "no battery capability was provided")
    }

    func testStructuredReadsSurviveTheComposite() async {
        let child = MockMetricSource(
            id: "structured", kind: .otlp,
            boot: Date(timeIntervalSince1970: 1_700_000_000),
            publicIP: PublicIPAddresses(ipv4: "203.0.113.9"),
            finishStream: true
        )
        let composite = MultiplexedSource(sources: [child])
        XCTAssertEqual(composite.bootTime(), child.boot)
        let publicIP = await composite.fetchPublicIP()
        XCTAssertEqual(publicIP, child.publicIP)
    }

    func testDemandUpdatesReachEveryDemandAwareChild() async {
        let first = MockMetricSource(id: "first", finishStream: true)
        let plain = MockMetricSource(id: "batch")
        let second = MockMetricSource(id: "second", finishStream: true)
        let composite = MultiplexedSource(sources: [first, plain, second])

        let idle = CollectionDemand.idle
        let slowOnly = CollectionDemand(watchesSlowMetrics: true, watchesNetworkDetails: false)
        await composite.setDemand(idle)
        await composite.setDemand(slowOnly)

        let firstRecorded = await first.recordedDemands
        let secondRecorded = await second.recordedDemands
        XCTAssertEqual(firstRecorded, [idle, slowOnly])
        XCTAssertEqual(secondRecorded, [idle, slowOnly])
    }

    func testDuplicateStartIsIgnoredAndDoesNotDuplicateForwarders() async throws {
        let child = MockMetricSource(id: "counting")
        let composite = MultiplexedSource(sources: [child])

        try await composite.start()
        try await composite.start()

        let startedLifecycle = await child.lifecycle
        let activeForwarders = await composite.activeForwarderCount
        XCTAssertEqual(startedLifecycle, .init(starts: 1, stops: 0, isRunning: true))
        XCTAssertEqual(activeForwarders, 1)

        var iterator = composite.batches.makeAsyncIterator()
        let firstDetails = SourceDetails(network: NetworkDetails(interfaces: [], location: "First"))
        let secondDetails = SourceDetails(network: NetworkDetails(interfaces: [], location: "Second"))
        child.send(SourceBatch(descriptors: [], samples: [], details: firstDetails))
        child.send(SourceBatch(descriptors: [], samples: [], details: secondDetails))

        let receivedFirst = await iterator.next()
        let receivedSecond = await iterator.next()
        XCTAssertEqual(receivedFirst?.details, firstDetails)
        XCTAssertEqual(receivedSecond?.details, secondDetails)

        await composite.stop()
        await composite.stop()
        try await composite.start()

        let finalLifecycle = await child.lifecycle
        let finalForwarders = await composite.activeForwarderCount
        XCTAssertEqual(finalLifecycle, .init(starts: 1, stops: 1, isRunning: false))
        XCTAssertEqual(finalForwarders, 0)
    }

    func testStopDuringStartAbortsRemainingChildrenWithoutLeakingForwarders() async throws {
        let first = MockMetricSource(id: "first", gateStart: true)
        let second = MockMetricSource(id: "second")
        let composite = MultiplexedSource(sources: [first, second])

        let startTask = Task { try await composite.start() }
        await first.waitUntilStartEntered()
        await composite.stop()
        await first.releaseStart()
        try await startTask.value

        let firstLifecycle = await first.lifecycle
        let secondLifecycle = await second.lifecycle
        let forwarderCount = await composite.activeForwarderCount
        XCTAssertEqual(firstLifecycle, .init(starts: 1, stops: 2, isRunning: false))
        XCTAssertEqual(secondLifecycle.starts, 0)
        XCTAssertEqual(forwarderCount, 0)

        var iterator = composite.batches.makeAsyncIterator()
        let next = await iterator.next()
        XCTAssertNil(next)
    }

    func testDeinitFinishesBatchesStreamWithoutExplicitStop() async {
        let stream: AsyncStream<SourceBatch> = {
            MultiplexedSource(sources: [MockMetricSource(id: "batch")]).batches
        }()
        var iterator = stream.makeAsyncIterator()
        let next = await iterator.next()
        XCTAssertNil(next)
    }
}

final class SourceHealthTests: XCTestCase {
    func testHealthNoticesPrioritizeDropsThenLagTolerance() {
        for (health, expected) in [
            (SourceHealth(receivedBatches: 12, timestampLag: -0.4), SourceHealth.Notice.healthy),
            (SourceHealth(receivedBatches: 10, droppedBatches: 2, timestampLag: 90), .dropped),
            (SourceHealth(receivedBatches: 3, timestampLag: 5.5), .lagged),
            (SourceHealth(receivedBatches: 3, timestampLag: 5), .healthy),
            (SourceHealth(receivedBatches: 3, timestampLag: -5.5), .lagged),
            (SourceHealth(receivedBatches: 0), .healthy),
        ] { XCTAssertEqual(health.notice, expected) }
    }
}
