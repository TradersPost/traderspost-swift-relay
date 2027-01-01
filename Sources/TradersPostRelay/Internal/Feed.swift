import Foundation
import Logging
import NIOConcurrencyHelpers
import TradersPost

/// Keeps one connection to TradersPost open with the SDK, which signs on, connects again and renews. What comes on it goes to
/// the `Member`, just as it came.
struct Feed: Sendable {
    let endpoint: StreamEndpoint
    let signIns: SignIns
    let sessions: Sessions
    private let client: TradersPostClient
    /// The sign-in whose token this connection was opened with.
    private let using: NIOLockedValueBox<Session?>

    init(endpoint: StreamEndpoint, signIns: SignIns, sessions: Sessions) throws {
        let using = NIOLockedValueBox<Session?>(nil)
        self.endpoint = endpoint
        self.signIns = signIns
        self.sessions = sessions
        self.using = using
        client = try sessions.client {
            let (token, session) = try await signIns.token()
            using.withLockedValue { $0 = session }

            return token
        }
    }

    /// The SDK connects again by itself, and this does when the SDK gives up, such as when the sign-in it used is over.
    func keep(for member: Member) async {
        let log = sessions.app.logger
        var failures = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            var why = Closing.restart
            let stream = TradersPostStream(
                endpoint: endpoint, subscriptions: [], sessions: { [client] in try await client.streaming.open() },
                transport: Tap(transport: Self.transport, feed: self, member: member))
            do {
                for try await event in stream {
                    switch event {
                    case .message: break
                    case .reconnecting(let lost):
                        log.warning(
                            "The \(endpoint) connection to TradersPost was lost, and is made again: \(lost.cause)")
                        await member.lost(endpoint, .restart, waiting: false)
                    case .ended: why = .idle
                    }
                }
            } catch {
                if !Task.isCancelled {
                    log.warning("The \(endpoint) connection to TradersPost ended: \(error)")
                    await useAnother(after: error)
                }
            }
            await member.lost(endpoint, why)
            if started.duration(to: .now) > Times.longestWait { failures = 0 }
            try? await Task.sleep(for: min(Times.longestWait, .seconds(1 << min(failures, 5))))
            failures += 1
        }
    }

    /// Moves on to another device of the person when TradersPost does not take the sign-in of this one any more.
    private func useAnother(after error: any Error) async {
        guard let error = error as? TradersPostStreamError, let session = using.withLockedValue({ $0 }) else { return }
        if let refused = error.underlying as? TradersPostError, refused.kind == .authentication {
            await sessions.forget(session)
        } else if error.kind == .accessRemoved {
            await signIns.putLast(session)
        }
    }

    /// A ticket can be refused for many reasons, so this alone signs nobody out. The next try uses another sign-in.
    fileprivate func wasRefused() async {
        if let session = using.withLockedValue({ $0 }) { await signIns.putLast(session) }
    }

    #if canImport(Darwin)
        private static let transport: any StreamTransport = URLSessionStreamTransport()
    #else
        private static let transport: any StreamTransport = NIOStreamTransport()
    #endif
}

/// Opens the connections of the SDK, and listens in.
private struct Tap: StreamTransport {
    let transport: any StreamTransport
    let feed: Feed
    let member: Member

    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        do {
            let connection = TappedConnection(
                try await transport.connect(request), endpoint: feed.endpoint, member: member)
            await member.opened(connection)

            return connection
        } catch let refused as StreamHandshakeFailure where refused.status == 401 {
            await feed.wasRefused()
            throw refused
        }
    }
}

/// A connection to TradersPost that both use. The SDK gets what it needs to keep it, and the `Member` gets everything.
final class TappedConnection: StreamConnection {
    /// What the SDK keeps the connection with. It counts any of these as a sign of life, and its own ping brings one.
    private static let forTheSDK: Set<String> = ["hello", "reauthorized", "goodbye", "pong"]

    let endpoint: StreamEndpoint
    private let connection: any StreamConnection
    private let member: Member
    private let asking: AsyncStream<String>.Continuation
    private let sending: Task<Void, Never>

    init(_ connection: any StreamConnection, endpoint: StreamEndpoint, member: Member) {
        self.connection = connection
        self.endpoint = endpoint
        self.member = member
        let (asked, asking) = AsyncStream<String>.makeStream()
        self.asking = asking
        sending = Task {
            var turns = Turns()
            for await command in asked {
                await turns.next()
                try? await connection.send(command)
            }
        }
    }

    deinit { sending.cancel() }

    var negotiatedSubprotocol: String? { connection.negotiatedSubprotocol }

    func receive() async throws -> StreamFrame {
        while true {
            let frame = try await connection.receive()
            guard case .text(let text) = frame, let message = Frame(text.utf8), let type: String = message.read("type")
            else { return frame }
            await member.heard(type, message, text, on: self)
            if Self.forTheSDK.contains(type) { return frame }
        }
    }

    func send(_ text: String) async throws { try await connection.send(text) }

    func close(code: Int, reason: String) async {
        sending.cancel()
        await connection.close(code: code, reason: reason)
    }

    func ask(_ command: Frame) { asking.yield(String(decoding: command.bytes, as: UTF8.self)) }
    func ask(_ command: KeyValuePairs<String, any Encodable>) { ask(Frame(command)) }
}

/// TradersPost takes 20 commands at once on a connection, then 10 a second, and refuses the rest. So they go a little slower.
private struct Turns {
    private static let atOnce = 12
    private static let every = Duration.milliseconds(125)
    /// When the next one would go, had all of them gone one after the other.
    private var free = ContinuousClock.now

    mutating func next() async {
        let early = Self.every * (Self.atOnce - 1)
        if free - early > .now { try? await Task.sleep(until: free - early, clock: .continuous) }
        free = max(free, .now) + Self.every
    }
}

/// How a connection of a device ends, with the codes of TradersPost.
struct Closing: Equatable, Sendable {
    let code: UInt16
    let reason: String

    static let normal = Closing(code: 1000, reason: "")
    static let protocolError = Closing(code: 4400, reason: "protocol_error")
    static let sessionEnded = Closing(code: 4401, reason: "session_expired")
    static let removed = Closing(code: 4403, reason: "access_removed")
    static let idle = Closing(code: 4410, reason: "idle")
    static let restart = Closing(code: 4503, reason: "going_away")
    static let behind = Closing(code: 4509, reason: "slow_consumer")
}
