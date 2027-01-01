import Foundation

/// Keeps what this server must still know after it slept or started again, and shares it with the other processes of the app.
/// Make one for the database that you have. The values are encrypted before they come here, so it only has to keep bytes.
public protocol Store: Sendable {
    /// The value of a key, or nil when there is none or its time is over.
    func get(_ key: String) async throws -> Data?
    /// Keeps a value until `ends`, in place of the one before.
    func put(_ key: String, _ value: Data, ends: Date) async throws
    /// Takes a value away, and says whether there was one. Of two calls at the same time only one may hear that there was.
    func delete(_ key: String) async throws -> Bool
    /// The keys that begin with `prefix`. Only a server that is always on asks.
    func keys(_ prefix: String) async throws -> [String]
    /// Gives a key to `holder` for as long as `lasts` says, and says whether it did. It does not when another holder has the
    /// key and their time is not over. The one who has it may claim it again, for longer, and gives it back with a `lasts` of
    /// zero. It must do this in one step, as an SQL `INSERT ... ON CONFLICT ... DO UPDATE ... WHERE` does. Claims and values
    /// are apart: a key can have both.
    func claim(_ key: String, holder: String, lasts: Duration) async throws -> Bool
}

/// Keeps everything in this process, and forgets it when the process ends. A server that is given no store uses it.
public actor MemoryStore: Store {
    private(set) var values: [String: (value: Data, ends: Date)] = [:]
    private var claims: [String: (holder: String, ends: ContinuousClock.Instant)] = [:]

    public init() {}

    public func get(_ key: String) -> Data? {
        values[key].flatMap { $0.ends > Date() ? $0.value : nil }
    }

    public func put(_ key: String, _ value: Data, ends: Date) {
        values = values.filter { $0.value.ends > Date() }
        values[key] = (value, ends)
    }

    public func delete(_ key: String) -> Bool {
        values.removeValue(forKey: key).map { $0.ends > Date() } ?? false
    }

    public func keys(_ prefix: String) -> [String] {
        values.filter { $0.key.hasPrefix(prefix) && $0.value.ends > Date() }.map(\.key)
    }

    public func claim(_ key: String, holder: String, lasts: Duration) -> Bool {
        if let one = claims[key], one.holder != holder, one.ends > .now { return false }
        claims[key] = lasts > .zero ? (holder, .now + lasts) : nil

        return true
    }
}
