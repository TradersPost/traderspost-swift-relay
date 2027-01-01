import TradersPost
import XCTest

@testable import TradersPostRelay

final class SignInTests: RelayTestCase {
    func testTheClientGetsATokenOfThisServerAndNeverOneOfTradersPost() async throws {
        let (app, fake) = try await start()
        let back = try await app.comeBack(["code": "tp-code"])
        XCTAssertEqual(back.headers["location"]?.hasPrefix("\(clientAddress)?"), true)
        XCTAssertEqual(back.query["state"], "mine")
        XCTAssertEqual(back.query["iss"], app.address)
        let answer = try await app.take(back.query["code"])
        XCTAssertFalse(answer.text.contains("access-1") || answer.text.contains("refresh"))
        XCTAssertEqual(answer.headers["cache-control"], "no-store")
        let token = try XCTUnwrap(answer.body.text("access_token"))
        let passed = try await app.send("/v1/account", token: token)
        XCTAssertEqual(passed.text, FakeTradersPost.account)
        let hello = try await app.send("/hello", token: token)
        XCTAssertEqual(hello.text, #"{"hello":"Test account"}"#)
        XCTAssertEqual(Set(fake.to("/v1/account").map { $0.headers[.authorization] }), ["Bearer access-1"])
    }

    func testTheSDKFindsItsWay() async throws {
        let (app, _) = try await start()
        let about = try await OAuth(OAuthConfig(baseURL: app.address)).discover()
        XCTAssertEqual(about.issuer, app.address)
        let made = try await OAuth(OAuthConfig(baseURL: app.address).withMetadata(about)).register(
            name: "x", redirectURIs: [clientAddress])
        XCTAssertEqual(made.clientID, "client")
    }

    func testASignInOnlyGoesBackToTheClient() async throws {
        let (app, _) = try await start()
        for other in [
            "https://evil.test/", "com.example.app://other", "http://localhost.evil.test/", "http://localhost/x", "",
        ] {
            let answer = try await app.ask(other)
            XCTAssertEqual(answer.status, 400, other)
        }
        let answer = try await app.ask("http://localhost:8081")
        XCTAssertEqual(answer.status, 302)
    }

    func testItNeverAsksForMoreThanTheAppMay() async throws {
        let (app, _) = try await start()
        let asked = try await app.ask(scope: "read:account write:trading:live write:trading:paper")
        XCTAssertEqual(asked.query["scope"], "read:account write:trading:paper")
    }

    func testACodeWorksOnceAndOnlyForWhoAsked() async throws {
        let (app, _) = try await start()
        let other = try await app.take(
            app.comeBack(["code": "tp-code"]).query["code"], verifier: String(repeating: "w", count: 43))
        XCTAssertEqual(other.text, #"{"error":"invalid_grant"}"#)
        let code = try await app.comeBack(["code": "tp-code"]).query["code"]
        let (first, second) = (try await app.take(code), try await app.take(code))
        XCTAssertEqual([first.status, second.status], [200, 400])
    }

    func testThePersonCanSayNo() async throws {
        let (app, _) = try await start()
        let back = try await app.comeBack(["error": "access_denied"])
        XCTAssertEqual(back.query["error"], "access_denied")
        let invented = try await app.status("/oauth/back?state=invented&code=x")
        XCTAssertEqual(invented, 400)
    }

    func testASignInWithoutAnAnswerGoesBackToTheClient() async throws {
        let (app, fake) = try await start()
        let asked = try await app.ask()
        fake.set { $0.losesTokens = true }
        let back = try await app.comeBack(["code": "tp-code"], to: asked)
        XCTAssertEqual(back.query["error"], "server_error")
        XCTAssertNil(back.query["code"])
    }

    func testSigningOutEndsItAtTradersPostToo() async throws {
        let (app, fake) = try await start()
        let token = try await app.signIn()
        _ = try await app.post("/oauth/revoke", ["token": token])
        XCTAssertEqual(fake.to("/oauth/revoke").first?.body.contains("refresh-1"), true)
        let after = try await app.status("/v1/account", token: token)
        XCTAssertEqual(after, 401)
    }

    func testItRegistersAgainBeforeTradersPostForgetsIt() async throws {
        for (seconds, count) in [(Times().registered, 1), (-1, 2)] {
            let (app, fake) = try await start { $0.times.registered = seconds }
            _ = try await app.signIn()
            _ = try await app.signIn()
            XCTAssertEqual(fake.to("/oauth/register").count, count)
        }
    }
}
