import TradersPost

/// What a device can ask, as at TradersPost.
struct Command: Decodable {
    var op: String
    var id: String?
    var subscriptionId: String?
    var ticket: String?
    var channels: [String]?
    var symbols: [String]?
    var accounts: Accounts?
    var sources: [String]?
    var assetClasses: [String]?
    var events: [String]?
    var minIntervalMs: Int?
    var timeframe: String?
    var session: String?

    /// Ids, or ids with a mode. "all" is the same as none.
    enum Accounts: Decodable {
        case all
        case only([One])

        struct One: Codable {
            var connectionAccountId: String
            var mode: String?

            init(from decoder: any Decoder) throws {
                if let id = try? decoder.singleValueContainer().decode(String.self) {
                    connectionAccountId = id
                } else {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    connectionAccountId = try fields.decode(String.self, forKey: .connectionAccountId)
                    mode = try fields.decodeIfPresent(String.self, forKey: .mode)
                }
            }

            private enum CodingKeys: String, CodingKey { case connectionAccountId, mode }

            init(_ id: String) { connectionAccountId = id }

            func encode(to encoder: any Encoder) throws {
                guard let mode else {
                    var id = encoder.singleValueContainer()
                    return try id.encode(connectionAccountId)
                }
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(connectionAccountId, forKey: .connectionAccountId)
                try fields.encode(mode, forKey: .mode)
            }
        }

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self), text == "all" {
                self = .all
            } else {
                self = .only(try value.decode([One].self))
            }
        }
    }

    /// What your own code subscribes to.
    init(_ subscription: StreamSubscription) {
        op = "subscribe"
        channels = subscription.channels.map(\.rawValue)
        symbols = subscription.symbols.isEmpty ? nil : subscription.symbols
        if case .only(let ids) = subscription.accounts { accounts = .only(ids.map(Accounts.One.init)) }
        sources = subscription.sources
        assetClasses = subscription.assetClasses
        events = subscription.events?.map(\.rawValue)
        minIntervalMs = subscription.minIntervalMs
        timeframe = subscription.timeframe?.rawValue
        session = subscription.session?.rawValue
    }

    /// Whether TradersPost would refuse it. A bar needs to know how long it is, and both need symbols.
    var isWhole: Bool {
        let channels = channels ?? []
        let hasBars = channels.contains("bars")

        return !(hasBars || channels.contains("quotes"))
            || (symbols?.isEmpty == false && (!hasBars || timeframe != nil))
    }

    /// The same without accounts that are gone, as TradersPost refuses all of it for one of them. What has nothing left stays
    /// as it is, and is refused: asking for no account would ask for all.
    func without(_ gone: Set<String>) -> Command {
        guard case .only(let all)? = accounts else { return self }
        let left = all.filter { !gone.contains($0.connectionAccountId) }
        guard !left.isEmpty else { return self }
        var less = self
        less.accounts = .only(left)

        return less
    }

    func subscribe(as id: String) -> Frame {
        var frame = Frame(["op": "subscribe", "id": id])
        frame["channels"] = channels.map(encoded)
        frame["symbols"] = symbols.map(encoded)
        if case .only(let some)? = accounts { frame["accounts"] = encoded(some) }
        frame["sources"] = sources.map(encoded)
        frame["asset_classes"] = assetClasses.map(encoded)
        frame["events"] = events.map(encoded)
        frame["min_interval_ms"] = minIntervalMs.map(encoded)
        frame["timeframe"] = timeframe.map(encoded)
        frame["session"] = session.map(encoded)

        return frame
    }
}
