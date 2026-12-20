import Foundation
import Network

/// A control connection to one Yeelight device.
///
/// An actor rather than a class: the protocol requires correlating replies to
/// in-flight requests by id, and actor isolation gives that for free instead of
/// the lock-and-serial-queue arrangement a shared class would need.
///
/// ## Limits the protocol imposes
///
/// - A device accepts **at most 4 simultaneous TCP connections** and silently
///   refuses to answer beyond that. Always ``close()`` a connection you are
///   done with; an abandoned one keeps its slot until the device is power
///   cycled, which looks exactly like a broken light.
/// - Each connection has a quota of **60 commands per minute**. Anything that
///   animates must pace itself; see ``minimumCommandInterval``.
/// - `set_bright`, `set_ct_abx` and `set_rgb` are only accepted **while the
///   light is on**.
public actor YeelightConnection {

    /// Where the connection actually is.
    ///
    /// Recovery happens inside this actor, so without publishing it a caller
    /// cannot tell a live connection from one that dropped and is backing off —
    /// and every command in between fails with ``YeelightError/notConnected``
    /// for no visible reason.
    public enum Link: Sendable, Equatable {
        case disconnected
        case connecting
        case connected
        /// Dropped unexpectedly and retrying. `attempt` counts from 1.
        case reconnecting(attempt: Int, of: Int)
        /// Gave up. Only an explicit ``connect(timeout:)`` will try again.
        case failed(String)
    }

    /// Slowest safe cadence for repeated commands: 60 per minute per connection.
    public static let minimumCommandInterval: Duration = .seconds(1)

    /// Mutable only so ``learnCapabilities()`` can fill in a support list the
    /// device never advertised. Nothing else changes it.
    public private(set) var device: YeelightDevice

    private var connection: NWConnection?
    private var nextRequestID = 0
    private var pending: [Int: CheckedContinuation<[String], Error>] = [:]
    private var buffer = Data()

    private var stateContinuations: [UUID: AsyncStream<YeelightState>.Continuation] = [:]
    private var lastState = YeelightState()

    private var linkContinuations: [UUID: AsyncStream<Link>.Continuation] = [:]
    private var link: Link = .disconnected {
        didSet {
            guard link != oldValue else { return }
            for continuation in linkContinuations.values { continuation.yield(link) }
        }
    }

    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    /// Moves on with every ``close()`` — and so with every connect, which
    /// closes first. Anything that suspended under an older value has been
    /// superseded: it must neither publish a link state nor schedule a
    /// reconnect, or it overwrites the attempt that replaced it.
    private var generation = 0
    /// The connect currently waiting for the device, so ``close()`` can end
    /// it at once instead of leaving it to run into its deadline.
    private var inFlight: ConnectAttempt?
    /// The connection whose receive loop is running. A socket the device
    /// closed cleanly can still read `.ready`; only one that is also being
    /// read from is really connected, and only that one reports the next drop.
    private var receiving: NWConnection?
    /// False once `close()` has been called, so the teardown that follows is not
    /// mistaken for a drop worth recovering from.
    private var wantsConnection = false

    /// How long to wait for a reply before giving up.
    public var timeout: Duration = .seconds(5)

    /// Attempts to reconnect on its own after an unexpected drop, backing off
    /// between tries. Set to 0 to never reconnect. An explicit ``close()``
    /// always wins — it is treated as intent, not as a failure.
    public var maximumReconnectAttempts = 5

    /// The deadline the last ``connect(timeout:)`` was given, kept so that
    /// reconnecting after a drop waits exactly as long as the caller asked.
    private(set) var connectTimeout: Duration = .seconds(4)

    public init(device: YeelightDevice) {
        self.device = device
    }

    deinit {
        // An NWConnection lives until cancelled; dropping the reference alone
        // would leak one of the device's four slots.
        reconnectTask?.cancel()
        connection?.cancel()
    }

    // MARK: - Lifecycle

    public var isConnected: Bool {
        hasLiveConnection
    }

    private var hasLiveConnection: Bool {
        guard let connection, connection === receiving else { return false }
        return connection.state == .ready
    }

    /// Whether an `NWConnection` is held at all, ready or not. For tests: a
    /// failed attempt must leave this false, or it is still holding a slot.
    var holdsConnection: Bool {
        connection != nil
    }

    /// Opens the control connection.
    ///
    /// - Parameter timeout: how long to wait for the device to accept. An
    ///   unreachable host does not fail by itself: the connection sits in
    ///   `.preparing` or `.waiting` indefinitely (TCP's own `connectionTimeout`
    ///   does not reliably end `.waiting`), so without a deadline of our own
    ///   the caller would show "connecting" forever. A brief `.waiting` before
    ///   the deadline is tolerated — Wi-Fi often waits for a moment on wake.
    ///   Reconnecting after a drop uses the same value.
    /// - Throws: ``YeelightError/timeout`` when the deadline passes,
    ///   ``YeelightError/connectionFailed(_:)`` when the network gives up first.
    ///   Either way the half-open connection is cancelled, so a failed attempt
    ///   never keeps one of the device's four slots.
    ///   A connect that is superseded — by ``close()`` or another connect —
    ///   throws ``YeelightError/notConnected`` straight away and leaves the
    ///   link to whoever superseded it.
    public func connect(timeout: Duration = .seconds(4)) async throws {
        try await open(timeout: timeout, reconnecting: false)
    }

    /// - Parameter reconnecting: an attempt made by the backoff, whose failure
    ///   is not final — ``scheduleReconnect(reason:)`` decides what the link
    ///   says next, so publishing `.failed` in between would tell observers
    ///   the connection gave up when it has not.
    private func open(timeout: Duration, reconnecting: Bool) async throws {
        if hasLiveConnection { return }
        close()
        let generation = self.generation
        wantsConnection = true
        connectTimeout = timeout
        link = .connecting

        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = 5
            tcp.noDelay = true
        }

        let connection = NWConnection(
            host: NWEndpoint.Host(device.host),
            port: NWEndpoint.Port(integerLiteral: device.port),
            using: parameters
        )
        self.connection = connection

        let queue = DispatchQueue.global(qos: .userInitiated)
        // The state handler, the deadline and `close()` race; whichever is
        // first resolves the attempt, the others find it already resolved.
        let attempt = ConnectAttempt()
        inFlight = attempt
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                attempt.arm(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        attempt.resolve(.success(()))
                    case .failed(let error):
                        attempt.resolve(.failure(YeelightError.connectionFailed(error.localizedDescription)))
                    case .cancelled:
                        attempt.resolve(.failure(YeelightError.notConnected))
                    default:
                        // `.waiting` included: it is not a verdict, only the
                        // deadline is.
                        break
                    }
                }
                queue.asyncAfter(deadline: .now() + timeout.timeInterval) {
                    attempt.resolve(.failure(YeelightError.timeout))
                }
                connection.start(queue: queue)
            }
        } catch {
            if inFlight === attempt { inFlight = nil }
            guard self.generation == generation else {
                // Superseded: the socket is ours to release, the link is not
                // ours to touch.
                connection.stateUpdateHandler = nil
                connection.cancel()
                throw YeelightError.notConnected
            }
            abandon(connection, reason: error.localizedDescription, publish: !reconnecting)
            throw error
        }
        if inFlight === attempt { inFlight = nil }

        // `close()` or another `connect()` may have run while this one was
        // suspended; the connection that just became ready is then no longer
        // ours to keep.
        guard self.generation == generation, self.connection === connection else {
            connection.stateUpdateHandler = nil
            connection.cancel()
            throw YeelightError.notConnected
        }

        reconnectAttempt = 0
        link = .connected
        receiving = connection
        receiveLoop(on: connection)
    }

    /// Releases a connection that never made it to `.ready`.
    ///
    /// `.failed` and a missed deadline both leave the `NWConnection` alive
    /// until it is cancelled, and a live one holds a device slot whether or not
    /// it ever connected. The link only changes if this is still the current
    /// connection, so a stale attempt cannot overwrite a newer one's state.
    private func abandon(_ connection: NWConnection, reason: String, publish: Bool) {
        connection.stateUpdateHandler = nil
        connection.cancel()
        guard self.connection === connection else { return }
        self.connection = nil
        if publish { link = .failed(reason) }
    }

    /// Cancels the connection and releases the device slot it holds.
    ///
    /// Also cancels any pending reconnection: closing is an instruction, not a
    /// failure to recover from.
    public func close() {
        wantsConnection = false
        generation &+= 1
        link = .disconnected
        reconnectTask?.cancel()
        reconnectTask = nil
        // A connect still waiting for the device ends now, not at its deadline.
        inFlight?.resolve(.failure(YeelightError.notConnected))
        inFlight = nil
        receiving = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil

        for continuation in pending.values {
            continuation.resume(throwing: YeelightError.notConnected)
        }
        pending.removeAll()
        buffer.removeAll()
    }

    // MARK: - State

    /// Emits a merged snapshot every time the device reports a change.
    ///
    /// Notifications are partial, so each element is the full known state
    /// rather than only what changed.
    public func states() -> AsyncStream<YeelightState> {
        AsyncStream { continuation in
            let id = UUID()
            stateContinuations[id] = continuation
            continuation.yield(lastState)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id) }
            }
        }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations[id] = nil
    }

    /// Emits every time the connection's own state changes, starting with where
    /// it is now.
    public func links() -> AsyncStream<Link> {
        AsyncStream { continuation in
            let id = UUID()
            linkContinuations[id] = continuation
            continuation.yield(link)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeLinkContinuation(id) }
            }
        }
    }

    private func removeLinkContinuation(_ id: UUID) {
        linkContinuations[id] = nil
    }

    private func publish(_ update: YeelightState) {
        lastState = lastState.merging(update)
        for continuation in stateContinuations.values {
            continuation.yield(lastState)
        }
    }

    /// Reads the device's current state. Unsupported properties come back empty
    /// and are simply left `nil`.
    @discardableResult
    public func refreshState() async throws -> YeelightState {
        publish(YeelightState(properties: try await readProperties()))
        return lastState
    }

    /// One `get_prop` for everything the library knows how to read, keyed by
    /// property name. Values are kept verbatim, empty ones included: an empty
    /// answer is the device saying it does not have that property, which is
    /// information in itself.
    private func readProperties() async throws -> [String: String] {
        let names = YeelightProperty.allCases.map(\.rawValue)
        let values = try await send(.getProp, parameters: names.map { .string($0) })

        var properties: [String: String] = [:]
        for (name, value) in zip(names, values) {
            properties[name] = value
        }
        return properties
    }

    /// Works out what a hand-entered device can do, by asking it.
    ///
    /// Only devices found over SSDP carry a `support` list; one the user typed
    /// an IP for arrives with nothing, and every capability check then has to
    /// assume the best. This reads the properties the device actually answers
    /// and derives a list from them — see
    /// ``YeelightDevice/inferredSupport(fromProperties:)`` for what can and
    /// cannot be established that way.
    ///
    /// Does nothing for a device that already advertised its own list: a real
    /// advertisement always beats a guess. The state read on the way is
    /// published like any other, so calling this instead of ``refreshState()``
    /// costs nothing extra.
    ///
    /// - Returns: the support list now in force, empty if nothing was learned.
    @discardableResult
    public func learnCapabilities() async throws -> Set<String> {
        guard device.support.isEmpty else { return device.support }

        let properties = try await readProperties()
        publish(YeelightState(properties: properties))

        let inferred = YeelightDevice.inferredSupport(fromProperties: properties)
        guard !inferred.isEmpty else { return [] }
        device.support = inferred
        return inferred
    }

    // MARK: - Sending

    /// Sends a raw command and waits for the matching reply.
    ///
    /// Throws ``YeelightError/unsupportedMethod(_:)`` without touching the
    /// network when the device never advertised the method.
    /// - Returns: the strings of the device's `result` array, e.g. `["ok"]`.
    @discardableResult
    public func send(_ method: YeelightMethod, parameters: [CommandValue] = []) async throws -> [String] {
        guard device.supports(method) else {
            throw YeelightError.unsupportedMethod(method)
        }
        guard let connection, connection.state == .ready else {
            throw YeelightError.notConnected
        }

        nextRequestID += 1
        let id = nextRequestID

        let payload: [String: Any] = ["id": id,
                                      "method": method.rawValue,
                                      "params": parameters.map(\.jsonValue)]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8),
              let line = (text + "\r\n").data(using: .utf8) else {
            throw YeelightError.encodingFailed
        }

        return try await withThrowingTaskGroup(of: [String].self) { group in
            group.addTask { [timeout] in
                try await Task.sleep(for: timeout)
                throw YeelightError.timeout
            }
            group.addTask {
                try await self.awaitReply(id: id, sending: line, on: connection)
            }
            defer {
                group.cancelAll()
                // Release the request whatever happened. On the timeout path this
                // is what lets the group finish; on the success path the reply
                // already removed it and this does nothing. Removing without
                // resuming would leak the continuation instead.
                fail(id: id, with: .timeout)
            }
            guard let result = try await group.next() else { throw YeelightError.timeout }
            return result
        }
    }

    /// Waits for the reply to `id`, and **gives up when cancelled**.
    ///
    /// The cancellation handling is not a nicety. A continuation is not
    /// cancellation-aware by itself, and a task group waits for every child
    /// before it rethrows — so without this, a command that times out leaves this
    /// task parked forever and ``send(_:parameters:)`` never returns at all,
    /// which is strictly worse than the timeout it was supposed to report.
    private func awaitReply(id: Int, sending payload: Data, on connection: NWConnection) async throws -> [String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String], Error>) in
                // Cancellation can land before the body runs, in which case the
                // handler below has nothing to find yet.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                    guard let error else { return }
                    Task { await self?.fail(id: id, with: .connectionFailed(error.localizedDescription)) }
                })
            }
        } onCancel: {
            Task { [weak self] in await self?.fail(id: id, with: .timeout) }
        }
    }

    private func fail(id: Int, with error: YeelightError) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    // MARK: - Receiving

    private nonisolated func receiveLoop(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let error {
                Task { await self.handleDisconnect(of: connection, reason: error.localizedDescription) }
                return
            }
            if let data, !data.isEmpty {
                Task { await self.ingest(data) }
            }
            if isComplete {
                Task { await self.handleDisconnect(of: connection, reason: "closed by device") }
            } else {
                self.receiveLoop(on: connection)
            }
        }
    }

    private func handleDisconnect(of dropped: NWConnection, reason: String) {
        // A socket this actor already closed or replaced reports its end too;
        // that is not a drop of the current connection.
        guard connection === dropped else { return }
        // Released here rather than kept for the reconnect to replace: a
        // socket the device closed cleanly can still read `.ready`, and one
        // kept would pass for a live connection with nothing reading it.
        dropped.stateUpdateHandler = nil
        dropped.cancel()
        connection = nil
        receiving = nil
        buffer.removeAll()
        for continuation in pending.values {
            continuation.resume(throwing: YeelightError.connectionFailed(reason))
        }
        pending.removeAll()
        scheduleReconnect(reason: reason)
    }

    /// Reconnects with a linear backoff. Only one attempt is ever in flight.
    private func scheduleReconnect(reason: String) {
        guard wantsConnection, maximumReconnectAttempts > 0 else {
            link = .disconnected
            return
        }
        guard reconnectAttempt < maximumReconnectAttempts else {
            // Out of attempts. Saying so matters: nothing will retry on its own
            // from here, and a caller left believing it is connected will keep
            // issuing commands that quietly fail.
            link = .failed(reason)
            return
        }
        guard reconnectTask == nil else { return }

        reconnectAttempt += 1
        link = .reconnecting(attempt: reconnectAttempt, of: maximumReconnectAttempts)
        let delay = Duration.seconds(2 * reconnectAttempt)

        let generation = self.generation
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.finishReconnect(generation: generation)
        }
    }

    private func finishReconnect(generation: Int) async {
        // Closed or reconnected since this was scheduled: not ours any more,
        // and `reconnectTask` may already be a newer one.
        guard generation == self.generation else { return }
        reconnectTask = nil
        guard wantsConnection else { return }
        guard !hasLiveConnection else {
            // Already back, with a receive loop running. The link still says
            // `.reconnecting` and has to be told, or observers show a live
            // connection as recovering forever.
            reconnectAttempt = 0
            link = .connected
            return
        }

        do {
            try await open(timeout: connectTimeout, reconnecting: true)
        } catch {
            // The attempt's own `close()` moved the generation one on. Any
            // further and someone closed or connected in the meantime, and
            // the link is theirs.
            guard wantsConnection, self.generation == generation + 1 else { return }
            // A failure here does *not* land back in `handleDisconnect`: a
            // connect that never reaches `.ready` never arms the receive loop,
            // so without this the backoff stops silently after a single try.
            scheduleReconnect(reason: error.localizedDescription)
        }
    }

    private func ingest(_ data: Data) {
        buffer.append(data)

        // Messages are newline terminated but may arrive coalesced or split.
        while let range = buffer.range(of: Data("\r\n".utf8)) {
            let line = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            guard !line.isEmpty else { continue }
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }

        if let id = message["id"] as? Int, let continuation = pending.removeValue(forKey: id) {
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: YeelightError.deviceRejected(
                    code: error["code"] as? Int ?? -1,
                    message: error["message"] as? String ?? "unknown"
                ))
            } else {
                // Results are always an array of scalars; normalise to strings so
                // nothing untyped escapes the actor.
                let values = (message["result"] as? [Any] ?? []).map { value -> String in
                    if let text = value as? String { return text }
                    if let number = value as? NSNumber { return number.stringValue }
                    return ""
                }
                continuation.resume(returning: values)
            }
            return
        }

        // Unsolicited state change.
        if message["method"] as? String == "props",
           let params = message["params"] as? [String: Any] {
            var properties: [String: String] = [:]
            for (key, value) in params {
                properties[key] = String(describing: value)
            }
            publish(YeelightState(properties: properties))
        }
    }
}

private extension Duration {
    /// For `DispatchTime` arithmetic, which predates `Duration`.
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}

/// One connect waiting for its verdict: the device, the deadline or `close()`.
///
/// Resolves exactly once, whichever comes first, and also when the verdict
/// arrives before the continuation is armed.
private final class ConnectAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?

    func arm(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        guard let outcome else {
            self.continuation = continuation
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume(with: outcome)
    }

    func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
