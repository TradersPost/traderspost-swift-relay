import Foundation

/// The sign-ins of one person in this process: one for each device.
actor SignIns {
    private var all: [Session] = []
    private var isOver = false
    private let drop: @Sendable (Session) async -> Void

    init(drop: @escaping @Sendable (Session) async -> Void) { self.drop = drop }

    /// False when the last one ended, and with it the person here.
    func add(_ session: Session) -> Bool {
        guard !isOver else { return false }
        if !contains(session) { all.append(session) }

        return true
    }

    func contains(_ session: Session) -> Bool { all.contains { $0 === session } }

    /// Says whether it was the last.
    func remove(_ session: Session) -> Bool {
        all.removeAll { $0 === session }
        isOver = all.isEmpty

        return isOver
    }

    /// Puts a sign-in behind the others, so that another one is used first.
    func putLast(_ session: Session) {
        guard let index = all.firstIndex(where: { $0 === session }) else { return }
        all.append(all.remove(at: index))
    }

    /// A token of any sign-in that is not over.
    func token() async throws -> (token: String, session: Session) {
        var last: any Error = Refused.ended
        for session in all {
            if session.ends <= Date() {
                await drop(session)
                continue
            }
            do {
                return (try await session.accessToken(), session)
            } catch {
                last = error
                if error as? Refused == .ended { await drop(session) }
            }
        }
        throw last
    }
}
