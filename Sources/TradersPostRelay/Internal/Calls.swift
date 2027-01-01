import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOFoundationCompat
import TradersPost

/// Sends the allowed calls to TradersPost, once each. They are never repeated: an order without an answer may have reached
/// the broker.
final class Calls: Sendable {
    private static let largest = 1 << 20
    private static let sentOn = ["accept", "content-type", "idempotency-key"].compactMap { HTTPField.Name($0) }
    private static let sentBack = ["content-type", "retry-after", "x-request-id"].compactMap { HTTPField.Name($0) }
    /// The parts of a path that lead to another one: . and .., also between encoded slashes, and %2e, which stands for a
    /// dot. No pattern of `allowed` can let them through.
    private static let elsewhere = #"(?i)%2e|(?:^|[/\\]|%2f|%5c)\.\.?(?:$|[/\\]|%2f|%5c)"#

    private let sessions: Sessions
    private let devices: Devices
    private let http: HTTPClient
    private let allowed: [(method: HTTPRequest.Method, path: NSRegularExpression)]
    private let elsewhere: NSRegularExpression

    init(sessions: Sessions, devices: Devices) throws {
        self.sessions = sessions
        self.devices = devices
        elsewhere = try NSRegularExpression(pattern: Self.elsewhere)
        allowed = try sessions.app.allowed.map { one in
            guard let path = try? NSRegularExpression(pattern: #"\A(?:\#(one.path))\z"#) else {
                throw Unusable.allowed(one.path)
            }

            return (one.method, path)
        }
        // Last, as it has to be shut down.
        http = Self.client()
    }

    deinit { http.shutdown { _ in } }

    /// It sends a call once and never again by itself, which `URLSession` does not promise, and follows no redirect. In
    /// HTTP/2 a server can ask for a call again, so it speaks HTTP/1.1.
    static func client() -> HTTPClient {
        var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
        configuration.httpVersion = .http1Only
        configuration.networkFrameworkWaitForConnectivity = false
        configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 100
        configuration.connectionPool.idleTimeout = .seconds(30)

        return HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
    }

    static func body(of request: Request) async throws -> ByteBuffer {
        do {
            return try await request.body.collect(upTo: largest)
        } catch is NIOTooManyBytesError {
            throw Refused(413, "too_large", "The call is too large.")
        } catch {
            throw Refused(400, "invalid_request", "The call did not arrive whole.")
        }
    }

    func passOn(_ request: Request) async throws -> Response {
        let session = try await session(of: request)
        // As it came, and not decoded.
        let target = request.head.path ?? ""
        let path = String(target.prefix { $0 != "?" })
        guard !elsewhere.fits(path), allowed.contains(where: { $0.method == request.method && $0.path.fits(path) })
        else { throw Refused(403, "not_allowed_here", "The server of this app does not pass on this call.") }
        var body = try await Self.body(of: request)
        // Opening live data changes nothing, and is not for your own code.
        let isOpening = request.method == .post && path == "/v1/streaming/sessions"
        let app = sessions.app
        var change: Change?
        if request.method != .get, !isOpening, app.before != nil || app.after != nil {
            var one = Change(
                person: Person(member: try await sessions.member(of: session)), method: request.method, path: path,
                body: Data(buffer: body))
            try await app.before?(&one)
            body = ByteBuffer(data: one.body)
            change = one
        }

        // A call that is on its way is not cut off when the client gives up.
        return try await toTheEnd { [self, request, body, change] in
            var (answer, content) = try await send(request, target, body, session)
            if isOpening, answer.status == .created {
                let ours = try await devices.opened(Data(buffer: content), for: session)
                answer.headerFields[.contentType] = "application/json"
                answer.headerFields[.cacheControl] = "no-store"
                content = ByteBuffer(data: ours)
            }
            if var change, let after = app.after {
                (change.status, change.answer) = (answer.status.code, Data(buffer: content))
                await guarding(app.logger) { [change] in try await after(change) }
            }

            return Response(status: answer.status, headers: answer.headerFields, body: .init(byteBuffer: content))
        }
    }

    private func send(
        _ request: Request, _ target: String, _ body: ByteBuffer, _ session: Session
    ) async throws -> (HTTPResponse, ByteBuffer) {
        var call = HTTPClientRequest(url: sessions.api + target)
        call.method = .init(rawValue: request.method.rawValue)
        for name in Self.sentOn {
            if let value = request.headers[name] { call.headers.add(name: name.rawName, value: value) }
        }
        do {
            call.headers.add(name: "authorization", value: "Bearer \(try await session.accessToken())")
            if body.readableBytes > 0 { call.body = .bytes(body) }
            let answer = try await http.execute(call, timeout: .init(Times.request))
            var headers = HTTPFields()
            for name in Self.sentBack {
                if let value = answer.headers.first(name: name.rawName) { headers[name] = value }
            }

            return (
                HTTPResponse(status: .init(code: Int(answer.status.code)), headerFields: headers),
                try await answer.body.collect(upTo: .max)
            )
        } catch let error as Refused {
            throw error
        } catch {
            sessions.app.logger.warning("TradersPost did not answer: \(error)")
            throw Refused.noAnswer
        }
    }

    // MARK: Who it is

    private func session(of request: Request) async throws -> Session {
        let sent = (request.headers[.authorization] ?? "").split(separator: " ", maxSplits: 1)
        guard sent.count == 2, sent[0].lowercased() == "bearer" else { throw Refused.nobody }
        let session: Session?
        do {
            session = try await sessions.find(hash(String(sent[1])))
        } catch {
            sessions.app.logger.warning("The store did not say who it is: \(error)")
            throw Refused.notReady
        }
        guard let session else { throw Refused.nobody }

        return session
    }

    /// The person who sent the request. Throws a 401 when nobody is signed in, or the sign-in has ended.
    func person(of request: Request) async throws -> Person {
        let session = try await session(of: request)
        // Renewed here if needed, so that a sign-in that has ended is a 401 and not a failed call.
        _ = try await session.accessToken()

        return Person(member: try await sessions.member(of: session))
    }
}

extension NSRegularExpression {
    fileprivate func fits(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
