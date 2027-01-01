import Foundation
import NIOConcurrencyHelpers
import NIOCore
import TradersPost
import XCTest

@testable import TradersPostRelay

/// What your own code heard.
final class Heard: Sendable {
    private let all = NIOLockedValueBox<[StreamMessage]>([])

    func add(_ message: StreamMessage) { all.withLockedValue { $0.append(message) } }

    func next() async throws -> StreamMessage {
        try await eventually("a message for your own code") {
            self.all.withLockedValue { $0.isEmpty ? nil : $0.removeFirst() }
        }
    }

    /// An order or a quote of the tests has too little in it for the SDK, which then says what it was.
    func nextType() async throws -> String {
        switch try await next() {
        case .unknown(let message): message.type ?? ""
        case .snapshot: "snapshot"
        case .order: "order"
        default: "something else"
        }
    }
}

func yourCode(_ heard: Heard?) -> (inout RelayConfiguration) -> Void {
    { with in
        with.alwaysOn = true
        with.start = { person in
            await person.subscribe(.trading, .ordersAndPositions())
            await person.subscribe(.market, .quotes(["AAPL"]))
        }
        with.happened = { _, message in
            guard let heard else { throw NeverHappened(description: "your code is wrong") }
            heard.add(message)
        }
    }
}

final class LiveTests: RelayTestCase {
    func testDevicesShareOneConnectionAndGetOnlyTheirOwn() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        let two = try await app.phone(app.signIn(), "market")
        let first = try await one.quotes("AAPL")
        let second = try await two.quotes("MSFT")
        let up = try await fake.socket("market")
        let aapl = try await up.next("subscribe")["given"]
        let msft = try await up.next("subscribe")["given"]
        up.say(["type": "quote", "subscriptions": [msft], "data": "msft"])
        up.say(["type": "quote", "subscriptions": [aapl], "data": "aapl"])
        up.say(["type": "quote", "subscriptions": [aapl, msft], "data": "both"])
        for (phone, data, id) in [
            (one, "aapl", first), (one, "both", first), (two, "msft", second), (two, "both", second),
        ] {
            let got = try await phone.next()
            XCTAssertEqual(got.text("data"), data)
            XCTAssertEqual(got.texts("subscriptions"), [id])
        }
        XCTAssertEqual(fake.sockets("market").count, 1)
    }

    func testADeviceGetsNumbersWithoutTheGapsOfOthers() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "trading")
        let two = try await app.phone(app.signIn(), "trading")
        _ = try await one.subscribe(["channels": ["orders"]])
        _ = try await two.subscribe(["channels": ["orders"]])
        let up = try await fake.socket("trading")
        let first = try await up.next("subscribe")["given"]
        let second = try await up.next("subscribe")["given"]
        for message in [
            order(first), order(second), order(first), snapshot(first, reason: "subscribe", part: 1, parts: 2),
            snapshot(first, reason: "subscribe", part: 2, parts: 2),
        ] { up.say(message) }
        for number in [1, 2, 3, 3] {
            let got = try await one.next()
            XCTAssertEqual(got.number("seq"), number)
        }
        let got = try await two.next()
        XCTAssertEqual(got.number("seq"), 1)
    }

    func testAResyncBringsASnapshotToThatDeviceAlone() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "trading")
        let id = try await one.subscribe(["channels": ["orders"]])
        let up = try await fake.socket("trading")
        let before = try await up.next("subscribe")
        try await one.ask(["op": "resync", "id": "r", "subscription_id": .string(id)])
        let again = try await up.next("subscribe")
        let ended = try await up.next("unsubscribe")
        XCTAssertEqual(ended["subscription_id"], before["given"])
        // Each snapshot keeps its own reason, but for the one that was asked for.
        for (reason, seen) in [
            ("subscribe", "client_requested"), ("upstream_reconnected", "upstream_reconnected"),
            ("access_changed", "access_changed"),
        ] {
            up.say(snapshot(again["given"], reason: .string(reason)))
            let got = try await one.next()
            XCTAssertEqual(got.text("reason"), seen)
            XCTAssertEqual(got.texts("subscriptions"), [id])
        }
        try await one.ask(["op": "resync", "id": "r2", "subscription_id": .string(id)])
        let refused = try await one.next()
        XCTAssertEqual([refused.text("code"), refused.text("id")], ["rate_limited", "r2"])
    }

    func testARefusedSubscriptionIsToldAndTheConnectionStays() async throws {
        let (app, fake) = try await start()
        fake.set { $0.refusedSymbols = ["NOPE"] }
        let one = try await app.phone(app.signIn(), "market")
        // The only one there is, twice.
        for id in ["a", "b"] {
            try await one.ask(["op": "subscribe", "id": .string(id), "channels": ["quotes"], "symbols": ["NOPE"]])
            let refused = try await one.next()
            XCTAssertEqual(refused.text("type"), "error")
            XCTAssertEqual(refused.text("id"), id)
        }
        _ = try await one.quotes("AAPL")
        try await one.ask(["op": "ping", "id": "p"])
        let pong = try await one.next()
        XCTAssertEqual(pong.text("type"), "pong")
        XCTAssertEqual(fake.sockets("market").count, 1)
    }

    func testARefusalOfYourOwnCodeDisturbsNobody() async throws {
        let (app, fake) = try await start {
            yourCode(nil)(&$0)
            $0.start = { await $0.subscribe(.market, .quotes(["NOPE"])) }
        }
        fake.set { $0.refusedSymbols = ["NOPE"] }
        let one = try await app.phone(app.signIn(), "market")
        _ = try await one.quotes("AAPL")
        XCTAssertEqual(fake.sockets("market").count, 1)
    }

    func testWhatADeviceAsksWronglyIsRefused() async throws {
        let (app, _) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        let asked: [(Message, String)] = [
            (["op": "subscribe", "id": "x", "channels": ["quotes"]], "validation_failed"),
            (["op": "subscribe", "id": "x", "channels": ["bars"], "symbols": ["A"]], "validation_failed"),
            (["op": "unsubscribe", "id": "x", "subscription_id": "sub-99"], "not_found"),
            (["op": "modify", "id": "x", "subscription_id": "sub-99"], "invalid_command"),
        ]
        for (command, code) in asked {
            try await one.ask(command)
            let refused = try await one.next()
            XCTAssertEqual([refused.text("code"), refused.text("id")], [code, "x"])
        }
        try await one.ask(["op": "subscribe", "symbols": 5])
        let code = try await one.closed()
        XCTAssertEqual(code, 4400)
    }

    func testASubscriptionGoesOnAsTheDeviceAskedIt() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        let asked: Message = [
            "channels": ["quotes", "bars"], "symbols": ["AAPL"], "timeframe": "1m", "session": "extended",
            "accounts": ["a", ["connection_account_id": "b", "mode": "live"]], "sources": ["massive"],
            "min_interval_ms": 250,
        ]
        _ = try await one.subscribe(asked)
        let sent = try await fake.socket("market").next("subscribe")
        for (name, value) in asked.fields { XCTAssertEqual(sent[name], value, name) }
    }

    func testWhatTheServerDoesNotKnowGoesOnAsItCame() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        let id = try await one.quotes("AAPL")
        let up = try await fake.socket("market")
        let given = try await up.next("subscribe").text("given") ?? ""
        up.say(#"{"type":"new.kind","subscriptions":["\#(given)"],"price":1.10,"x":{"a":[1e3,"\\\"}"]}}"#)
        let got = try await one.next()
        XCTAssertEqual(got.texts("subscriptions"), [id])
        XCTAssertEqual(got["x"], ["a": [1000, #"\"}"#]])
    }

    func testASubscriptionThatTradersPostEndsIsTold() async throws {
        let (app, fake) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        let id = try await one.quotes("AAPL")
        let up = try await fake.socket("market")
        let given = try await up.next("subscribe")["given"]
        up.say(["type": "unsubscribed", "id": "x", "subscription_id": given, "reason": "access"])
        let got = try await one.next()
        XCTAssertEqual([got.text("type"), got.text("subscription_id"), got.text("id")], ["unsubscribed", id, nil])
    }

    func testYourOwnCodeHearsOrdersAndPricesWithNoDevice() async throws {
        let heard = Heard()
        let (app, fake) = try await start(yourCode(heard))
        _ = try await app.signIn()
        for (endpoint, type) in [("trading", "order"), ("market", "quote")] {
            let up = try await fake.socket(endpoint)
            var message = try await order(up.next("subscribe")["given"])
            message["type"] = .string(type)
            up.say(message)
            let got = try await heard.nextType()
            XCTAssertEqual(got, type)
        }
    }

    func testYourOwnCodeDoesNotStopTheServer() async throws {
        let (app, fake) = try await start(yourCode(nil))
        let one = try await app.phone(app.signIn(), "trading")
        let up = try await fake.socket("trading")
        up.say(order(try await up.next("subscribe")["given"]))
        _ = try await one.subscribe(["channels": ["orders"]])
        up.say(order(try await up.next("subscribe")["given"]))
        let got = try await one.next()
        XCTAssertEqual(got.text("type"), "order")
    }

    func testSubscribingOutsideYourOwnCodeDoesNothing() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        let sessions = app.relay.sessions
        let session = try await sessions.find(TradersPostRelay.hash(token))
        let person = Person(member: try await sessions.member(of: XCTUnwrap(session)))
        await person.subscribe(.market, .quotes(["AAPL"]))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.sockets("market").count, 0)
    }

    func testALostConnectionToTradersPostDisconnectsTheDevices() async throws {
        let heard = Heard()
        let (app, fake) = try await start(yourCode(heard))
        let token = try await app.signIn()
        let one = try await app.phone(token, "trading")
        try await fake.socket("trading").end(.normal)
        let code = try await one.closed()
        XCTAssertEqual(code, 4503)
        // It comes back, and so does what your own code asked for.
        let again = try await app.phone(token, "trading")
        _ = try await again.subscribe(["channels": ["orders"]])
        let up = try await fake.socket("trading", 2)
        up.say(order(try await up.next("subscribe")["given"]))
        let got = try await heard.nextType()
        XCTAssertEqual(got, "order")
    }

    func testAnAccountThatIsGoneDoesNotEndTheOthers() async throws {
        let (_, fake) = try await start()
        fake.set { $0.accounts = ["a", "b"] }
        let app = try await process(fake) {
            yourCode(nil)(&$0)
            $0.start = { await $0.subscribe(.trading, .orders(accounts: .only(["a", "b"]))) }
        }
        _ = try await app.signIn()
        let before = try await fake.socket("trading").next("subscribe")
        XCTAssertEqual(before.texts("accounts"), ["a", "b"])
        fake.set { $0.accounts = ["a"] }
        try await fake.socket("trading").end(.normal)
        let after = try await fake.socket("trading", 2).next("subscribe")
        XCTAssertEqual(after.texts("accounts"), ["a"])
    }

    func testSigningOutEndsTheLiveDataOfThatDeviceAlone() async throws {
        let (app, fake) = try await start()
        let (leaves, stays) = (try await app.signIn(), try await app.signIn())
        let (one, two) = (try await app.phone(leaves, "market"), try await app.phone(stays, "market"))
        _ = try await two.quotes("AAPL")
        let waiting = try await app.open(leaves)["market"]
        _ = try await app.post("/oauth/revoke", ["token": leaves])
        let code = try await one.closed()
        XCTAssertEqual(code, 4403)
        await assertRefused(waiting)
        let up = try await fake.socket("market")
        up.say(["type": "quote", "subscriptions": [try await up.next("subscribe")["given"]]])
        let got = try await two.next()
        XCTAssertEqual(got.text("type"), "quote")
    }

    private func assertRefused(_ ticket: App.Ticket?, line: UInt = #line) async {
        do {
            _ = try await Phone(XCTUnwrap(ticket))
            XCTFail("The ticket worked.", line: line)
        } catch {
            XCTAssertEqual((error as? StreamHandshakeFailure)?.status, 401, "\(error)", line: line)
        }
    }

    func testTheOthersGoOnWithATokenThatStillWorks() async throws {
        let (app, fake) = try await start()
        let stays = try await app.signIn()
        let gone = try await app.phone(app.signIn(), "market")
        let two = try await app.phone(stays, "market")
        let up = try await fake.socket("market")
        fake.set { $0.refusedTokens = [up.token] }
        up.end(.removed)
        let codes = (try await two.closed(), try await gone.closed())
        XCTAssertEqual([codes.0, codes.1], [4503, 4503])
        // The one that TradersPost refuses is the first of the two, so the other one is used now.
        _ = try? await app.phone(stays, "market")
        let again = try await fake.socket("market", 2)
        XCTAssertNotEqual(again.token, up.token)
    }

    func testARefusedTicketSignsNobodyOut() async throws {
        let (app, fake) = try await start()
        let first = try await app.signIn()
        let second = try await app.signIn()
        for token in [first, second] { _ = try await app.status("/hello", token: token) }
        fake.set { $0.refusedTickets = ["access-1"] }
        // It is opened with the first sign-in, which the live data does not take, and then with the second.
        _ = try await app.phone(first, "market").quotes("AAPL")
        let up = try await fake.socket("market")
        XCTAssertEqual(up.token, "access-2")
        for token in [first, second] {
            let status = try await app.status("/v1/account", token: token)
            XCTAssertEqual(status, 200)
        }
        // And when it takes none of them, everybody is still signed in.
        fake.set { $0.refusedTickets = ["access-1", "access-2"] }
        up.end(.normal)
        try await Task.sleep(for: .seconds(5))
        for token in [first, second] {
            let status = try await app.status("/hello", token: token)
            XCTAssertEqual(status, 200)
        }
    }

    func testATicketWorksOnceAndOnlyForItsEndpoint() async throws {
        let (app, _) = try await start()
        let token = try await app.signIn()
        let (one, two) = (try await app.open(token), try await app.open(token))
        await assertRefused((url: try XCTUnwrap(one["trading"]).url, ticket: try XCTUnwrap(one["market"]).ticket))
        _ = try await Phone(XCTUnwrap(two["market"]))
        await assertRefused(two["market"])
    }

    func testADeviceRenewsWithItsOwnTicketOnly() async throws {
        let (app, _) = try await start()
        let (mine, other) = (try await app.signIn(), try await app.signIn())
        let one = try await app.phone(mine, "market")
        for (token, type) in [(other, "error"), (mine, "reauthorized")] {
            let ticket = try await app.open(token)["market"]?.ticket ?? ""
            try await one.ask(["op": "reauthorize", "id": "r", "ticket": .string(ticket)])
            let got = try await one.next()
            XCTAssertEqual([got.text("type"), got.text("id")], [type, "r"])
        }
    }

    func testADeviceHasToShowThatItMayStillSeeTheAccount() async throws {
        let (app, _) = try await start { $0.times.device = .milliseconds(200) }
        let one = try await app.phone(app.signIn(), "market")
        let code = try await one.closed()
        XCTAssertEqual(code, 4401)
    }

    func testTheClientNeverGetsATicketOrAnAddressOfTradersPost() async throws {
        let (app, fake) = try await start()
        let got = try await app.send("/v1/streaming/sessions", method: .post, token: app.signIn(), body: "{}")
        XCTAssertFalse(got.text.contains("access-") || got.text.contains(":\(fake.port)"), got.text)
        XCTAssertTrue(got.text.contains(#""extra":1.10"#), "What this server does not know was changed.")
    }

    func testASessionThatCannotBeReadIsNotPassedOn() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        for odd in [#"{"endpoints": [{"ticket": "theirs"}]}"#, #"{"endpoints": {"market": "theirs"}}"#, "theirs"] {
            fake.set { $0.odd = odd }
            let answer = try await app.send("/v1/streaming/sessions", method: .post, token: token, body: "{}")
            XCTAssertEqual(answer.status, 502, odd)
            XCTAssertFalse(answer.text.contains("theirs"), answer.text)
        }
    }

    func testADeviceThatDoesNotReadIsDropped() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        let ticket = try await unwrap(app.open(token)["market"])
        let url = try XCTUnwrap(URL(string: ticket.url))
        // It connects and subscribes, and then reads nothing.
        let slow = try await ClientConnection.open(port: try XCTUnwrap(url.port), isDeaf: true) { _ in }
        try await slow.writeAndFlush(ByteBuffer(string: upgrade(url.path, ticket.ticket)))
        let up = try await fake.socket("market")
        try await slow.writeAndFlush(
            ByteBuffer(text: #"{"op":"subscribe","id":"s","channels":["quotes"],"symbols":["MSFT"]}"#))
        let deaf = try await up.next("subscribe")["given"]
        let fast = try await app.phone(token, "market")
        _ = try await fast.quotes("AAPL")
        let given = try await up.next("subscribe")["given"]
        let load = JSONValue.string(String(repeating: "x", count: 10_000))
        for _ in 0..<3000 { up.say(["type": "quote", "subscriptions": [deaf], "data": load]) }
        up.say(["type": "quote", "subscriptions": [given], "data": "last"])
        let got = try await fast.next()
        XCTAssertEqual(got.text("data"), "last")
        let ended = try await up.next("unsubscribe")
        XCTAssertEqual(ended["subscription_id"], deaf)
        try await slow.close()
    }

    func testAClientThatComesBackSoonFindsTheSameConnection() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        let one = try await app.phone(token, "market")
        await one.hangUp()
        _ = try await app.phone(token, "market").quotes("AAPL")
        XCTAssertEqual(fake.sockets("market").count, 1)
    }

    func testAConnectionThatWasUsedBeforeCanBecomeAWebSocket() async throws {
        let (app, _) = try await start()
        let ticket = try await unwrap(app.open(app.signIn())["market"])
        let url = try XCTUnwrap(URL(string: ticket.url))
        let (texts, heard) = AsyncStream<String>.makeStream()
        let channel = try await ClientConnection.open(port: try XCTUnwrap(url.port)) { heard.yield($0) }
        try await channel.writeAndFlush(ByteBuffer(string: "GET /nothing HTTP/1.1\r\nhost: x\r\n\r\n"))
        var all = texts.makeAsyncIterator()
        // An answer can come in parts.
        var first = ""
        while !first.contains("There is nothing here.\"}"), let part = await all.next() { first += part }
        XCTAssertTrue(first.hasPrefix("HTTP/1.1 404"), first)
        try await channel.writeAndFlush(ByteBuffer(string: upgrade(url.path, ticket.ticket)))
        let second = await all.next()
        XCTAssertEqual(second?.hasPrefix("HTTP/1.1 101"), true, second ?? "")
        XCTAssertEqual(second?.lowercased().contains("sec-websocket-accept: s3pplmbitxaq9kygzzhzrbk+xoo="), true)
        try await channel.close()
    }

    func testAnOrderlyStopTellsTheDevices() async throws {
        let (app, _) = try await start()
        let one = try await app.phone(app.signIn(), "market")
        async let stopped: Void = app.stop()
        let goodbye = try await one.next()
        XCTAssertEqual([goodbye.text("type"), goodbye.text("reason")], ["goodbye", "going_away"])
        XCTAssertEqual(goodbye.number("reconnect_after_ms"), 1000)
        let code = try await one.closed()
        XCTAssertEqual(code, 4503)
        await stopped
    }
}

/// The key is the one of RFC 6455, whose answer is known.
func upgrade(_ path: String, _ ticket: String) -> String {
    """
    GET \(path) HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r
    sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r
    sec-websocket-protocol: traderspost.v1, ticket.\(ticket)\r\n\r\n
    """
}
