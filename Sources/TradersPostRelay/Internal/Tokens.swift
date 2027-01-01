import Foundation
import TradersPost

/// This server, as an app that TradersPost knows. Tokens are only renewed by the app they were given to.
struct Registered: Codable, Sendable {
    let clientID: String
    let issuer, authorizationEndpoint, tokenEndpoint, registrationEndpoint, revocationEndpoint: String
    let saysIssuer: Bool
    var ends: Date

    init(clientID: String, metadata: OAuthMetadata, ends: Date) {
        self.clientID = clientID
        issuer = metadata.issuer
        authorizationEndpoint = metadata.authorizationEndpoint
        tokenEndpoint = metadata.tokenEndpoint
        registrationEndpoint = metadata.registrationEndpoint
        revocationEndpoint = metadata.revocationEndpoint
        saysIssuer = metadata.authorizationResponseIssParameterSupported
        self.ends = ends
    }

    func oauth(api: String) throws -> OAuth {
        let metadata = OAuthMetadata(
            issuer: issuer, authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
            registrationEndpoint: registrationEndpoint, authorizationResponseIssParameterSupported: saysIssuer,
            revocationEndpoint: revocationEndpoint)

        return try OAuth(OAuthConfig(baseURL: api, clientID: clientID).withMetadata(metadata))
    }
}

/// The tokens of TradersPost. They never leave this server.
struct Tokens: Codable, Sendable {
    let access: String
    let refresh: String
    let scopes: [Scope]
    let ends: Date?

    init(_ given: TokenSet) {
        access = given.accessToken
        refresh = given.refreshToken
        scopes = given.scopes
        ends = given.expiresAt
    }

    /// Also when it ends soon.
    var isOver: Bool { ends.map { $0.timeIntervalSinceNow <= Times.renewBefore } ?? false }
}

/// A sign-in as the store has it.
struct Saved: Codable, Sendable {
    let app: Registered
    var tokens: Tokens
    let scopes: [Scope]
    let ends: Date
}

/// Whose account it is.
struct Account: Codable, Sendable {
    let id: String
    let name: String
}
