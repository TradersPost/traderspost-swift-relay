import Foundation
import TradersPost

/// Everybody who is signed in, as far as this process met them. The store has all of them.
actor Sessions {
    nonisolated let app: RelayConfiguration
    nonisolated let vault: Vault
    nonisolated let api: String
    private var sessions: [String: Session] = [:]
    private var people: [String: Member] = [:]
    private var watching: Task<Void, Never>?
    private var isStopped = false

    init(_ app: RelayConfiguration) throws {
        self.app = app
        vault = try Vault(store: app.store, secret: app.secret, logger: app.logger)
        api = app.api.trimmingEnd("/")
    }

    // MARK: The sign-ins

    /// A sign-in by its key, or nil when there is none. What this process knows is compared with the store once a minute, or
    /// now.
    func find(_ key: String, now: Bool = false) async throws -> Session? {
        let known = sessions[key]
        if let known {
            if known.ends <= Date() {
                await drop(known)

                return nil
            }
            if !now, await known.wasChecked(within: app.times.check) { return known }
        }
        let saved: Saved?
        do {
            saved = try await vault.load(Session.at(key))
        } catch {
            guard let known else { throw error }
            app.logger.warning("The store did not say whether a sign-in still counts, so it does: \(error)")

            return known
        }
        guard let saved else {
            if let known { await drop(known) }

            return nil
        }
        guard let known else { return try remember(key, saved) }
        await known.isChecked()

        return known
    }

    /// Makes the one session of this process for a sign-in. Two would renew the same token.
    func remember(_ key: String, _ saved: Saved) throws -> Session {
        if let known = sessions[key] { return known }
        for old in sessions.values where old.ends <= Date() { Task { await drop(old) } }
        let session = Session(key: key, saved: saved, oauth: try saved.app.oauth(api: api), vault: vault)
        sessions[key] = session

        return session
    }

    /// Ends a sign-in, here and in the store. The other processes find out within a minute.
    func forget(_ session: Session) async {
        for key in [session.at, session.accountAt] {
            do { try await vault.delete(key) } catch {
                app.logger.warning("A sign-in that is over is still in the store: \(error)")
            }
        }
        await drop(session)
    }

    /// Ends a sign-in in this process. The other devices of the person go on, and nothing is left when there are none.
    func drop(_ session: Session) async {
        if sessions[session.key] === session { sessions[session.key] = nil }
        guard let member = await session.end() else { return }
        let isLast = await member.signIns.remove(session)
        if isLast, people[member.key] === member { people[member.key] = nil }
        await member.left(session, isLast: isLast)
    }

    // MARK: The people

    /// The person of a sign-in. Two sign-ins share only when they are for the same account and with the same permissions.
    func member(of session: Session) async throws -> Member {
        try await session.joined { [self] in
            let account = try await account(of: session)
            let may = session.scopes.map(\.rawValue).sorted().joined(separator: " ")

            return try await join(session, account, key: "\(account.id) \(may)")
        }
    }

    private func join(_ session: Session, _ account: Account, key: String) async throws -> Member {
        while true {
            if isStopped { throw Refused.notReady }
            let member = try people[key] ?? Member(key: key, account: account, sessions: self)
            people[key] = member
            if await member.signIns.add(session) {
                if app.alwaysOn { await member.need() }

                return member
            }
            // The last sign-in of this one ended just now.
            if people[key] === member { people[key] = nil }
        }
    }

    /// Asked once for a sign-in, and then in the store.
    private nonisolated func account(of session: Session) async throws -> Account {
        if let known: Account = try await vault.load(session.accountAt) { return known }
        let asked = try await client { try await session.accessToken() }.account.get()
        let account = Account(id: asked.id, name: asked.name)
        try await vault.save(session.accountAt, account, ends: session.ends)

        return account
    }

    nonisolated func client(_ token: @escaping TokenProvider) throws -> TradersPostClient {
        guard let url = URL(string: api) else { throw Unusable.address(api) }

        return try TradersPostClient(
            tokenProvider: token, baseURL: url, timeout: Times.request.seconds)
    }

    // MARK: A server that is always on

    /// Finds everybody who is signed in, now and then once a minute, as they may have signed in or out in another process.
    func watch() {
        guard app.alwaysOn, watching == nil, !isStopped else { return }
        watching = Task { [app] in
            while !Task.isCancelled {
                do { try await look() } catch {
                    if !Task.isCancelled { app.logger.warning("The store did not say who is signed in: \(error)") }
                }
                try? await Task.sleep(for: app.times.check)
            }
        }
    }

    private func look() async throws {
        // Those that are known before the store is asked: one that comes meanwhile is not gone.
        var gone = Dictionary(uniqueKeysWithValues: sessions.values.map { ($0.at, $0) })
        for at in try await vault.keys(Session.at("")) {
            gone[at] = nil
            guard !Task.isCancelled else { return }
            guard let session = try await find(String(at.dropFirst(Session.at("").count))) else { continue }
            do {
                _ = try await member(of: session)
            } catch let error as TradersPostError where error.kind == .authentication {
                await forget(session)
            } catch {
                app.logger.warning("Your own code does not run yet for somebody, and is tried again: \(error)")
            }
        }
        for session in gone.values { await drop(session) }
    }

    // MARK: The end

    /// Disconnects the devices, and returns when your own code has stopped for everybody.
    func stop() async {
        isStopped = true
        watching?.cancel()
        let all = Array(people.values)
        people = [:]
        await withTaskGroup(of: Void.self) { group in
            for member in all { group.addTask { await member.stop() } }
        }
    }
}

extension String {
    func trimmingEnd(_ sign: Character) -> String { String(reversed().drop { $0 == sign }.reversed()) }
}
