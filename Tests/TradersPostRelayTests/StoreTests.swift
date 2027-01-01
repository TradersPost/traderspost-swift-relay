import Foundation
import NIOConcurrencyHelpers
import TradersPost
import XCTest

@testable import TradersPostRelay

final class StoreTests: RelayTestCase {
    func testASignInIsStillThereAfterARestart() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let first = try await process(fake, store)
        let token = try await first.signIn()
        await first.stop()
        let app = try await process(fake, store)
        let after = try await app.status("/v1/account", token: token)
        XCTAssertEqual(after, 200)
        XCTAssertEqual(fake.to("/oauth/register").count, 1)
        // With another secret nobody is signed in, and people can sign in again.
        let other = try await process(fake, store, String(repeating: "x", count: 32))
        let unknown = try await other.status("/v1/account", token: token)
        let again = try await other.status("/v1/account", token: other.signIn())
        XCTAssertEqual([unknown, again], [401, 200])
    }

    func testASignInCanBeginInOneProcessAndEndInAnother() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let (one, two) = (try await process(fake, store), try await process(fake, store))
        let asked = try await one.ask()
        let code = try await two.comeBack(["code": "tp-code"], to: asked).query["code"]
        let (first, second) = (try await one.take(code), try await two.take(code))
        XCTAssertEqual([first.status, second.status], [200, 400])
    }

    func testProcessesShareOneRenewal() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        fake.set { $0.lasts = 30 }
        let (one, two) = (try await process(fake, store), try await process(fake, store))
        let token = try await one.signIn()
        fake.set { $0.lasts = 3600 }
        let answers = try await withThrowingTaskGroup(of: Int.self) { group in
            for app in [one, two, one, two, one, two] {
                group.addTask { try await app.status("/v1/account", token: token) }
            }

            return try await group.reduce(into: Set()) { $0.insert($1) }
        }
        XCTAssertEqual(answers, [200])
        XCTAssertEqual(fake.to("/oauth/token").count, 2)
    }

    func testSigningOutInOneProcessCountsInTheOther() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let (one, two) = (try await process(fake, store), try await process(fake, store))
        let token = try await one.signIn()
        let before = try await two.status("/v1/account", token: token)
        _ = try await one.post("/oauth/revoke", ["token": token])
        let found = try await two.relay.sessions.find(TradersPostRelay.hash(token), now: true)
        XCTAssertNil(found)
        let after = try await two.status("/v1/account", token: token)
        XCTAssertEqual([before, after], [200, 401])
    }

    /// A store that does not answer.
    private struct Broken: Store {
        struct Gone: Error {}
        func get(_: String) throws -> Data? { throw Gone() }
        func put(_: String, _: Data, ends _: Date) throws { throw Gone() }
        func delete(_: String) throws -> Bool { throw Gone() }
        func keys(_: String) throws -> [String] { throw Gone() }
        func claim(_: String, holder _: String, lasts _: Duration) throws -> Bool { throw Gone() }
    }

    func testNobodyIsSignedOutWhenTheStoreFails() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let token = try await process(fake, store).signIn()
        let without = try await process(fake, Broken()).status("/v1/account", token: token)
        let with = try await process(fake, store).status("/v1/account", token: token)
        XCTAssertEqual([without, with], [503, 200])
    }

    /// A store that stops to answer.
    private actor Breaks: Store {
        private let store = MemoryStore()
        private var isGone = false

        func isGone(_ now: Bool) { isGone = now }
        func get(_ key: String) async throws -> Data? { await store.get(key) }
        func put(_ key: String, _ value: Data, ends: Date) async throws { await store.put(key, value, ends: ends) }
        func delete(_ key: String) async throws -> Bool { await store.delete(key) }
        func keys(_ prefix: String) async throws -> [String] { await store.keys(prefix) }
        func claim(_ key: String, holder: String, lasts: Duration) async throws -> Bool {
            guard !isGone else { throw Broken.Gone() }

            return await store.claim(key, holder: holder, lasts: lasts)
        }
    }

    func testACallIsNotSentWhenTheStoreFailsAtARenewal() async throws {
        let (fake, store) = (try await fake(), Breaks())
        fake.set { $0.lasts = 30 }
        let app = try await process(fake, store)
        let token = try await app.signIn()
        await store.isGone(true)
        for path in ["/v1/account", "/hello"] {
            let answer = try await app.send(path, token: token)
            XCTAssertEqual(answer.status, 503, path)
            XCTAssertEqual(answer.body.text("code"), "not_ready", path)
        }
        XCTAssertEqual(fake.to("/v1/account").count, 0)
        await store.isGone(false)
        let after = try await app.status("/v1/account", token: token)
        XCTAssertEqual(after, 200)
    }

    func testTheStoreNeverGetsATokenThatCanBeRead() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let app = try await process(fake, store)
        let token = try await app.signIn()
        _ = try await app.status("/hello", token: token)
        let values = await store.values
        XCTAssertGreaterThanOrEqual(values.count, 3)
        for (key, one) in values {
            for secret in [token, "access-", "refresh-", "Test account"] {
                XCTAssertNil(one.value.range(of: Data(secret.utf8)), "\(secret) can be read in \(key)")
                XCTAssertFalse(key.contains(secret))
            }
        }
    }

    func testAValueOnlyOpensAtItsOwnKeyAndInItsTime() async throws {
        let store = MemoryStore()
        let vault = try Vault(store: store, secret: secret, logger: quiet)
        let later = Date() + 3600
        try await vault.save("session/one", ["mine"], ends: later)
        let mine: [String]? = try await vault.load("session/one")
        XCTAssertEqual(mine, ["mine"])
        let sealed = try await unwrap(await store.get("session/one"))
        await store.put("session/two", sealed, ends: later)
        let moved: [String]? = try await vault.load("session/two")
        XCTAssertNil(moved)
        // Also when the store gives it for too long.
        try await vault.save("session/old", ["mine"], ends: Date() - 1)
        let old = try await unwrap(await store.values["session/old"]?.value)
        await store.put("session/old", old, ends: later)
        let late: [String]? = try await vault.load("session/old")
        XCTAssertNil(late)
    }

    func testTheServerSleepsWhenNoClientIsConnected() async throws {
        let heard = Heard()
        let (app, fake) = try await start {
            yourCode(heard)(&$0)
            $0.alwaysOn = false
            $0.times.linger = .milliseconds(50)
        }
        let token = try await app.signIn()
        _ = try await app.status("/v1/account", token: token)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.sockets("market").count + fake.sockets("trading").count, 0)
        for round in 1...2 {
            // A client wakes it, with your own code, and nobody signs in again.
            let one = try await app.phone(token, "market")
            let up = try await fake.socket("trading", round)
            up.say(order(try await up.next("subscribe")["given"]))
            let got = try await heard.nextType()
            XCTAssertEqual(got, "order")
            await one.hangUp()
            for endpoint in ["market", "trading"] { try await fake.socket(endpoint, round).over() }
        }
        XCTAssertEqual(fake.to("/oauth/token").count, 1)
    }

    func testAServerThatIsAlwaysOnGoesOnAfterARestart() async throws {
        let (heard, store, fake) = (Heard(), MemoryStore(), try await fake())
        let shared: (inout RelayConfiguration) -> Void = {
            yourCode(heard)(&$0)
            ($0.store, $0.secret) = (store, secret)
        }
        let one = try await process(fake, shared)
        _ = try await one.signIn()
        _ = try await fake.socket("trading")
        // The second process waits while the first one runs the code. The third takes over when that one ends.
        _ = try await process(fake, shared)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.sockets("trading").count, 1)
        await one.stop()
        _ = try await process(fake, shared)
        let up = try await fake.socket("trading", 2)
        up.say(order(try await up.next("subscribe")["given"]))
        let got = try await heard.nextType()
        XCTAssertEqual(got, "order")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.sockets("trading").count, 2)
        XCTAssertEqual(fake.to("/v1/account").count, 1)
    }

    func testAnotherProcessWaitsForCodeThatIsSlowToStop() async throws {
        let (store, fake) = (MemoryStore(), try await fake())
        let started = NIOLockedValueBox<[String]>([])
        let (gate, goOn) = AsyncStream<Void>.makeStream()
        func run(_ name: String) async throws -> App {
            try await process(fake) { with in
                (with.store, with.secret, with.alwaysOn) = (store, secret, true)
                (with.times.claimLasts, with.times.claimEvery) = (.milliseconds(200), .milliseconds(40))
                with.start = { _ in
                    started.withLockedValue { $0.append(name) }
                    // It does not listen when it is told to stop.
                    if name == "one" { await Task { for await _ in gate {} }.value }
                }
            }
        }
        let one = try await run("one")
        _ = try await one.signIn()
        _ = try await eventually("the first") { started.withLockedValue { $0 } == ["one"] ? true : nil }
        _ = try await run("two")
        async let stopped: Void = one.stop()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(started.withLockedValue { $0 }, ["one"], "Both run at the same time.")
        goOn.finish()
        _ = try await eventually("the second") { started.withLockedValue { $0 } == ["one", "two"] ? true : nil }
        await stopped
    }

    func testAClientCanUseAnyProcess() async throws {
        let (fake, store) = (try await fake(), MemoryStore())
        let (one, two) = (try await process(fake, store), try await process(fake, store))
        let token = try await one.signIn()
        var ticket = try await unwrap(one.open(token)["market"])
        ticket.url = try await unwrap(two.open(token)["market"]).url  // the connection goes to the other one
        let phone = try await Phone(ticket)
        let hello = try await phone.next()
        XCTAssertEqual(hello.text("type"), "hello")
        _ = try await phone.quotes("AAPL")
        XCTAssertEqual(fake.sockets("market").count, 1)
    }

    func testAClaimHasOneHolder() async throws {
        let store = MemoryStore()
        var got: [Bool] = []
        for (holder, lasts) in [("a", 50), ("b", 50), ("a", 50), ("a", 0), ("b", 20), ("a", 50)] {
            got.append(await store.claim("k", holder: holder, lasts: .milliseconds(lasts)))
        }
        XCTAssertEqual(got, [true, false, true, true, true, false])
        try await Task.sleep(for: .milliseconds(30))
        let after = await store.claim("k", holder: "a", lasts: .seconds(1))
        XCTAssertTrue(after)
    }
}
