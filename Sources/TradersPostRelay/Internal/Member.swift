import Foundation
import Logging
import TradersPost

/// A person in this process: their sign-ins, their devices and their connections to TradersPost.
///
/// Behind all devices there is one connection for each kind of data, shared with your own code. It is made when somebody
/// needs it, and ends soon after nobody does. What a device subscribes to stays its own, so TradersPost sends each its own
/// snapshot.
actor Member {
    nonisolated let key: String
    nonisolated let account: Account
    nonisolated let signIns: SignIns
    nonisolated let client: TradersPostClient
    nonisolated let sessions: Sessions
    nonisolated var app: RelayConfiguration { sessions.app }

    private var lines: [StreamEndpoint: Line] = [:]
    /// How many devices are connected here, and since when there are none.
    private var devices = 0
    private var lastLeft = ContinuousClock.now
    private(set) var isStopped = false

    // What follows is for OwnCode.swift.
    var owned: [StreamEndpoint: [Subscription]] = [:]
    var own: OwnCode?
    var ownCount = 0
    var working: Task<Void, Never>?
    /// Wakes `work` before its time.
    var nap: Task<Void, Never>?

    init(key: String, account: Account, sessions: Sessions) throws {
        self.key = key
        self.account = account
        self.sessions = sessions
        let signIns = SignIns { [weak sessions] in await sessions?.drop($0) }
        self.signIns = signIns
        client = try sessions.client { try await signIns.token().token }
    }

    // MARK: The connections to TradersPost

    /// Makes the connection when there is none.
    func need(_ endpoint: StreamEndpoint) throws -> Line {
        if let line = lines[endpoint] { return line }
        let line = Line(endpoint: endpoint, feed: try Feed(endpoint: endpoint, signIns: signIns, sessions: sessions))
        lines[endpoint] = line
        line.keeping = Task { [feed = line.feed] in await feed.keep(for: self) }

        return line
    }

    func line(_ endpoint: StreamEndpoint) -> Line? { lines[endpoint] }

    func opened(_ connection: TappedConnection) {
        guard let line = lines[connection.endpoint] else { return }
        end(line, .restart, waiting: false)
        line.connection = connection
    }

    /// The devices would think that they are connected, with prices that are old. They connect again, and get a snapshot.
    /// Those that still wait for the first message can go on waiting when TradersPost is tried again.
    func lost(_ endpoint: StreamEndpoint, _ why: Closing, waiting: Bool = true) {
        if let line = lines[endpoint] { end(line, why, waiting: waiting) }
    }

    /// Disconnects the devices. What TradersPost called the subscriptions ends with the connection.
    private func end(_ line: Line, _ why: Closing, waiting: Bool = true) {
        for seat in line.seats.values where waiting || seat.isGreeted { leave(line, seat, why) }
        (line.connection, line.hello, line.asked, line.known) = (nil, nil, [:], [:])
    }

    /// Ends the connections that nobody needs.
    func settle() {
        for endpoint in Array(lines.keys) {
            guard let line = lines[endpoint], line.seats.isEmpty, owned[endpoint, default: []].isEmpty,
                line.lastLeft.duration(to: .now) >= app.times.linger
            else { continue }
            lines[endpoint] = nil
            line.keeping?.cancel()
        }
    }

    // MARK: What TradersPost says

    /// Gives a message to whom it is for.
    func heard(_ type: String, _ message: Frame, _ text: String, on connection: TappedConnection) {
        guard let line = lines[connection.endpoint], line.connection === connection else { return }
        switch type {
        case "hello": greet(line, message)
        case "subscribed": subscribed(line, message)
        case "error": refused(line, message)
        case "unsubscribed": ended(line, message)
        case "access.changed":
            for seat in line.seats.values where seat.isGreeted { seat.device.send(message) }
            own?.hear(text)
        case "reauthorized", "pong", "goodbye", "modified": break
        default: deliver(line, type, message, text)
        }
    }

    private struct Listed: Decodable { let connectionAccountId: String }

    private func greet(_ line: Line, _ hello: Frame) {
        line.hello = hello
        for seat in line.seats.values { greet(line, seat) }
        let accounts = Set((hello.read("accounts", as: [Listed].self) ?? []).map(\.connectionAccountId))
        let gone = line.listed.subtracting(accounts)
        line.listed.formUnion(accounts)
        for one in owned[line.endpoint, default: []] {
            one.given = nil
            line.asked[one.upstream] = one
            line.connection?.ask(one.what.without(gone).subscribe(as: one.upstream))
        }
    }

    private func subscribed(_ line: Line, _ message: Frame) {
        guard let given: String = message.read("subscription_id") else { return }
        guard let id: String = message.read("id"), let one = line.asked[id] else {
            // Nobody wants it any more.
            line.connection?.ask(["op": "unsubscribe", "id": "end-\(given)", "subscription_id": given])

            return
        }
        one.given = given
        line.known[given] = one
        // After a resync the device has its answer from the first time.
        guard let seat = one.seat, !one.isAgain else { return }
        var frame = message
        frame["id"] = one.command.map(encoded)
        frame.write("subscription_id", one.id)
        seat.device.send(frame)
    }

    /// Only the one who asked hears of it. The others, and the connection, go on.
    private func refused(_ line: Line, _ message: Frame) {
        guard let id: String = message.read("id"), let one = line.asked[id], let seat = one.seat else {
            app.logger.warning(
                "TradersPost refused \(message.read("id") ?? "something"): \(message.read("message") ?? "")")

            return
        }
        line.forget(one)
        var frame = message
        frame["id"] = one.command.map(encoded)
        seat.device.send(frame)
    }

    /// Only one that ended by itself is news: the others were asked for, and are answered already.
    private func ended(_ line: Line, _ message: Frame) {
        guard let given: String = message.read("subscription_id"), let one = line.known[given], let seat = one.seat
        else {
            return
        }
        line.forget(one)
        var frame = message
        frame.write("subscription_id", one.id)
        frame["id"] = nil
        seat.device.send(frame)
    }

    private func deliver(_ line: Line, _ type: String, _ message: Frame, _ text: String) {
        var isMine = false
        var theirs: [ObjectIdentifier: (seat: Seat, ids: [String], isAgain: Bool)] = [:]
        for given in message.read("subscriptions", as: [String].self) ?? [] {
            guard let one = line.known[given] else { continue }
            if let seat = one.seat {
                let before = theirs[ObjectIdentifier(seat)]
                theirs[ObjectIdentifier(seat)] = (
                    seat, (before?.ids ?? []) + [one.id], before?.isAgain ?? false || one.isAgain
                )
            } else {
                isMine = true
            }
        }
        for (seat, ids, isAgain) in theirs.values {
            var frame = message
            frame.write("subscriptions", ids)
            // To TradersPost a resync is a new subscription, but the device asked for this snapshot. Later ones have reasons
            // of their own.
            if isAgain, type == "snapshot", frame.read("reason") == "subscribe" {
                frame.write("reason", "client_requested")
            }
            seat.number(&frame)
            seat.device.send(frame)
        }
        if isMine { own?.hear(text) }
    }

    // MARK: The devices

    /// Gives a device its place. False when this person is over.
    func seat(_ device: Device) throws {
        guard !isStopped else { throw Refused.notReady }
        let line = try need(device.endpoint)
        let seat = Seat(device)
        line.seats[ObjectIdentifier(device)] = seat
        devices += 1
        need()
        if line.hello != nil { greet(line, seat) }
    }

    private func greet(_ line: Line, _ seat: Seat) {
        guard !seat.isGreeted, var hello = line.hello else { return }
        seat.isGreeted = true
        hello.write("session_id", newSecret())
        hello.write("expires_at", Date() + app.times.device.seconds)
        seat.device.greet(hello)
    }

    func isGreeted(_ device: Device) -> Bool {
        lines[device.endpoint]?.seats[ObjectIdentifier(device)]?.isGreeted ?? true
    }

    /// Takes a device off its line, when it is still there.
    func leave(_ device: Device, _ why: Closing) {
        guard let line = lines[device.endpoint], let seat = line.seats[ObjectIdentifier(device)] else { return }
        leave(line, seat, why)
    }

    private func leave(_ line: Line, _ seat: Seat, _ why: Closing) {
        seat.device.end(why)
        line.seats[ObjectIdentifier(seat.device)] = nil
        for one in seat.subscriptions.values { line.end(one) }
        devices -= 1
        line.lastLeft = .now
        lastLeft = .now
        // The line ends a little later when nobody needs it any more.
        Task { [linger = app.times.linger] in
            try? await Task.sleep(for: linger)
            settle()
            nap?.cancel()
        }
    }

    /// Does what a device asks.
    func hear(_ asked: Command, from device: Device) {
        guard let line = lines[device.endpoint], let seat = line.seats[ObjectIdentifier(device)] else { return }
        switch asked.op {
        case "ping": seat.say("pong", id: asked.id)
        case "visibility": break
        case "subscribe":
            guard asked.isWhole else {
                let why = "Quotes and bars need symbols, and bars a timeframe."

                return seat.refuse(asked.id, "validation_failed", why)
            }
            let one = Subscription(seat: seat, id: line.newID(), command: asked.id, what: asked)
            seat.subscriptions[one.id] = one
            line.asked[one.upstream] = one
            line.connection?.ask(one.what.subscribe(as: one.upstream))
        case "unsubscribe", "resync":
            guard let one = asked.subscriptionId.flatMap({ seat.subscriptions[$0] }) else {
                return seat.refuse(asked.id, "not_found", "There is no such subscription.")
            }
            if asked.op == "unsubscribe" {
                line.end(one)
                seat.say("unsubscribed", id: asked.id, ["subscription_id": one.id])
            } else if let last = one.resynced, last.duration(to: .now) < app.times.resync {
                seat.refuse(asked.id, "rate_limited", "Wait 5 seconds between two of these.")
            } else {
                resync(line, seat, one)
            }
        default: seat.refuse(asked.id, "invalid_command", "This server does not know this command.")
        }
    }

    /// Subscribes once more, which brings a snapshot for this device alone.
    private func resync(_ line: Line, _ seat: Seat, _ one: Subscription) {
        line.end(one)
        (one.upstream, one.given, one.isAgain, one.resynced) = (line.newID(), nil, true, .now)
        seat.subscriptions[one.id] = one
        line.asked[one.upstream] = one
        line.connection?.ask(one.what.subscribe(as: one.upstream))
    }

    // MARK: The end

    /// Ends the live data of a sign-in. Nothing is left here after the last one.
    func left(_ session: Session, isLast: Bool) async {
        for line in lines.values {
            for seat in line.seats.values where seat.device.session === session { leave(line, seat, .removed) }
        }
        if isLast { await stop(.removed) }
    }

    /// Disconnects the devices, and returns when your own code has stopped.
    func stop(_ why: Closing = .restart) async {
        isStopped = true
        for line in lines.values {
            end(line, why)
            line.keeping?.cancel()
        }
        lines = [:]
        nap?.cancel()
        own?.stop()
        await working?.value
    }

    /// Whether your own code should run for this person.
    var isWanted: Bool {
        !isStopped && (app.alwaysOn || devices > 0 || lastLeft.duration(to: .now) < app.times.linger)
    }
}
