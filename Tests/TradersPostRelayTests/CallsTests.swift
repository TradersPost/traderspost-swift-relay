import AsyncHTTPClient
import Foundation
import HTTPTypes
import NIOConcurrencyHelpers
import NIOCore
import TradersPost
import XCTest

@testable import TradersPostRelay

final class CallsTests: RelayTestCase {
    func testOnlyAllowedCallsArePassedOn() async throws {
        let (app, fake) = try await start()
        let without = try await app.status("/v1/account")
        let invented = try await app.status("/hello", token: "invented")
        XCTAssertEqual([without, invented], [401, 401])
        let token = try await app.signIn()
        let target = "/v1/connection-accounts/abc/positions/BTC%2FUSD?cursor=a%2Fb&limit=5"
        let passed = try await app.send(target, token: token)
        XCTAssertEqual(passed.body.text("asked"), target)
        let before = fake.state.withLockedValue { $0.calls.count }
        for (method, path) in [
            (HTTPRequest.Method.post, "/v1/connection-accounts/abc/orders"), (.delete, "/v1/strategies/abc"),
            (.get, "/v1//evil"),
        ] {
            let answer = try await app.send(path, method: method, token: token)
            XCTAssertEqual(answer.status, 403, path)
            XCTAssertEqual(answer.body.text("code"), "not_allowed_here", path)
        }
        XCTAssertEqual(fake.state.withLockedValue { $0.calls.count }, before)
    }

    func testNoPatternLetsACallLeadElsewhere() async throws {
        let (app, fake) = try await start { $0.allowed = [Allowed(.get, ".*")] }
        let token = try await app.signIn()
        for path in [
            "/v1/../oauth/token", "/v1/a/..", "/v1/./a", "/v1/%2e%2e/oauth/token", "/v1/%2E%2E/x", "/v1/.%2e/x",
            "/v1/a%2f..%2fb", "/v1/a%5C..%5Cb", "/v1/a%2F.", #"/v1/a\..\b"#,
        ] {
            let answer = try await raw(app, "GET \(path) HTTP/1.1", token)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 403"), "\(path): \(answer.prefix(20))")
        }
        let fine = try await app.status("/v1/symbols/BRK.B", token: token)
        XCTAssertEqual(fine, 200)
        XCTAssertTrue(fake.to("/v1/symbols/BRK.B").count == 1)
    }

    /// As it is written, without a client that tidies it up.
    private func raw(_ app: App, _ line: String, _ token: String) async throws -> String {
        let url = try XCTUnwrap(URL(string: app.address))
        let (texts, heard) = AsyncStream<String>.makeStream()
        let channel = try await ClientConnection.open(port: try XCTUnwrap(url.port)) { heard.yield($0) }
        try await channel.writeAndFlush(
            ByteBuffer(string: "\(line)\r\nhost: x\r\nauthorization: Bearer \(token)\r\nconnection: close\r\n\r\n"))
        let first = try await within(.seconds(5)) { await texts.first { _ in true } }
        try? await channel.close()

        return first ?? ""
    }

    /// The connection is used before, and closed when the next call has arrived: some HTTP clients then send it again.
    func testACallIsSentOnceEvenWithoutAnAnswer() async throws {
        let (app, fake) = try await start { $0.allowed += [Allowed(.post, "/v1/orders")] }
        let token = try await app.signIn()
        for method in [HTTPRequest.Method.post, .get] {
            fake.set { $0.isSilent = false }
            _ = try await app.send("/v1/account", token: token)
            fake.set { $0.isSilent = true }
            let answer = try await app.send(
                "/v1/orders", method: method, token: token, more: ["idempotency-key": "one"],
                body: method == .post ? #"{"symbol":"AAPL"}"# : "")
            XCTAssertEqual(answer.status, 504)
            XCTAssertEqual(answer.body.text("code"), "no_answer")
        }
        let sent = fake.to("/v1/orders")
        XCTAssertEqual(sent.map(\.method), [.post, .get])
        XCTAssertEqual(sent.first?.headers[HTTPField.Name("idempotency-key")!], "one")
        XCTAssertEqual(sent.first?.body, #"{"symbol":"AAPL"}"#)
    }

    func testACallGoesOnWhenTheClientGivesUp() async throws {
        let (app, fake) = try await start()
        fake.set { $0.lasts = 30 }
        let token = try await app.signIn()
        fake.set { ($0.lasts, $0.takes) = (3600, .milliseconds(300)) }
        let call = Task { try await app.status("/v1/account", token: token) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        _ = await call.result
        _ = try await eventually("the call") { fake.to("/v1/account").first }
        let after = try await app.status("/v1/account", token: token)
        XCTAssertEqual(after, 200)
        XCTAssertEqual(fake.to("/oauth/token").count, 2)
    }

    func testCallsThatComeTogetherShareOneRenewal() async throws {
        let (app, fake) = try await start()
        fake.set { $0.lasts = 30 }
        let token = try await app.signIn()
        fake.set { $0.lasts = 3600 }
        let answers = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { try await app.status("/v1/account", token: token) } }

            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(answers, [200, 200, 200, 200, 200])
        XCTAssertEqual(fake.to("/oauth/token").count, 2)
        XCTAssertEqual(Set(fake.to("/v1/account").map { $0.headers[.authorization] }), ["Bearer access-2"])
    }

    func testNobodyIsSignedOutWhileTradersPostIsDown() async throws {
        let (app, fake) = try await start()
        fake.set { $0.lasts = 30 }
        let token = try await app.signIn()
        for (busy, silent) in [(true, false), (false, true)] {
            fake.set { ($0.isBusy, $0.isSilent) = (busy, silent) }
            for path in ["/hello", "/v1/account"] {
                let answer = try await app.send(path, token: token)
                XCTAssertEqual(answer.status, 503, path)
                XCTAssertEqual(answer.body.text("code"), "not_ready", path)
            }
        }
        fake.set { ($0.isBusy, $0.isSilent) = (false, false) }
        let after = try await app.status("/hello", token: token)
        XCTAssertEqual(after, 200)
    }

    func testASignInEndsWhenTheNewTokensWereLost() async throws {
        let (app, fake) = try await start()
        fake.set { $0.lasts = 30 }
        let token = try await app.signIn()
        fake.set { $0.losesTokens = true }
        let first = try await app.status("/v1/account", token: token)
        fake.set { $0.losesTokens = false }
        let second = try await app.status("/v1/account", token: token)
        XCTAssertEqual([first, second], [503, 401])
    }

    func testARefusedRenewalIsA401() async throws {
        for path in ["/hello", "/v1/account"] {
            let (app, fake) = try await start()
            fake.set { $0.lasts = 30 }
            let token = try await app.signIn()
            fake.set { $0.refreshTokens = [] }
            let answer = try await app.status(path, token: token)
            XCTAssertEqual(answer, 401, path)
        }
    }

    func testWhatTradersPostRefusesIsRefusedHereToo() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        fake.set { $0.isOver = true }
        for path in ["/hello", "/v1/account"] {
            let answer = try await app.send(path, token: token)
            XCTAssertEqual(answer.status, 401, path)
            XCTAssertEqual(answer.headers["content-type"], "application/problem+json", path)
        }
    }

    func testACallCanBeTooLarge() async throws {
        let (app, _) = try await start { $0.allowed += [Allowed(.post, "/v1/orders")] }
        let token = try await app.signIn()
        for (size, status) in [(1 << 20, 201), (1 << 20 + 1, 413)] {
            let sent = try await app.send(
                "/v1/orders", method: .post, token: token, body: String(repeating: "x", count: size))
            XCTAssertEqual(sent.status, status)
        }
    }

    func testAPageOfTheClientMayAsk() async throws {
        let (app, _) = try await start()
        let asked = try await app.send(
            "/v1/account", method: .options,
            more: ["access-control-request-method": "GET", "access-control-request-headers": "authorization"])
        XCTAssertEqual(asked.status, 204)
        XCTAssertEqual(asked.headers["access-control-allow-origin"], "*")
        XCTAssertEqual(asked.headers["access-control-allow-headers"], "authorization")
        let refused = try await app.send("/v1/account")
        XCTAssertEqual(refused.headers["access-control-allow-origin"], "*")
    }

    func testACallOfYourOwnCanHaveAPartThatChanges() async throws {
        let (app, _) = try await start()
        let token = try await app.signIn()
        let answer = try await app.send("/trades/t-1", token: token)
        XCTAssertEqual(answer.text, "t-1")
        let missing = try await app.send("/nothing", token: token)
        XCTAssertEqual(missing.status, 404)
        XCTAssertEqual(missing.body.text("code"), "not_found")
    }

    func testYourOwnCodeCanChangeOrRefuseAnOrder() async throws {
        let answered = NIOLockedValueBox<[Int?]>([])
        let (app, fake) = try await start { with in
            with.allowed += [Allowed(.post, "/v1/connection-accounts/[^/]+/orders")]
            with.before = { change in
                let body = String(decoding: change.body, as: UTF8.self)
                if body.contains("GME") { throw Refused(403, "not_this_one", "This app does not trade it.") }
                change.body = Data(body.replacingOccurrences(of: "100", with: "10").utf8)
            }
            with.after = { change in answered.withLockedValue { $0.append(change.status) } }
        }
        let token = try await app.signIn()
        let path = "/v1/connection-accounts/a/orders"
        let refused = try await app.send(path, method: .post, token: token, body: #"{"symbol":"GME"}"#)
        XCTAssertEqual([refused.body.text("code"), "\(refused.status)"], ["not_this_one", "403"])
        let sent = try await app.send(
            path, method: .post, token: token, body: #"{"symbol":"AAPL","quantity":"100"}"#)
        XCTAssertEqual(sent.status, 201)
        XCTAssertEqual(fake.to(path).map(\.body), [#"{"symbol":"AAPL","quantity":"10"}"#])
        XCTAssertEqual(answered.withLockedValue { $0 }, [201])
    }

    func testAConfigurationThatCannotWorkIsRefused() {
        var with = RelayConfiguration(
            name: "x", address: "http://localhost:1", clientAddresses: [], allowed: [Allowed(.get, "(")], scopes: [])
        XCTAssertThrowsError(try Relay(with))
        with.allowed = []
        (with.store, with.secret) = (MemoryStore(), "short")
        XCTAssertThrowsError(try Relay(with))
        with.secret = secret
        XCTAssertNoThrow(try Relay(with))
    }
}
