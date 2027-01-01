import Foundation
import Logging
import TradersPost

/// A device that is signed in, as this process knows it. The store has the truth.
actor Session {
    nonisolated let key: String
    nonisolated let ends: Date
    nonisolated let scopes: [Scope]

    private let oauth: OAuth
    private let vault: Vault
    private var tokens: Tokens
    private var renewal: Task<String, any Error>?
    /// When the store was last asked about it.
    private var checked = ContinuousClock.now

    private var joining: Task<Member, any Error>?
    private var isOver = false

    init(key: String, saved: Saved, oauth: OAuth, vault: Vault) {
        self.key = key
        self.oauth = oauth
        self.vault = vault
        tokens = saved.tokens
        scopes = saved.scopes
        ends = saved.ends
    }

    /// The keys in the store.
    static func at(_ key: String) -> String { "session/\(key)" }
    nonisolated var at: String { Self.at(key) }
    nonisolated var accountAt: String { "person/\(key)" }

    func wasChecked(within time: Duration) -> Bool { checked.duration(to: .now) < time }
    func isChecked() { checked = .now }

    // MARK: The token

    /// The token for TradersPost, renewed when it is about to end. Calls that come together wait for one renewal. It is a
    /// task of its own, so it goes on when the caller gives up. After a renewal the access token from before works until its
    /// own end, so another process can go on with it.
    func accessToken() async throws -> String {
        guard tokens.isOver else { return tokens.access }
        let renewal =
            self.renewal
            ?? Task {
                defer { self.renewal = nil }

                return try await within(Times.renewal * 2) { [self] in
                    try await vault.holding("renew/\(key)", lasts: Times.renewal) { try await renew() }
                }
            }
        self.renewal = renewal
        do {
            return try await renewal.value
        } catch let error as Refused {
            throw error
        } catch {
            vault.logger.warning("A token was not renewed, as the store failed: \(error)")
            throw Refused.notReady
        }
    }

    private func renew() async throws -> String {
        guard var now: Saved = try await vault.load(at) else { throw Refused.ended }
        tokens = now.tokens
        // Another process can have renewed it.
        guard tokens.isOver else { return tokens.access }
        guard !tokens.refresh.isEmpty else { throw Refused.ended }
        do {
            now.tokens = Tokens(try await oauth.refresh(refreshToken: tokens.refresh))
        } catch let error as OAuthError where (400..<500).contains(error.status) && error.status != 429 {
            do { try await vault.delete(at) } catch {
                vault.logger.warning("A sign-in that is over is still in the store: \(error)")
            }
            throw Refused.ended
        } catch {
            // It is tried again at the next call. When TradersPost did renew it and only the answer was lost, that ends the
            // sign-in, which nobody could have used any more. When it did not, such as while it was down, nobody is signed
            // out.
            vault.logger.warning("A token was not renewed, and is tried again: \(error)")
            throw Refused.notReady
        }
        tokens = now.tokens
        await save(now)

        return tokens.access
    }

    /// Without this the sign-in ends with this process, so it tries more than once.
    private func save(_ now: Saved) async {
        for left in (0..<3).reversed() {
            do {
                return try await vault.save(at, now, ends: ends)
            } catch {
                if left == 0 {
                    vault.logger.error("New tokens were not saved, so somebody has to sign in again later: \(error)")
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Ends the sign-in, here with `forget` and at TradersPost.
    func revoke(_ forget: @escaping @Sendable () async -> Void) async throws {
        try await vault.holding("renew/\(key)", lasts: Times.renewal) { [self] in
            // From the store, as another process may have renewed the tokens.
            let now: Saved? = try await vault.load(at)
            await forget()
            guard let tokens = now?.tokens else { return }
            try await oauth.revoke(tokens.refresh.isEmpty ? tokens.access : tokens.refresh)
        }
    }

    // MARK: The person

    /// The person of this sign-in, who is looked up once. A sign-in that is over joins nobody.
    func joined(_ find: @escaping @Sendable () async throws -> Member) async throws -> Member {
        guard !isOver else { throw Refused.ended }
        if let joining { return try await joining.value }
        let task = Task { try await find() }
        joining = task
        do {
            return try await task.value
        } catch {
            if joining == task { joining = nil }
            throw error
        }
    }

    /// Ends it, and says whom it had joined.
    func end() async -> Member? {
        isOver = true
        defer { joining = nil }

        return try? await joining?.value
    }
}
