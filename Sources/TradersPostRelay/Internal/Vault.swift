import Crypto
import Foundation
import Logging

/// Encrypts what goes into the store, with AES-256-GCM. The key of a value is sealed with it, so nobody who can write to the
/// store can put the sign-in of one person in the place of another.
struct Vault: Sendable {
    static let shortestSecret = 32

    let store: any Store
    let logger: Logger
    /// As bytes, as the key of swift-crypto cannot be shared between threads in all versions.
    private let bytes: [UInt8]
    private var key: SymmetricKey { SymmetricKey(data: bytes) }

    init(store: (any Store)?, secret: String, logger: Logger) throws {
        let secret = store == nil ? newSecret() : secret
        guard secret.utf8.count >= Self.shortestSecret else { throw Unusable.secret }
        self.store = store ?? MemoryStore()
        self.logger = logger
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(secret.utf8)), info: Data("traderspost server store".utf8),
            outputByteCount: 32)
        bytes = key.withUnsafeBytes { Array($0) }
    }

    func save(_ key: String, _ value: some Encodable, ends: Date) async throws {
        // When it ends is sealed too, for a store that gives a value for too long.
        var plain = Data(withUnsafeBytes(of: Int64(ends.timeIntervalSince1970).bigEndian) { Array($0) })
        plain.append(try JSONEncoder().encode(value))
        let box = try AES.GCM.seal(plain, using: self.key, authenticating: Data(key.utf8))
        guard let sealed = box.combined else { throw Unusable.secret }
        try await within(Times.store) { [store] in try await store.put(key, sealed, ends: ends) }
    }

    /// Nil when there was none. One that was sealed with another secret counts as none, so that people sign in again.
    func load<Value: Decodable>(_ key: String, as _: Value.Type = Value.self) async throws -> Value? {
        let sealed = try await within(Times.store) { [store] in try await store.get(key) }
        guard let sealed, !sealed.isEmpty else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
            let plain = try? AES.GCM.open(box, using: self.key, authenticating: Data(key.utf8)), plain.count >= 8
        else {
            logger.warning("Something in the store was saved with another secret, and is left out.")

            return nil
        }
        let ends = plain.prefix(8).reduce(Int64(0)) { $0 << 8 | Int64($1) }
        guard Date().timeIntervalSince1970 < TimeInterval(ends) else { return nil }

        return try JSONDecoder().decode(Value.self, from: Data(plain.dropFirst(8)))
    }

    /// Loads a value that works once.
    func take<Value: Decodable>(_ key: String, as _: Value.Type = Value.self) async throws -> Value? {
        guard let value: Value = try await load(key) else { return nil }

        return try await delete(key) ? value : nil
    }

    @discardableResult
    func delete(_ key: String) async throws -> Bool {
        try await within(Times.store) { [store] in try await store.delete(key) }
    }

    func keys(_ prefix: String) async throws -> [String] {
        try await within(Times.store) { [store] in try await store.keys(prefix) }
    }

    func claim(_ key: String, holder: String, lasts: Duration) async throws -> Bool {
        try await within(Times.store) { [store] in try await store.claim(key, holder: holder, lasts: lasts) }
    }

    /// Waits until this process has the key for itself, and then does the work.
    func holding<Value: Sendable>(
        _ key: String, lasts: Duration, _ work: @Sendable () async throws -> Value
    ) async throws -> Value {
        let holder = newSecret()
        while try await !claim(key, holder: holder, lasts: lasts) {
            try await Task.sleep(for: .milliseconds(200))
        }
        do {
            let value = try await work()
            await giveBack(key, holder: holder)

            return value
        } catch {
            await giveBack(key, holder: holder)
            throw error
        }
    }

    func giveBack(_ key: String, holder: String) async {
        do {
            _ = try await toTheEnd { try await claim(key, holder: holder, lasts: .zero) }
        } catch {
            logger.warning("A claim was not given back, and runs out by itself: \(error)")
        }
    }
}

/// What is wrong with a configuration.
enum Unusable: Error, CustomStringConvertible {
    case secret
    case address(String)
    case allowed(String)

    var description: String {
        switch self {
        case .secret:
            "A store needs a secret of 32 characters or more, such as what `openssl rand -hex 32` prints."
        case .address(let address): "\(address) is not an address."
        case .allowed(let path): "\(path) is not a regular expression."
        }
    }
}
