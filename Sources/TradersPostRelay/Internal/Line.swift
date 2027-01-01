import Foundation
import TradersPost

/// One connection to TradersPost, for one kind of data of one person. Its `Member` changes it, and nobody else sees it.
final class Line {
    let endpoint: StreamEndpoint
    let feed: Feed
    /// Keeps the connection, until it is cancelled.
    var keeping: Task<Void, Never>?

    /// The connection that is open now, and what TradersPost said on it first.
    var connection: TappedConnection?
    var hello: Frame?
    var seats: [ObjectIdentifier: Seat] = [:]
    /// When the last device left.
    var lastLeft = ContinuousClock.now

    /// The subscriptions by the id that this server gave them, and by the one that TradersPost gave them.
    var asked: [String: Subscription] = [:]
    var known: [String: Subscription] = [:]
    var count = 0
    /// The accounts that a connection of this line has listed.
    var listed: Set<String> = []

    init(endpoint: StreamEndpoint, feed: Feed) {
        self.endpoint = endpoint
        self.feed = feed
    }

    func newID() -> String {
        count += 1

        return "sub-\(count)"
    }

    /// Takes a subscription away here, and at TradersPost when it knows it. One without an answer yet is taken away when the
    /// answer comes.
    func end(_ one: Subscription) {
        forget(one)
        if let id = one.given { connection?.ask(["op": "unsubscribe", "id": "end-\(id)", "subscription_id": id]) }
    }

    func forget(_ one: Subscription) {
        asked[one.upstream] = nil
        if let given = one.given { known[given] = nil }
        one.seat?.subscriptions[one.id] = nil
    }
}

/// What one device, or your own code when there is no seat, subscribed to.
final class Subscription {
    weak var seat: Seat?
    /// What the device calls it, and the id of the command it came with.
    let id: String
    let command: String?
    let what: Command
    /// The id this server gave it, and the one TradersPost gave it. A resync brings new ones.
    var upstream: String
    var given: String?
    var isAgain = false
    var resynced: ContinuousClock.Instant?

    init(seat: Seat?, id: String, command: String?, what: Command) {
        self.seat = seat
        self.id = id
        self.command = command
        self.what = what
        upstream = id
    }
}

/// A device on a line.
final class Seat {
    let device: Device
    var isGreeted = false
    var subscriptions: [String: Subscription] = [:]
    /// Each device gets numbers of its own, without the gaps that the messages of others would leave.
    private var numbers: [String: Int] = [:]

    init(_ device: Device) { self.device = device }

    private struct Context: Decodable {
        let connectionAccountId: String?
        let mode: String?
    }

    /// Gives orders and positions the next number of their account. The parts of a snapshot share one.
    func number(_ frame: inout Frame) {
        guard frame["seq"] != nil else { return }
        let context: Context? = frame.read("context")
        let channel: String? = frame.read("channel")
        let key = [context?.connectionAccountId, context?.mode, channel].map { $0 ?? "" }.joined(separator: " ")
        if (frame.read("part") ?? 0) < 2 { numbers[key, default: 0] += 1 }
        frame.write("seq", numbers[key] ?? 1)
    }

    func say(_ type: String, id: String?, _ more: KeyValuePairs<String, any Encodable> = [:]) {
        var frame = Frame(["type": type, "ts": Date()])
        if let id { frame.write("id", id) }
        for (name, value) in more { frame[name] = encoded(value) }
        device.send(frame)
    }

    func refuse(_ id: String?, _ code: String, _ message: String) {
        say("error", id: id, ["code": code, "message": message])
    }
}
