import Foundation
import HTTPTypes
import Hummingbird
import TradersPost

/// Lets the devices connect. They get addresses and tickets of this server, in place of those of TradersPost.
struct Devices: Sendable {
    private static let subprotocol = "traderspost.v1"

    let sessions: Sessions
    private let address: String

    init(sessions: Sessions, address: String) {
        self.sessions = sessions
        // http becomes ws, and https becomes wss.
        self.address = "ws\(address.dropFirst(4))"
    }

    private struct Ticket: Codable {
        let session: String
        let endpoint: String
    }

    /// Changes the answer to the call that opens the live data. The call went to TradersPost with the token of the device, so
    /// somebody who lost access gets no further.
    func opened(_ answer: Data, for session: Session) async throws -> Data {
        // Never passed on as it is: there can be tickets of TradersPost in it.
        guard var body = Frame(answer), var endpoints = body["endpoints"].flatMap({ Frame($0) }) else {
            throw Refused.failed
        }
        let ends = Date() + Times.ticket
        for (name, value) in endpoints.fields {
            guard var endpoint = Frame(value) else { throw Refused.failed }
            let secret = newSecret()
            try await sessions.vault.save(
                "ticket/\(hash(secret))", Ticket(session: session.key, endpoint: name), ends: ends)
            endpoint.write("url", "\(address)/stream/\(name)")
            endpoint.write("ticket", secret)
            endpoint.write("expires_at", ends)
            endpoints[name] = endpoint.bytes
        }
        body["endpoints"] = endpoints.bytes

        return Data(body.bytes)
    }

    /// The sign-in of a ticket, once. Nil when it is not for this endpoint or too old, or the person signed out.
    func session(ofTicket secret: String, _ endpoint: StreamEndpoint) async throws -> Session? {
        let ticket: Ticket? = try await sessions.vault.take("ticket/\(hash(secret))")
        guard let ticket, ticket.endpoint == endpoint.rawValue else { return nil }

        return try await sessions.find(ticket.session, now: true)
    }

    /// Where a device connects. A browser can send the ticket only as a protocol, and others send a header. It is not a
    /// cookie, so any page may ask.
    func connect(_ request: HTTPRequest) async -> UpgradeHandler.Decision {
        let path = (request.path ?? "").prefix { $0 != "?" }
        let protocols = (request.headerFields[values: .secWebSocketProtocol].joined(separator: ","))
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let ticket =
            protocols.first { $0.hasPrefix("ticket.") }?.dropFirst("ticket.".count)
            ?? request.headerFields[.authorization]?.split(separator: " ", maxSplits: 1).last
        do {
            guard path.hasPrefix("/stream/"), let endpoint = StreamEndpoint(rawValue: String(path.dropFirst(8))) else {
                throw Refused.notFound
            }
            guard let ticket, let session = try await session(ofTicket: String(ticket), endpoint) else {
                throw Refused.noTicket
            }
            let member = try await sessions.member(of: session)

            return .accepted(subprotocol: protocols.contains(Self.subprotocol) ? Self.subprotocol : nil) { socket in
                let device = Device(socket, session: session, endpoint: endpoint, member: member)
                Task { await device.run(self) }
            }
        } catch {
            let (head, body) = Refused(error, log: sessions.app.logger).answer
            return .refused(head, body)
        }
    }
}
