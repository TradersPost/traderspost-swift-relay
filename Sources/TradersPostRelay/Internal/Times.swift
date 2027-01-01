import Foundation

/// How long things last. The tests make some shorter.
struct Times: Sendable {
    /// A process that dies without a word keeps its people this long. Then another process goes on.
    var claimLasts = Duration.seconds(60)
    var claimEvery = Duration.seconds(15)
    /// How long a connection to TradersPost stays when the last device left. A page that is loaded again, or a short loss,
    /// then costs nothing.
    var linger = Duration.seconds(30)
    /// How long a process goes on with a sign-in that ended in another one.
    var check = Duration.seconds(60)
    /// TradersPost answers a repeated resync within 5 seconds with a refusal, and so does this server.
    var resync = Duration.seconds(5)
    /// How long a device waits for the connection to TradersPost.
    var hello = Duration.seconds(10)
    /// A device pings every 20 seconds or so.
    var silent = Duration.seconds(75)
    /// How long a device may take to answer that its connection closes.
    var closing = Duration.seconds(5)
    /// A device shows this often that it may still see the account: TradersPost is asked with the token of that device.
    var device = Duration.seconds(15 * 60)
    /// TradersPost deletes an app that nobody signed in to for 30 days.
    var registered: TimeInterval = 29 * 24 * 3600

    static let request = Duration.seconds(30)
    static let store = Duration.seconds(10)
    /// A renewal is one call, a look in the store and a few tries to save, and no other process renews meanwhile.
    static let renewal = request + store * 4
    /// A token that ends this soon is renewed first.
    static let renewBefore: TimeInterval = 60
    static let signIn: TimeInterval = 600
    static let session: TimeInterval = 30 * 24 * 3600
    /// A ticket opens one connection, soon after it was given.
    static let ticket: TimeInterval = 60
    static let longestWait = Duration.seconds(30)
}

extension Duration {
    var seconds: TimeInterval { TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18 }
}

struct TimedOut: Error {}

/// Gives up after `limit`, also when the work does not listen to that.
func within<Value: Sendable>(
    _ limit: Duration, _ work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let (first, answer) = AsyncThrowingStream<Value, any Error>.makeStream()
    let working = Task {
        do {
            answer.yield(try await work())
            answer.finish()
        } catch {
            answer.finish(throwing: error)
        }
    }
    let timer = Task {
        try await Task.sleep(for: limit)
        answer.finish(throwing: TimedOut())
    }
    defer {
        timer.cancel()
        working.cancel()
    }
    for try await value in first { return value }
    throw CancellationError()
}

/// Goes on when the caller is cancelled.
func toTheEnd<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await Task { try await work() }.value
}
