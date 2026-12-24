import Foundation
import Network
import Stat3Model

public enum OTLPReceiverError: Error, Equatable, CustomStringConvertible {
    case invalidPort, notReady, listenerFailed(String), alreadyStopped

    public var description: String {
        switch self {
        case .invalidPort: "OTLP receiver port is invalid"
        case .notReady: "OTLP receiver did not become ready"
        case .listenerFailed(let message): "OTLP listener failed: \(message)"
        case .alreadyStopped: "OTLP receiver was stopped; create a new one to restart"
        }
    }
}

/// A loopback-only TCP endpoint (`127.0.0.1` plus a validated port). Non-loopback hosts are
/// unrepresentable at the type level; `OTLPReceiver` constructs its listener exclusively from this.
public struct LoopbackEndpoint: Equatable, Hashable, Sendable {
    public static let host = "127.0.0.1"
    public let port: UInt16
    private let nwPort: NWEndpoint.Port
    public var host: String { Self.host }

    public init(port: UInt16) throws {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else { throw OTLPReceiverError.invalidPort }
        (self.port, self.nwPort) = (port, nwPort)
    }

    /// Internal test-only loopback endpoint bound strictly to `127.0.0.1` on an OS-assigned port.
    static let ephemeral = LoopbackEndpoint(ephemeral: ())

    private init(ephemeral _: Void) { (self.port, self.nwPort) = (0, .any) }

    var nwEndpoint: NWEndpoint { .hostPort(host: NWEndpoint.Host(Self.host), port: nwPort) }
}

/// Structured reason why the loopback OTLP listener is waiting or failed.
public enum OTLPListenerIssue: Hashable, Sendable, CustomStringConvertible {
    case addressInUse, permissionDenied, addressUnavailable, networkDown, other(String)

    public var description: String {
        switch self {
        case .addressInUse: "Address already in use (POSIX \(POSIXErrorCode.EADDRINUSE.rawValue))"
        case .permissionDenied: "Permission denied (POSIX \(POSIXErrorCode.EACCES.rawValue))"
        case .addressUnavailable: "Address not available (POSIX \(POSIXErrorCode.EADDRNOTAVAIL.rawValue))"
        case .networkDown: "Network is down (POSIX \(POSIXErrorCode.ENETDOWN.rawValue))"
        case .other(let detail): detail
        }
    }
}

/// Live state of the loopback listener. `.waiting` is non-terminal and can still transition to `.listening`.
public enum OTLPListenerState: Hashable, Sendable {
    case stopped, starting, listening(port: UInt16), waiting(OTLPListenerIssue), failed(OTLPListenerIssue)

    fileprivate var readyResult: Result<UInt16, Error>? {
        switch self {
        case .listening(let port): .success(port)
        case .failed(let issue): .failure(OTLPReceiverError.listenerFailed(issue.description))
        case .stopped, .starting, .waiting: nil
        }
    }
}

/// A loopback-only OTLP/HTTP receiver (JSON and protobuf), bound strictly to 127.0.0.1.
/// Never makes outgoing requests. A stopped receiver is terminal; restarting requires a new instance.
public final class OTLPReceiver: MetricSource, @unchecked Sendable {
    public nonisolated let id: SourceID = "otlp", kind: SourceKind = .otlp
    public nonisolated let batches: AsyncStream<SourceBatch>

    public static let defaultPort: UInt16 = 4_318, defaultMaxConcurrentConnections = 32
    public static let defaultConnectionIdleTimeout: TimeInterval = 10

    static let maxAllowedBodyBytes = Int.max / 2 - 2

    public let port: UInt16, endpoint: LoopbackEndpoint?
    let maxBodyBytes: Int
    private let maxConcurrentConnections: Int, idleTimeoutNs: Int, idleLeewayNs: Int
    private let queue = DispatchQueue(label: "com.stn3.stat3.otlp.receiver", qos: .utility)
    private let continuation: AsyncStream<SourceBatch>.Continuation
    private let lock = NSLock()

    private var listener: NWListener?, cancellingListener: NWListener?
    private var activeListenerToken: UInt64 = 0
    private var listenerTerminated = false, stopped = false
    private var terminationWaiters: [CheckedContinuation<Void, Never>] = []
    private var readyWaiters: [UUID: CheckedContinuation<UInt16, Error>] = [:]
    private var liveConnections: [ObjectIdentifier: (connection: NWConnection, idleTimer: DispatchSourceTimer)] = [:]
    private var listenerStateValue: OTLPListenerState = .stopped
    private var listenerStateHandler: (@Sendable (OTLPListenerState) -> Void)?
    /// Bumped by `start` and `stop` so callbacks from older generations cannot overwrite newer state.
    private var generation: UInt64 = 0
    private var delivery = SourceHealth()

    public convenience init(
        port: UInt16 = defaultPort, maxBodyBytes: Int = 1_048_576, bufferSize: Int = 8,
        maxConcurrentConnections: Int = defaultMaxConcurrentConnections, connectionIdleTimeout: TimeInterval = defaultConnectionIdleTimeout
    ) {
        self.init(endpoint: try? LoopbackEndpoint(port: port), port: port, maxBodyBytes: maxBodyBytes, bufferSize: bufferSize,
                  maxConcurrentConnections: maxConcurrentConnections, connectionIdleTimeout: connectionIdleTimeout)
    }

    public convenience init(
        endpoint: LoopbackEndpoint, maxBodyBytes: Int = 1_048_576, bufferSize: Int = 8,
        maxConcurrentConnections: Int = defaultMaxConcurrentConnections, connectionIdleTimeout: TimeInterval = defaultConnectionIdleTimeout
    ) {
        self.init(endpoint: endpoint, port: endpoint.port, maxBodyBytes: maxBodyBytes, bufferSize: bufferSize,
                  maxConcurrentConnections: maxConcurrentConnections, connectionIdleTimeout: connectionIdleTimeout)
    }

    /// Internal test-only receiver bound to `127.0.0.1:0` so parallel tests never collide on fixed ports.
    static func ephemeralForTesting(
        maxBodyBytes: Int = 1_048_576, bufferSize: Int = 8,
        maxConcurrentConnections: Int = defaultMaxConcurrentConnections, connectionIdleTimeout: TimeInterval = defaultConnectionIdleTimeout
    ) -> OTLPReceiver {
        OTLPReceiver(endpoint: .ephemeral, port: 0, maxBodyBytes: maxBodyBytes, bufferSize: bufferSize,
                     maxConcurrentConnections: maxConcurrentConnections, connectionIdleTimeout: connectionIdleTimeout)
    }

    private init(
        endpoint: LoopbackEndpoint?, port: UInt16, maxBodyBytes: Int, bufferSize: Int,
        maxConcurrentConnections: Int, connectionIdleTimeout: TimeInterval
    ) {
        (self.endpoint, self.port) = (endpoint, port)
        self.maxBodyBytes = min(max(maxBodyBytes, 1_024), Self.maxAllowedBodyBytes)
        self.maxConcurrentConnections = max(maxConcurrentConnections, 1)
        let timeoutNs = Self.timeoutNanoseconds(for: connectionIdleTimeout)
        (self.idleTimeoutNs, self.idleLeewayNs) = (timeoutNs, min(250_000_000, timeoutNs / 2))
        (self.batches, self.continuation) = AsyncStream.makeStream(of: SourceBatch.self, bufferingPolicy: .bufferingOldest(max(bufferSize, 1)))
    }

    deinit {
        let (activeListener, pendingCancelling, connections, pendingReadyWaiters, pendingTermWaiters) = lock.withLock {
            generation &+= 1
            stopped = true
            listenerStateValue = .stopped
            listenerStateHandler = nil
            let active = listener, cancelling = cancellingListener
            (listener, cancellingListener, listenerTerminated) = (nil, nil, true)
            let conns = Array(liveConnections.values), ready = Array(readyWaiters.values), term = terminationWaiters
            liveConnections.removeAll()
            readyWaiters.removeAll()
            terminationWaiters.removeAll()
            return (active, cancelling, conns, ready, term)
        }
        for target in [activeListener, pendingCancelling].compactMap({ $0 }) {
            target.stateUpdateHandler = nil
            target.newConnectionHandler = nil
            target.cancel()
        }
        for entry in connections {
            entry.idleTimer.cancel()
            entry.connection.stateUpdateHandler = nil
            entry.connection.cancel()
        }
        pendingReadyWaiters.forEach { $0.resume(throwing: OTLPReceiverError.notReady) }
        pendingTermWaiters.forEach { $0.resume() }
        continuation.finish()
    }

    public var listenerState: OTLPListenerState? { lock.withLock { listenerStateValue } }
    /// Called outside the internal lock whenever `listenerState` transitions.
    public var onListenerStateChange: (@Sendable (OTLPListenerState) -> Void)? {
        get { lock.withLock { listenerStateHandler } }
        set { lock.withLock { listenerStateHandler = newValue } }
    }
    public var boundPort: UInt16? { if case .listening(let port) = listenerState { port } else { nil } }
    public var healthBySource: [SourceID: SourceHealth] { [id: lock.withLock { delivery }] }
    var activeConnectionCount: Int { lock.withLock { liveConnections.count } }

    public func start() async throws {
        guard let endpoint else {
            recordState(.failed(.other(OTLPReceiverError.invalidPort.description)), token: 0)
            throw OTLPReceiverError.invalidPort
        }
        let (token, startHandler) = lock.withLock { () -> (UInt64?, (@Sendable (OTLPListenerState) -> Void)?) in
            guard !stopped, listener == nil else { return (nil, nil) }
            generation &+= 1
            return (generation, transitionStateLocked(to: .starting))
        }
        guard let token else {
            if lock.withLock({ stopped }) { throw OTLPReceiverError.alreadyStopped }
            return
        }
        startHandler?(.starting)
        bindAndStartListener(endpoint: endpoint, token: token)
    }

    static func isRecoverableAfterWake(_ issue: OTLPListenerIssue) -> Bool {
        issue != .addressInUse && issue != .permissionDenied
    }

    /// Rebinds the loopback listener once after system wake if it failed with a transient error.
    /// Never retries permanent bind conflicts (`.addressInUse`) or permission failures (`.permissionDenied`).
    @discardableResult
    public func recoverAfterWake() async -> Bool {
        guard let endpoint else { return false }
        let plan = lock.withLock {
            () -> (token: UInt64, previous: NWListener?, previousToken: UInt64, handler: (@Sendable (OTLPListenerState) -> Void)?)? in
            guard !stopped, case .failed(let issue) = listenerStateValue, Self.isRecoverableAfterWake(issue) else {
                return nil
            }
            generation &+= 1
            let previous = self.listener, previousToken = self.activeListenerToken
            self.listener = nil
            self.cancellingListener = previous
            return (generation, previous, previousToken, transitionStateLocked(to: .starting))
        }
        guard let plan else { return false }
        plan.handler?(.starting)
        if let previous = plan.previous { await cancelAndWaitForTermination(previous, token: plan.previousToken) }
        guard lock.withLock({ generation == plan.token && !stopped }) else { return false }
        bindAndStartListener(endpoint: endpoint, token: plan.token)
        return true
    }

    private func bindAndStartListener(endpoint: LoopbackEndpoint, token: UInt64) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = endpoint.nwEndpoint

        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch {
            recordState(.failed(Self.issue(for: error)), token: token)
            return
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready: self.recordState(.listening(port: listener?.port?.rawValue ?? self.port), token: token)
            case .waiting(let error): self.recordState(.waiting(Self.issue(for: error)), token: token)
            case .failed(let error):
                self.resumeTerminationWaiters(forToken: token)
                self.recordState(.failed(Self.issue(for: error)), token: token)
            case .cancelled:
                self.resumeTerminationWaiters(forToken: token)
                self.recordState(.stopped, token: token)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }

        let installed = lock.withLock {
            guard generation == token, !stopped, self.listener == nil else { return false }
            self.listener = listener
            self.activeListenerToken = token
            self.listenerTerminated = false
            return true
        }
        if installed { listener.start(queue: queue) } else { listener.cancel() }
    }

    /// Test and diagnostics helper: `start` returns before Network reports `.ready`.
    public func waitUntilReady(timeout: TimeInterval = 3) async throws -> UInt16 {
        let waiterID = UUID()
        let resolve: @Sendable (Result<UInt16, Error>) -> Void = { [weak self] result in
            self?.lock.withLock { self?.readyWaiters.removeValue(forKey: waiterID) }?.resume(with: result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<UInt16, Error>? = lock.withLock {
                    if let result = listenerStateValue.readyResult { return result }
                    if stopped || !timeout.isFinite || timeout <= 0 { return .failure(OTLPReceiverError.notReady) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    readyWaiters[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                } else {
                    queue.asyncAfter(deadline: .now() + timeout) { resolve(.failure(OTLPReceiverError.notReady)) }
                }
            }
        } onCancel: { resolve(.failure(CancellationError())) }
    }

    public func stop() async {
        let (listener, waitToken, connections, pendingReadyWaiters, stateHandler) = lock.withLock {
            generation &+= 1
            stopped = true
            let handler = transitionStateLocked(to: .stopped), current = self.listener ?? self.cancellingListener
            self.listener = nil
            let pendingToken: UInt64? = activeListenerToken != 0 && !listenerTerminated ? activeListenerToken : nil
            let values = Array(liveConnections.values), waiters = Array(readyWaiters.values)
            liveConnections.removeAll()
            readyWaiters.removeAll()
            return (current, pendingToken, values, waiters, handler)
        }
        stateHandler?(.stopped)
        pendingReadyWaiters.forEach { $0.resume(throwing: OTLPReceiverError.notReady) }
        for entry in connections {
            entry.idleTimer.cancel()
            entry.connection.cancel()
        }
        if let listener, let waitToken { await cancelAndWaitForTermination(listener, token: waitToken) }
        else if let listener { listener.cancel() }
        else if let waitToken { await waitForTermination(token: waitToken) }
        continuation.finish()
    }

    private func transitionStateLocked(to state: OTLPListenerState) -> (@Sendable (OTLPListenerState) -> Void)? {
        let changed = listenerStateValue != state
        listenerStateValue = state
        return changed ? listenerStateHandler : nil
    }

    private func cancelAndWaitForTermination(_ listener: NWListener, token: UInt64) async {
        listener.cancel()
        await waitForTermination(token: token)
    }

    private func waitForTermination(token: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock {
                if listenerTerminated || activeListenerToken != token { return true }
                terminationWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
            else { queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.resumeTerminationWaiters(forToken: token) } }
        }
    }

    private func resumeTerminationWaiters(forToken token: UInt64) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard token == activeListenerToken else { return [] }
            listenerTerminated = true
            cancellingListener = nil
            let pending = terminationWaiters
            terminationWaiters.removeAll()
            return pending
        }
        waiters.forEach { $0.resume() }
    }

    func simulateListenerStateForTesting(_ state: OTLPListenerState) { recordState(state, token: lock.withLock { generation }) }

    private func recordState(_ state: OTLPListenerState, token: UInt64) {
        let outcome = lock.withLock {
            () -> ([CheckedContinuation<UInt16, Error>], Result<UInt16, Error>?, (@Sendable (OTLPListenerState) -> Void)?)? in
            guard generation == token, !stopped else { return nil }
            let handler = transitionStateLocked(to: state)
            guard let result = state.readyResult else { return ([], nil, handler) }
            let waiters = Array(readyWaiters.values)
            readyWaiters.removeAll()
            return (waiters, result, handler)
        }
        guard let (waiters, result, handler) = outcome else { return }
        if let result { waiters.forEach { $0.resume(with: result) } }
        handler?(state)
    }

    /// Maps listener errors to structured issues for localization, preserving POSIX codes on fallback.
    static func issue(for error: Error) -> OTLPListenerIssue {
        let bridged = error as NSError
        let code: POSIXErrorCode? = if case NWError.posix(let posix) = error { posix }
        else if bridged.domain == NSPOSIXErrorDomain { POSIXErrorCode(rawValue: Int32(bridged.code)) }
        else { nil }
        return switch code {
        case .EADDRINUSE: .addressInUse
        case .EACCES: .permissionDenied
        case .EADDRNOTAVAIL: .addressUnavailable
        case .ENETDOWN: .networkDown
        default:
            .other(bridged.domain == NSPOSIXErrorDomain ? "\(bridged.localizedDescription) (POSIX \(bridged.code))" : String(describing: error))
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let idleTimer: DispatchSourceTimer? = lock.withLock {
            guard !stopped, liveConnections.count < maxConcurrentConnections else { return nil }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self, weak connection] in
                if let self, let connection { self.remove(connection, id: id) }
            }
            armIdleTimer(timer)
            timer.resume()
            liveConnections[id] = (connection, timer)
            return timer
        }
        guard let idleTimer else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled: if let self, let connection { self.remove(connection, id: id) }
            default: break
            }
        }
        connection.start(queue: queue)
        receive(ConnectionContext(connection: connection, id: id, idleTimer: idleTimer))
    }

    static func clampedIdleTimeout(_ timeout: TimeInterval) -> TimeInterval {
        timeout.isNaN ? defaultConnectionIdleTimeout : min(max(timeout, 0.001), 3_600)
    }
    private static func timeoutNanoseconds(for timeout: TimeInterval) -> Int {
        max(Int((clampedIdleTimeout(timeout) * 1_000_000_000).rounded()), 1_000_000)
    }
    static func idleTimerLeewayNanoseconds(for timeout: TimeInterval) -> Int { min(250_000_000, timeoutNanoseconds(for: timeout) / 2) }

    var maxBufferedBytes: Int {
        let (limit, overflow) = (min(maxBodyBytes, Int.max / 2) * 2).addingReportingOverflow(OTLPHTTPParser.maxHeaderBytes)
        return overflow ? Int.max : limit
    }

    private func armIdleTimer(_ timer: DispatchSourceTimer) {
        timer.schedule(deadline: .now() + .nanoseconds(idleTimeoutNs), repeating: .never, leeway: .nanoseconds(idleLeewayNs))
    }

    private func remove(_ connection: NWConnection, id: ObjectIdentifier) {
        lock.withLock { liveConnections.removeValue(forKey: id) }?.idleTimer.cancel()
        connection.cancel()
    }

    private func receive(_ ctx: ConnectionContext) {
        ctx.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                ctx.buffer.data.append(data)
                self.armIdleTimer(ctx.idleTimer)
            }
            self.handleBufferedData(ctx, isComplete: isComplete, receiveError: error)
        }
    }

    private func sendAndContinue(
        _ data: Data, on ctx: ConnectionContext, shouldContinue: Bool, processBuffered: Bool, isComplete: Bool
    ) {
        ctx.connection.send(content: data, completion: .contentProcessed { [weak self] sendError in
            guard let self else { return }
            guard sendError == nil, shouldContinue, self.lock.withLock({ self.liveConnections[ctx.id] != nil }) else {
                return self.remove(ctx.connection, id: ctx.id)
            }
            self.armIdleTimer(ctx.idleTimer)
            if processBuffered && !ctx.buffer.data.isEmpty { self.handleBufferedData(ctx, isComplete: isComplete, receiveError: nil) }
            else { self.receive(ctx) }
        })
    }

    private func handleBufferedData(_ ctx: ConnectionContext, isComplete: Bool, receiveError: NWError?) {
        switch OTLPHTTPParser.parse(&ctx.buffer, maxBodyBytes: maxBodyBytes) {
        case .request(let request):
            let outcome = handleRequest(request)
            if outcome.keepAlive { ctx.buffer.consume(outcome.consumed) }
            let shouldContinue = outcome.keepAlive && (!isComplete || !ctx.buffer.data.isEmpty) && receiveError == nil
            sendAndContinue(outcome.responseData, on: ctx, shouldContinue: shouldContinue, processBuffered: true, isComplete: isComplete)
        case .errorResponse(let responseData):
            sendAndContinue(responseData, on: ctx, shouldContinue: false, processBuffered: true, isComplete: isComplete)
        case .sendContinue:
            guard !isComplete, receiveError == nil else { return remove(ctx.connection, id: ctx.id) }
            sendAndContinue(OTLPHTTPParser.continueResponse, on: ctx, shouldContinue: true, processBuffered: false, isComplete: isComplete)
        case .incomplete:
            if ctx.buffer.data.count > maxBufferedBytes {
                sendAndContinue(OTLPHTTPParser.response("413 Payload Too Large"), on: ctx, shouldContinue: false, processBuffered: false, isComplete: true)
            } else if isComplete || receiveError != nil { remove(ctx.connection, id: ctx.id) }
            else { receive(ctx) }
        }
    }

    private func handleRequest(_ request: OTLPHTTPRequest) -> (responseData: Data, keepAlive: Bool, consumed: Int) {
        func fail(_ status: String, text: String = "") -> (Data, Bool, Int) { (OTLPHTTPParser.response(status, bodyData: Data(text.utf8)), false, 0) }
        func reply(_ status: String, body: Data, contentType: String = "text/plain; charset=utf-8", extraHeaders: [(String, String)] = []) -> (Data, Bool, Int) {
            (OTLPHTTPParser.response(status, bodyData: body, contentType: contentType, extraHeaders: extraHeaders, keepAlive: request.wantsKeepAlive),
             request.wantsKeepAlive, request.consumedBytes)
        }
        let payload: Data
        if request.isGzip {
            do { payload = try OTLPGzipDecoder.decompress(request.rawBody, maxOutputBytes: maxBodyBytes) }
            catch GzipError.payloadTooLarge { return fail("413 Payload Too Large") }
            catch { return fail("400 Bad Request", text: "invalid gzip payload") }
        } else { payload = request.rawBody }
        do {
            let outcome = request.isProtobuf ? try OTLPMetricsDecoder.decodeProtobufOutcome(payload) : try OTLPMetricsDecoder.decodeOutcome(payload)
            if !outcome.batch.isEmpty {
                switch deliver(outcome.batch) {
                case .enqueued: break
                case .dropped: return reply("429 Too Many Requests", body: Data("receiver queue full".utf8), extraHeaders: [("Retry-After", "1")])
                default: return fail("503 Service Unavailable", text: "receiver stopped")
                }
            }
            return reply("200 OK", body: Self.exportResponseBody(outcome: outcome, isProtobuf: request.isProtobuf),
                         contentType: request.isProtobuf ? "application/x-protobuf" : "application/json")
        } catch { return fail("400 Bad Request", text: request.isProtobuf ? "invalid OTLP protobuf" : "invalid OTLP JSON") }
    }

    private func deliver(_ batch: SourceBatch) -> AsyncStream<SourceBatch>.Continuation.YieldResult {
        let lag = batch.samples.map(\.timestamp).max().map { Date().timeIntervalSince($0) }, result = continuation.yield(batch)
        lock.withLock {
            switch result {
            case .enqueued: (delivery.timestampLag, delivery.receivedBatches) = (lag, delivery.receivedBatches + 1)
            case .dropped: (delivery.timestampLag, delivery.droppedBatches) = (lag, delivery.droppedBatches + 1)
            default: break
            }
        }
        return result
    }

    private static func exportResponseBody(outcome: OTLPDecodeOutcome, isProtobuf: Bool) -> Data {
        guard outcome.rejectedDataPoints > 0 else { return isProtobuf ? Data() : Data("{}".utf8) }
        let message = outcome.errorMessage ?? ""
        if isProtobuf { return OTLPProtobufEncoder.encodeExportResponse(rejectedDataPoints: outcome.rejectedDataPoints, errorMessage: message) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(OTLPExportResponseJSON(partialSuccess: .init(rejectedDataPoints: String(outcome.rejectedDataPoints), errorMessage: message))))
            ?? Data("{}".utf8)
    }
}

private struct OTLPExportResponseJSON: Encodable {
    struct PartialSuccess: Encodable { let rejectedDataPoints, errorMessage: String }
    let partialSuccess: PartialSuccess
}

private final class ConnectionContext: @unchecked Sendable {
    let connection: NWConnection, id: ObjectIdentifier, idleTimer: DispatchSourceTimer
    var buffer = ConnectionBuffer()
    init(connection: NWConnection, id: ObjectIdentifier, idleTimer: DispatchSourceTimer) {
        (self.connection, self.id, self.idleTimer) = (connection, id, idleTimer)
    }
}
