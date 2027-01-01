import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOConcurrencyHelpers
import NIOCore
import ServiceLifecycle
import TradersPost

@testable import TradersPostRelay

let quiet: Logger = {
    var logger = Logger(label: "test")
    logger.logLevel = ProcessInfo.processInfo.environment["LOUD"] == nil ? .critical : .debug
    return logger
}()

/// What a call to the pretend TradersPost was.
struct Call: Sendable {
    let method: HTTPRequest.Method
    let target: String
    let headers: HTTPFields
    let body: String
    var path: Substring { target.prefix { $0 != "?" } }
}

/// A request with its connection, which this one sometimes closes.
struct FakeContext: RequestContext {
    var coreContext: CoreRequestContextStorage
    let channel: any Channel

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        channel = source.channel
    }
}

/// Answers as TradersPost does. Each sign-in and each renewal gives new tokens, and a refresh token works once.
final class FakeTradersPost: Sendable {
    struct State: Sendable {
        var calls: [Call] = []
        var sockets: [FakeSocket] = []
        var count = 0
        var refreshTokens: Set<String> = []
        /// How long a token lasts, in seconds.
        var lasts = 3600
        /// It closes the connection in place of an answer.
        var isSilent = false
        var isBusy = false
        var isOver = false
        /// It takes a renewal, and the answer is lost.
        var losesTokens = false
        /// How long it takes for a token.
        var takes = Duration.zero
        /// The tokens it no longer takes, for a streaming session and for a ticket.
        var refusedTokens: Set<String> = []
        var refusedTickets: Set<String> = []
        /// It refuses these symbols.
        var refusedSymbols: Set<String> = []
        var accounts = ["a"]
        /// The answer to the call that opens the live data.
        var odd: String?
    }

    let state = NIOLockedValueBox(State())
    let port: Int
    private let group: ServiceGroup
    private let running: Task<Void, any Error>

    var address: String { "http://127.0.0.1:\(port)" }

    init() async throws {
        let (ports, ready) = AsyncStream<Int>.makeStream()
        let front = NIOLockedValueBox<FakeTradersPost?>(nil)
        let responder = CallbackResponder<FakeContext> { request, context in
            guard let fake = front.withLockedValue({ $0 }) else { throw CancellationError() }

            return try await fake.respond(request, context)
        }
        let server = Application(
            responder: responder,
            server: .http1(
                configuration: .init(additionalChannelHandlers: [
                    UpgradeHandler(limits: .init(behind: 100_000, silent: .hours(1))) { request in
                        front.withLockedValue { $0 }?.connect(request) ?? .refused(.init(status: .badRequest), .init())
                    }
                ])),
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { ready.yield($0.localAddress?.port ?? 0) }, logger: quiet)
        let group = ServiceGroup(services: [server], logger: quiet)
        self.group = group
        running = Task { try await group.run() }
        port = await ports.first { _ in true } ?? 0
        front.withLockedValue { $0 = self }
    }

    /// In order. SwiftNIO crashes when a server is cut off while a connection comes in.
    func stop() async { await group.triggerGracefulShutdown() }

    func set(_ change: (inout State) -> Void) { state.withLockedValue { change(&$0) } }
    func to(_ path: String) -> [Call] { state.withLockedValue { $0.calls.filter { $0.path == path } } }

    private func respond(_ request: Request, _ context: FakeContext) async throws -> Response {
        let body = String(buffer: try await request.body.collect(upTo: 1 << 22))
        let call = Call(method: request.method, target: request.head.path ?? "", headers: request.headers, body: body)
        set { $0.calls.append(call) }
        if call.path == "/oauth/token" { try await Task.sleep(for: state.withLockedValue { $0.takes }) }
        guard let (status, answer) = state.withLockedValue({ self.answer(call, &$0) }) else {
            try await context.channel.close()

            return Response(status: .ok)
        }

        return Response(
            status: .init(code: status),
            headers: [.contentType: status >= 400 ? "application/problem+json" : "application/json"],
            body: .init(byteBuffer: ByteBuffer(string: answer)))
    }

    /// Nil when there is no answer.
    private func answer(_ call: Call, _ state: inout State) -> (Int, String)? {
        let form = fields(call.body)
        let isRenewal = form["grant_type"] == "refresh_token"
        let token = String((call.headers[.authorization] ?? "").dropFirst("Bearer ".count))
        let over = #"{"type":"about:blank","title":"Unauthorized","status":401,"code":"unauthorized","detail":"Over."}"#
        switch call.path {
        case "/.well-known/oauth-authorization-server":
            return (
                200,
                """
                {"issuer": "\(address)", "authorization_endpoint": "\(address)/oauth/authorize",
                "token_endpoint": "\(address)/oauth/token", "registration_endpoint": "\(address)/oauth/register",
                "revocation_endpoint": "\(address)/oauth/revoke"}
                """
            )
        case "/oauth/register": return (201, #"{"client_id": "tp-app"}"#)
        case "/oauth/revoke": return (200, "{}")
        case _ where state.isSilent && (isRenewal || call.path != "/oauth/token"): return nil
        case "/oauth/token" where isRenewal && state.isBusy: return (429, #"{"error": "temporarily_unavailable"}"#)
        case "/oauth/token" where isRenewal && !state.refreshTokens.contains(form["refresh_token"] ?? ""):
            return (400, #"{"error": "invalid_grant"}"#)
        case "/oauth/token":
            state.refreshTokens.remove(form["refresh_token"] ?? "")
            state.count += 1
            let number = state.count
            state.refreshTokens.insert("refresh-\(number)")
            guard !state.losesTokens else { return nil }

            return (
                200,
                """
                {"access_token": "access-\(number)", "refresh_token": "refresh-\(number)", "token_type": "Bearer",
                "expires_in": \(state.lasts), "scope": "read:account"}
                """
            )
        case _ where state.isOver: return (401, over)
        case "/v1/account": return (200, Self.account)
        case "/v1/streaming/sessions":
            guard !state.refusedTokens.contains(token) else { return (401, over) }
            if let odd = state.odd { return (201, odd) }
            let endpoints = ["market", "trading"].map {
                let at = "ws://127.0.0.1:\(port)/\($0)"
                return #""\#($0)": {"url": "\#(at)", "ticket": "\#(token)", "expires_at": "2099-01-01T00:00:00Z"}"#
            }

            return (
                201,
                """
                {"subprotocol": "traderspost.v1", "endpoints": {\(endpoints.joined(separator: ","))}, "accounts": [],
                "extra": 1.10, "limits": {"max_connections": 2, "max_subscriptions": 25, "max_symbols": 100,
                "max_message_bytes": 16384}}
                """
            )
        case _ where call.path.hasSuffix("/orders") && call.method == .post: return (201, #"{"order": {"id": "o1"}}"#)
        default: return (200, String(decoding: encoded(["asked": call.target]), as: UTF8.self))
        }
    }

    static let account = """
        {"id": "00000000-0000-4000-b000-000000000001", "name": "Test account", "status": "paid",
        "timezone": "America/New_York", "is_active": true}
        """

    // MARK: Live data

    private func connect(_ request: HTTPRequest) -> UpgradeHandler.Decision {
        let token = String((request.headerFields[.authorization] ?? "").dropFirst("Bearer ".count))
        guard state.withLockedValue({ !$0.refusedTickets.contains(token) }) else {
            return .refused(.init(status: .unauthorized), ByteBuffer())
        }

        return .accepted(subprotocol: "traderspost.v1") { socket in
            let one = FakeSocket(socket, endpoint: String((request.path ?? "").dropFirst()), token: token)
            let (accounts, refused) = self.state.withLockedValue { ($0.accounts, $0.refusedSymbols) }
            Task { await one.run(accounts: accounts, refusing: refused) { self.set { $0.sockets.append(one) } } }
        }
    }

    func sockets(_ endpoint: String) -> [FakeSocket] {
        state.withLockedValue { $0.sockets.filter { $0.endpoint == endpoint } }
    }

    /// The connection of an endpoint that came as number `n`, from 1.
    func socket(_ endpoint: String, _ n: Int = 1) async throws -> FakeSocket {
        try await eventually("connection \(n) to \(endpoint)") {
            let all = self.sockets(endpoint)

            return all.count >= n ? all[n - 1] : nil
        }
    }
}

/// A connection to the pretend TradersPost.
final class FakeSocket: Sendable {
    let endpoint: String
    let token: String
    private let socket: Socket
    private let asked = NIOLockedValueBox<[Message]>([])
    private let count = NIOLockedValueBox(0)
    let isOver = NIOLockedValueBox(false)

    init(_ socket: Socket, endpoint: String, token: String) {
        self.socket = socket
        self.endpoint = endpoint
        self.token = token
    }

    func run(accounts: [String], refusing refused: Set<String>, _ ready: () -> Void) async {
        let known = accounts.map { ["connection_account_id": $0, "mode": "paper"] }
        say([
            "type": "hello", "protocol": "traderspost.stream.v1", "session_id": "theirs",
            "expires_at": "2099-01-01T00:00:00Z", "ts": "2026-01-01T00:00:00Z", "accounts": .of(known), "sources": [],
        ])
        ready()
        for await bytes in socket.messages {
            guard var message = Message(String(buffer: bytes)) else { continue }
            if message.text("op") == "subscribe" {
                if !refused.isDisjoint(with: message.texts("symbols")) {
                    say(["type": "error", "id": message["id"], "code": "not_found", "message": "No such symbol."])
                    continue
                }
                let id = count.withLockedValue { value in
                    value += 1
                    return "theirs-\(value)"
                }
                message["given"] = .string(id)
                say([
                    "type": "subscribed", "id": message["id"], "subscription_id": .string(id),
                    "channels": message["channels"], "accounts": [], "sources": [], "ts": "2026-01-01T00:00:00Z",
                ])
            }
            if message.text("op") == "ping" { say(["type": "pong", "ts": "2026-01-01T00:00:00Z"]) }
            asked.withLockedValue { [message] in $0.append(message) }
        }
        isOver.withLockedValue { $0 = true }
    }

    func say(_ message: Message) { say(message.json) }
    func say(_ text: String) { socket.send(ByteBuffer(string: text)) }
    func end(_ why: Closing) { socket.end(why) }

    /// The next command of a kind that the server sends.
    func next(_ op: String) async throws -> Message {
        try await eventually("the command \(op)") {
            self.asked.withLockedValue { all in
                all.firstIndex { $0.text("op") == op }.map { all.remove(at: $0) }
            }
        }
    }

    func all(_ op: String) -> [Message] { asked.withLockedValue { $0.filter { $0.text("op") == op } } }

    func over() async throws { _ = try await eventually("the end") { self.isOver.withLockedValue { $0 } ? true : nil } }
}
