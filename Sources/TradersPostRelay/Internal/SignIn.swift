import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import TradersPost

/// The sign-in, as the client sees it: as at TradersPost. But the client gets a token of this server, which opens nothing
/// else. It is sent in a header and never in a cookie, so no other page can use it and there is nothing to forge.
struct SignIn: Sendable {
    /// What is kept while the person is at TradersPost: what the client asked, and what this server asked for it.
    private struct Begun: Codable, Sendable {
        let clientAddress: String
        let clientState: String
        let clientChallenge: String
        var app: Registered
        let state: String
        let codeVerifier: String
        var tokens: Tokens?
    }

    private let sessions: Sessions
    private let registration: Registration
    private let address: String
    private let clientAddresses: [String]
    private var app: RelayConfiguration { sessions.app }
    private var vault: Vault { sessions.vault }
    private var back: String { "\(address)/oauth/back" }

    init(sessions: Sessions, address: String) {
        self.sessions = sessions
        self.address = address
        registration = Registration(sessions: sessions, address: address)
        clientAddresses = sessions.app.clientAddresses.map(withoutPort)
    }

    /// Nil when the request is for something else.
    func respond(to request: Request, path: Substring) async throws -> Response? {
        switch (request.method, path) {
        case (.get, "/.well-known/oauth-authorization-server"): return about()
        case (.post, "/oauth/register"):
            // There is one client, this app's own.
            return json(Frame(["client_id": "client", "token_endpoint_auth_method": "none"]), status: .created)
        case (.get, "/oauth/authorize"): return try await authorize(fields(request.uri.query ?? ""))
        case (.get, "/oauth/back"): return try await comeBack(request.uri.query ?? "")
        case (.post, "/oauth/token"): return try await token(form(request))
        case (.post, "/oauth/revoke"): return try await revoke(form(request))
        default: return nil
        }
    }

    private func form(_ request: Request) async throws -> [String: String] {
        fields(String(buffer: try await Calls.body(of: request)))
    }

    private func about() -> Response {
        let at = "\(address)/oauth"

        return json(
            Frame([
                "issuer": address,
                "authorization_endpoint": "\(at)/authorize",
                "token_endpoint": "\(at)/token",
                "registration_endpoint": "\(at)/register",
                "revocation_endpoint": "\(at)/revoke",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"],
                "authorization_response_iss_parameter_supported": true,
            ]))
    }

    /// Sends the person on to TradersPost. The client proves with its challenge that it is the one that asked.
    private func authorize(_ asked: [String: String]) async throws -> Response {
        let clientAddress = asked["redirect_uri"] ?? ""
        guard clientAddresses.contains(withoutPort(clientAddress)) else {
            throw Refused(400, "invalid_request", "This address is not one of the client of this app.")
        }
        guard asked["code_challenge_method"] == "S256", let challenge = asked["code_challenge"], !challenge.isEmpty
        else { throw Refused(400, "invalid_request", "A sign-in needs a code challenge.") }
        let known = try await registration.app()
        let wanted = (asked["scope"] ?? "").split(separator: " ")
        let scopes = app.scopes.filter { wanted.contains(Substring($0.rawValue)) }
        let ours = try known.oauth(api: sessions.api).newAuthorizationRequest(
            redirectURI: back, scopes: scopes.isEmpty ? [.readAccount] : scopes)
        // In the store, as this server can fall asleep or the person can come back to another process.
        let begun = Begun(
            clientAddress: clientAddress, clientState: asked["state"] ?? "", clientChallenge: challenge, app: known,
            state: ours.state, codeVerifier: ours.codeVerifier)
        try await vault.save("signin/\(hash(ours.state))", begun, ends: Date() + Times.signIn)

        return .redirect(to: ours.url.absoluteString, type: .found)
    }

    /// TradersPost sends the person here. The tokens stay, and the client gets a code of this server.
    private func comeBack(_ query: String) async throws -> Response {
        let state = fields(query)["state"] ?? ""
        guard var begun: Begun = try await vault.take("signin/\(hash(state))") else {
            throw Refused(400, "invalid_request", "This sign-in is over. Start it again.")
        }
        var answer = [("state", begun.clientState), ("iss", address)]
        do {
            begun.tokens = Tokens(try await exchange(query, begun))
        } catch {
            // Refused, or without an answer: the client is told in both cases.
            let saidNo = (error as? OAuthError)?.code == "access_denied"
            answer.append(("error", saidNo ? "access_denied" : "server_error"))
        }
        if begun.tokens != nil {
            let code = newSecret()
            answer.append(("code", code))
            try await vault.save("code/\(hash(code))", begun, ends: Date() + Times.signIn)
            try await registration.isUsed(begun.app)
        }
        let mark = begun.clientAddress.contains("?") ? "&" : "?"
        let sent = answer.map { "\($0)=\(escape($1))" }.joined(separator: "&")

        return .redirect(to: "\(begun.clientAddress)\(mark)\(sent)", type: .found)
    }

    private func exchange(_ query: String, _ begun: Begun) async throws -> TokenSet {
        let code = try OAuth.parseCallback("\(back)?\(query)", state: begun.state, issuer: begun.app.issuer)
        let oauth = try begun.app.oauth(api: sessions.api)

        return try await toTheEnd { [back] in
            try await oauth.exchange(code: code, redirectURI: back, codeVerifier: begun.codeVerifier)
        }
    }

    /// Takes the code, once, for a token of this server.
    private func token(_ sent: [String: String]) async throws -> Response {
        let begun: Begun? = try await vault.take("code/\(hash(sent["code"] ?? ""))")
        guard let begun, let tokens = begun.tokens, sent["redirect_uri"] == begun.clientAddress,
            isSame(OAuth.codeChallenge(sent["code_verifier"] ?? ""), begun.clientChallenge)
        else { return json(Frame(["error": "invalid_grant"]), status: .badRequest) }
        let token = newSecret()
        let saved = Saved(app: begun.app, tokens: tokens, scopes: tokens.scopes, ends: Date() + Times.session)
        try await vault.save(Session.at(hash(token)), saved, ends: saved.ends)
        let session = try await sessions.remember(hash(token), saved)
        if app.alwaysOn {
            // Your own code starts at the sign-in, and not only when the client first asks for something.
            Task {
                do { _ = try await sessions.member(of: session) } catch {
                    app.logger.warning(
                        "Your own code does not run yet for somebody who signed in, and is tried again: \(error)")
                }
            }
        }
        var answer = json(
            Frame([
                "access_token": token, "token_type": "Bearer", "expires_in": Int(Times.session),
                "scope": tokens.scopes.map(\.rawValue).joined(separator: " "),
            ]))
        answer.headers[.cacheControl] = "no-store"

        return answer
    }

    /// Signs out: here, and at TradersPost.
    private func revoke(_ sent: [String: String]) async throws -> Response {
        if let session = try await sessions.find(hash(sent["token"] ?? "")) {
            try await toTheEnd { [sessions] in try await session.revoke { await sessions.forget(session) } }
        }

        return Response(status: .ok)
    }
}

/// Makes this server known to TradersPost, at the first sign-in.
private actor Registration {
    private let sessions: Sessions
    private let address: String
    private let at: String
    /// So that it does so once.
    private var registering: Task<Registered, any Error>?

    init(sessions: Sessions, address: String) {
        self.sessions = sessions
        self.address = address
        // It is another app when its address changes.
        at = "app/\(hash("\(sessions.api) \(address) \(sessions.app.name)"))"
    }

    func app() async throws -> Registered {
        let registering =
            self.registering
            ?? Task {
                defer { self.registering = nil }

                return try await register()
            }
        self.registering = registering

        return try await registering.value
    }

    private func register() async throws -> Registered {
        if let known: Registered = try await sessions.vault.load(at) { return known }
        let unknown = try OAuth(OAuthConfig(baseURL: sessions.api))
        let metadata = try await unknown.discover()
        let made = try await unknown.register(name: sessions.app.name, redirectURIs: ["\(address)/oauth/back"])
        let app = Registered(clientID: made.clientID, metadata: metadata, ends: ends)
        try await sessions.vault.save(at, app, ends: app.ends)

        return app
    }

    /// TradersPost keeps an app that somebody signs in to.
    func isUsed(_ app: Registered) async throws {
        var app = app
        app.ends = ends
        try await sessions.vault.save(at, app, ends: app.ends)
    }

    private var ends: Date { Date() + sessions.app.times.registered }
}

/// Takes the same time wherever they differ.
private func isSame(_ one: String, _ other: String) -> Bool {
    SHA256.hash(data: Data(one.utf8)) == SHA256.hash(data: Data(other.utf8))
}

/// On this computer the port can change, so it does not count there.
private func withoutPort(_ address: String) -> String {
    let here = address.wholeMatch(of: #/(http://(?:localhost|127\.0\.0\.1))(?::[0-9]+)?/?/#)

    return here.map { "\($0.1)/" } ?? address
}
