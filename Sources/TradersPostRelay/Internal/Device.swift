import Foundation
import NIOConcurrencyHelpers
import NIOCore
import TradersPost

/// A device that is connected for one kind of data.
final class Device: Sendable {
    let session: Session
    let endpoint: StreamEndpoint
    private let socket: Socket
    private let member: Member
    private let times: Times
    /// Ends the connection when the device did not show in time that it may still see the account.
    private let expiry = NIOLockedValueBox<Task<Void, Never>?>(nil)

    init(_ socket: Socket, session: Session, endpoint: StreamEndpoint, member: Member) {
        self.socket = socket
        self.session = session
        self.endpoint = endpoint
        self.member = member
        times = member.app.times
    }

    /// Never waits: one slow device must not hold up the others.
    func send(_ frame: Frame) { socket.send(ByteBuffer(bytes: frame.bytes)) }
    func end(_ why: Closing) { socket.end(why) }

    func greet(_ hello: Frame) {
        expire()
        send(hello)
    }

    /// Serves the device until its connection ends.
    func run(_ devices: Devices) async {
        do {
            // Before its place, so that a sign-out that comes now finds it.
            try await member.seat(self)
        } catch {
            return end(.restart)
        }
        guard await member.signIns.contains(session) else { return await member.leave(self, .removed) }
        let waiting = Task { [times] in
            try await Task.sleep(for: times.hello)
            if await !member.isGreeted(self) { await member.leave(self, .restart) }
        }
        let checking = Task { [times] in
            while true {
                try await Task.sleep(for: times.check)
                // This ends its live data when the person signed out in another process.
                _ = try? await devices.sessions.find(session.key)
            }
        }
        for await message in socket.messages {
            guard let asked: Command = try? decoded(Array(message.readableBytesView)) else {
                await member.leave(self, .protocolError)
                break
            }
            if asked.op == "reauthorize" {
                await reauthorize(asked, devices)
            } else {
                await member.hear(asked, from: self)
            }
        }
        await member.leave(self, .normal)
        waiting.cancel()
        checking.cancel()
        expiry.withLockedValue { $0 }?.cancel()
    }

    private func expire() {
        let next = Task { [weak self, times] in
            guard (try? await Task.sleep(for: times.device)) != nil, let self else { return }
            await member.leave(self, .sessionEnded)
        }
        expiry.withLockedValue { old in
            old?.cancel()
            old = next
        }
    }

    private func reauthorize(_ asked: Command, _ devices: Devices) async {
        let seat = Seat(self)
        do {
            guard try await devices.session(ofTicket: asked.ticket ?? "", endpoint) === session else {
                return seat.refuse(asked.id, "invalid_ticket", "Open a new streaming session.")
            }
        } catch {
            member.app.logger.warning("A device could not show that it is still signed in: \(error)")

            return seat.refuse(asked.id, "invalid_ticket", "Open a new streaming session.")
        }
        expire()
        seat.say("reauthorized", id: asked.id, ["expires_at": Date() + times.device.seconds])
    }
}
