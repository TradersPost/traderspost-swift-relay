import AsyncHTTPClient
import Foundation
import HTTPTypes
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ServiceLifecycle
import TradersPost
import XCTest

@testable import TradersPostRelay

let clientAddress = "com.example.app://signed-in"
let verifier = String(repeating: "v", count: 43)
let secret = "0123456789abcdef0123456789abcdef"
let allowed = [
    Allowed(.get, "/v1(/[A-Za-z0-9%][A-Za-z0-9._~:=!%-]*)+"),
    Allowed(.post, "/v1/streaming/sessions"),
]
let scopes: [Scope] = [.readAccount, .readTrading, .writeTradingPaper, .streamMarket, .streamTrading]

/// A JSON object in a test.
struct Message: ExpressibleByDictionaryLiteral, Sendable {
    var fields: [String: JSONValue]

    init(dictionaryLiteral all: (String, JSONValue)...) { fields = Dictionary(all) { first, _ in first } }
    init?(_ text: String) {
        guard let all = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) else { return nil }
        fields = all
    }

    subscript(name: String) -> JSONValue {
        get { fields[name] ?? .null }
        set { fields[name] = newValue }
    }
    func text(_ name: String) -> String? { if case .string(let text)? = fields[name] { text } else { nil } }
    func number(_ name: String) -> Int? { if case .int(let number)? = fields[name] { number } else { nil } }
    func texts(_ name: String) -> [String] {
        guard case .array(let all)? = fields[name] else { return [] }

        return all.compactMap { if case .string(let text) = $0 { text } else { nil } }
    }
    var json: String { String(decoding: (try? JSONEncoder().encode(fields)) ?? Data(), as: UTF8.self) }
}

extension JSONValue {
    static func of(_ all: [[String: String]]) -> JSONValue {
        .array(all.map { .dictionary($0.mapValues { .string($0) }) })
    }
}

struct NeverHappened: Error, CustomStringConvertible {
    let description: String
}

/// Waits up to 5 seconds.
func eventually<Value>(_ what: String, _ look: () async throws -> Value?) async throws -> Value {
    for _ in 0..<500 {
        if let value = try await look() { return value }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw NeverHappened(description: "There was never \(what).")
}

func unwrap<Value>(_ value: Value?) async throws -> Value { try XCTUnwrap(value) }

func order(_ subscriptions: JSONValue...) -> Message {
    [
        "type": "order", "subscriptions": .array(subscriptions), "channel": "orders", "event": "filled", "seq": 70,
        "context": ["connection_account_id": "a", "mode": "paper"], "data": [:],
    ]
}

func snapshot(_ subscription: JSONValue, reason: JSONValue, part: JSONValue = 1, parts: JSONValue = 1) -> Message {
    [
        "type": "snapshot", "subscriptions": [subscription], "channel": "orders", "reason": reason, "seq": 9,
        "context": ["connection_account_id": "a", "mode": "paper"], "part": part, "parts": parts,
        "data": ["orders": []],
    ]
}

/// One process of the app, and its client. Those with the same store and secret share the sign-ins.
final class App: Sendable {
    let fake: FakeTradersPost
    let relay: Relay
    let address: String
    private let group: ServiceGroup
    private let running: Task<Void, any Error>
    private static let http = HTTPClient(
        eventLoopGroupProvider: .singleton, configuration: .init(redirectConfiguration: .disallow))

    init(_ fake: FakeTradersPost, _ change: (inout RelayConfiguration) -> Void = { _ in }) async throws {
        self.fake = fake
        let port = try await freePort()
        address = "http://127.0.0.1:\(port)"
        var configuration = RelayConfiguration(
            name: "test", api: fake.address, address: address, clientAddresses: [clientAddress, "http://localhost/"],
            allowed: allowed, scopes: scopes)
        configuration.logger = quiet
        // Many devices of the tests are not there any more when the server says goodbye.
        configuration.times.closing = .milliseconds(200)
        change(&configuration)
        relay = try Relay(configuration)
        relay.handle(.get, "/hello") { _, _, person in ["hello": try await person.client.account.get().name] }
        relay.handle(.get, "/trades/{id}") { _, context, _ in try context.parameters.require("id") }
        let (ready, isReady) = AsyncStream<Void>.makeStream()
        let service = relay.service(port: port) { _ in isReady.finish() }
        let group = ServiceGroup(services: [service], logger: quiet)
        self.group = group
        running = Task { try await group.run() }
        for await _ in ready {}
    }

    /// Stops it in order, and waits until it is over.
    func stop() async {
        await group.triggerGracefulShutdown()
        _ = await running.result
    }

    struct Answer {
        let status: Int
        let headers: [String: String]
        let text: String
        var body: Message { Message(text) ?? [:] }
        var query: [String: String] {
            let items = URLComponents(string: headers["location"] ?? "")?.queryItems ?? []

            return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        }
    }

    func send(
        _ target: String, method: HTTPRequest.Method = .get, token: String? = nil, more: [String: String] = [:],
        body: String = ""
    ) async throws -> Answer {
        var request = HTTPClientRequest(url: address + target)
        request.method = .init(rawValue: method.rawValue)
        for (name, value) in more { request.headers.add(name: name, value: value) }
        if let token { request.headers.add(name: "authorization", value: "Bearer \(token)") }
        if !body.isEmpty { request.body = .bytes(ByteBuffer(string: body)) }
        let answer = try await Self.http.execute(request, timeout: .seconds(20))
        let text = String(buffer: try await answer.body.collect(upTo: 1 << 24))
        let headers = Dictionary(answer.headers.map { ($0.name.lowercased(), $0.value) }) { first, _ in first }

        return Answer(status: Int(answer.status.code), headers: headers, text: text)
    }

    func status(_ target: String, method: HTTPRequest.Method = .get, token: String? = nil) async throws -> Int {
        try await send(target, method: method, token: token).status
    }

    func post(_ path: String, _ form: [String: String]) async throws -> Answer {
        try await send(path, method: .post, body: encode(form))
    }

    func ask(_ address: String = clientAddress, scope: String = "read:account") async throws -> Answer {
        let asked = [
            "redirect_uri": address, "state": "mine", "scope": scope, "code_challenge_method": "S256",
            "code_challenge": OAuth.codeChallenge(verifier),
        ]

        return try await send("/oauth/authorize?\(encode(asked))")
    }

    func comeBack(_ answer: [String: String], to asked: Answer? = nil) async throws -> Answer {
        let asked = if let asked { asked } else { try await ask() }
        var answer = answer
        answer["state"] = asked.query["state"]
        answer["iss"] = fake.address

        return try await send("/oauth/back?\(encode(answer))")
    }

    func take(_ code: String?, verifier: String = verifier) async throws -> Answer {
        try await post("/oauth/token", ["code": code ?? "", "redirect_uri": clientAddress, "code_verifier": verifier])
    }

    func signIn() async throws -> String {
        let code = try await comeBack(["code": "tp-code"]).query["code"]
        let answer = try await take(code)

        return try XCTUnwrap(answer.body.text("access_token"), answer.text)
    }

    private func encode(_ fields: [String: String]) -> String {
        fields.map { "\(escape($0))=\(escape($1))" }.joined(separator: "&")
    }

    // MARK: Live data

    typealias Ticket = (url: String, ticket: String)

    func open(_ token: String) async throws -> [String: Ticket] {
        let answer = try await send("/v1/streaming/sessions", method: .post, token: token, body: "{}")
        XCTAssertEqual(answer.status, 201, answer.text)
        guard case .dictionary(let endpoints) = answer.body["endpoints"] else { return [:] }

        return endpoints.compactMapValues { one in
            guard case .dictionary(let fields) = one, case .string(let url)? = fields["url"],
                case .string(let ticket)? = fields["ticket"]
            else { return nil }

            return (url, ticket)
        }
    }

    func phone(_ token: String, _ endpoint: String) async throws -> Phone {
        let ticket = try await open(token)[endpoint]
        let phone = try await Phone(XCTUnwrap(ticket))
        let hello = try await phone.next()
        XCTAssertEqual(hello.text("type"), "hello")
        XCTAssertNotEqual(hello.text("session_id"), "theirs")

        return phone
    }
}

/// A device with the client of the app.
final class Phone: Sendable {
    private let connection: any StreamConnection

    init(_ ticket: App.Ticket) async throws {
        #if canImport(Darwin)
            let transport = URLSessionStreamTransport()
        #else
            let transport = NIOStreamTransport()
        #endif
        connection = try await transport.connect(
            StreamConnectRequest(
                url: XCTUnwrap(URL(string: ticket.url)), subprotocol: "traderspost.v1", ticket: ticket.ticket))
    }

    func next() async throws -> Message {
        let frame = try await within(.seconds(5)) { [connection] in try await connection.receive() }
        guard case .text(let text) = frame, let message = Message(text) else {
            throw NeverHappened(description: "The device got no message: \(frame)")
        }

        return message
    }

    func ask(_ command: Message) async throws { try await connection.send(command.json) }

    func subscribe(_ command: Message) async throws -> String {
        var command = command
        (command["op"], command["id"]) = ("subscribe", "mine")
        try await ask(command)
        let answer = try await next()
        XCTAssertEqual(answer.text("type"), "subscribed", answer.json)
        XCTAssertEqual(answer.text("id"), "mine")

        return try XCTUnwrap(answer.text("subscription_id"))
    }

    func quotes(_ symbols: JSONValue...) async throws -> String {
        try await subscribe(["channels": ["quotes"], "symbols": .array(symbols)])
    }

    /// Reads until the end, and says with which code.
    func closed() async throws -> Int? {
        try await within(.seconds(5)) { [connection] in
            while true {
                if case .closed(let code, _) = try await connection.receive() { return code }
            }
        }
    }

    func hangUp() async { await connection.close(code: 1000, reason: "") }
}

private func freePort() async throws -> Int {
    let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).bind(
        host: "127.0.0.1", port: 0
    )
    .get()
    let port = server.localAddress?.port ?? 0
    try await server.close()

    return port
}

/// A test with the pretend TradersPost and the processes that it starts. All of them end with it.
class RelayTestCase: XCTestCase {
    private let started = NIOLockedValueBox<(fakes: [FakeTradersPost], apps: [App])>(([], []))

    func fake() async throws -> FakeTradersPost {
        let fake = try await FakeTradersPost()
        started.withLockedValue { $0.fakes.append(fake) }

        return fake
    }

    func process(
        _ fake: FakeTradersPost, _ change: (inout RelayConfiguration) -> Void = { _ in }
    ) async throws -> App {
        let app = try await App(fake, change)
        started.withLockedValue { $0.apps.append(app) }

        return app
    }

    func process(_ fake: FakeTradersPost, _ store: any Store, _ secret: String = secret) async throws -> App {
        try await process(fake) { ($0.store, $0.secret) = (store, secret) }
    }

    func start(_ change: (inout RelayConfiguration) -> Void = { _ in }) async throws -> (App, FakeTradersPost) {
        let fake = try await fake()

        return (try await process(fake, change), fake)
    }

    override func tearDown() async throws {
        let (fakes, apps) = started.withLockedValue { $0 }
        await withTaskGroup(of: Void.self) { group in
            for app in apps { group.addTask { await app.stop() } }
        }
        for fake in fakes { await fake.stop() }
    }
}
