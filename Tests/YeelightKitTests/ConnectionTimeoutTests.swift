import XCTest
import Network
@testable import YeelightKit

/// An unreachable host never fails on its own: the connection sits in
/// `.preparing`/`.waiting` and, without a deadline, `connect()` never returns.
final class ConnectionTimeoutTests: XCTestCase {

    /// A private address nothing answers on, so the SYN is simply dropped.
    private let unreachable = YeelightDevice(id: "nowhere", host: "10.255.255.1", port: 55443)

    func testConnectTimesOutOnUnreachableHost() async {
        let connection = YeelightConnection(device: unreachable)
        let clock = ContinuousClock()
        let start = clock.now

        do {
            try await connection.connect(timeout: .seconds(1))
            XCTFail("expected a timeout")
        } catch YeelightError.timeout {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertLessThan(clock.now - start, .seconds(3))
    }

    func testTimeoutCancelsConnection() async {
        let connection = YeelightConnection(device: unreachable)
        try? await connection.connect(timeout: .seconds(1))

        let holdsConnection = await connection.holdsConnection
        XCTAssertFalse(holdsConnection, "a timed-out connection must be released, not kept")
        let isConnected = await connection.isConnected
        XCTAssertFalse(isConnected)

        var links = await connection.links().makeAsyncIterator()
        let link = await links.next()
        XCTAssertNotEqual(link, .connected)
        XCTAssertNotEqual(link, .connecting)
    }

    func testReconnectUsesTheSameTimeout() async {
        let connection = YeelightConnection(device: unreachable)
        try? await connection.connect(timeout: .seconds(1))
        let timeout = await connection.connectTimeout
        XCTAssertEqual(timeout, .seconds(1))
    }

    /// `close()` is an instruction: a connect still waiting for the device
    /// ends with it, not at its own deadline ten seconds later.
    func testCloseDuringConnectEndsItPromptly() async throws {
        let connection = YeelightConnection(device: unreachable)
        let attempt = Task { try await connection.connect(timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))

        let clock = ContinuousClock()
        let start = clock.now
        await connection.close()
        do {
            try await attempt.value
            XCTFail("expected the close to end the connect")
        } catch YeelightError.notConnected {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertLessThan(clock.now - start, .seconds(1))

        let holdsConnection = await connection.holdsConnection
        XCTAssertFalse(holdsConnection)
        var links = await connection.links().makeAsyncIterator()
        let link = await links.next()
        XCTAssertEqual(link, .disconnected, "a superseded attempt must not report a failure")
    }

    /// A connect replaced by a newer one gives up at once and leaves the link
    /// to the newer one, rather than reporting `.failed` over an attempt that
    /// is still in progress.
    func testSupersededConnectLeavesLinkAlone() async throws {
        let connection = YeelightConnection(device: unreachable)
        let first = Task { try await connection.connect(timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))

        let clock = ContinuousClock()
        let start = clock.now
        let second = Task { try await connection.connect(timeout: .seconds(10)) }
        do {
            try await first.value
            XCTFail("expected the first connect to be superseded")
        } catch YeelightError.notConnected {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertLessThan(clock.now - start, .seconds(1))

        var links = await connection.links().makeAsyncIterator()
        let link = await links.next()
        XCTAssertEqual(link, .connecting, "the second attempt is still the one in progress")
        let holdsConnection = await connection.holdsConnection
        XCTAssertTrue(holdsConnection, "the second attempt's socket is not the first one's to cancel")

        await connection.close()
        do {
            try await second.value
            XCTFail("expected the close to end the second connect")
        } catch YeelightError.notConnected {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// A device that closes the socket cleanly must not leave a `.ready`
    /// socket behind that passes for a live connection: the drop releases it,
    /// the link says so, and the backoff brings a real connection back.
    func testCleanCloseByDeviceIsADrop() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let accepted = AcceptCounter()
        listener.newConnectionHandler = { incoming in
            incoming.start(queue: .global())
            // Only the first: the reconnect is meant to stay up.
            if accepted.next() == 1 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { incoming.cancel() }
            }
        }
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port) }
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        var ports = ready.makeAsyncIterator()
        let maybePort = await ports.next()
        let port = try XCTUnwrap(maybePort)

        let connection = YeelightConnection(device: YeelightDevice(id: "local", host: "127.0.0.1", port: port))
        try await connection.connect(timeout: .seconds(2))
        var links = await connection.links().makeAsyncIterator()
        let first = await links.next()
        XCTAssertEqual(first, .connected)

        let dropped = await links.next()
        XCTAssertEqual(dropped, .reconnecting(attempt: 1, of: 5))
        let holdsConnection = await connection.holdsConnection
        XCTAssertFalse(holdsConnection, "the dropped socket must be released, not kept for later")
        let isConnected = await connection.isConnected
        XCTAssertFalse(isConnected)

        // The backoff's own attempt: through connecting, back to connected.
        var next = await links.next()
        while let link = next, link != .connected {
            XCTAssertFalse({ if case .failed = link { return true } else { return false } }())
            next = await links.next()
        }
        let reconnected = await connection.isConnected
        XCTAssertTrue(reconnected)
        await connection.close()
    }
}

/// Counts accepted sockets across the listener's queue.
private final class AcceptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
