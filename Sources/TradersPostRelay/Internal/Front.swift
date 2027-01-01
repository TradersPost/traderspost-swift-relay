import HTTPTypes
import Hummingbird
import Logging
import NIOConcurrencyHelpers

/// Looks at every request first, and gives it to whom it is for.
final class Front: Sendable {
    typealias Calling = @Sendable (Router<BasicRequestContext>) -> Void

    let calls: Calls
    let devices: Devices
    /// Your own calls.
    let yours = NIOLockedValueBox<[Calling]>([])
    private let signIn: SignIn
    private let log: Logger

    init(signIn: SignIn, calls: Calls, devices: Devices, log: Logger) {
        self.signIn = signIn
        self.calls = calls
        self.devices = devices
        self.log = log
    }

    func responder() -> CallbackResponder<BasicRequestContext> {
        let router = Router()
        router.add(middleware: Explaining(log: log))
        for add in yours.withLockedValue({ $0 }) { add(router) }
        let yours = router.buildResponder()

        return CallbackResponder { [self] request, context in
            var answer: Response
            if request.method == .options, request.headers[.accessControlRequestMethod] != nil {
                answer = Self.preflight(request)
            } else {
                do {
                    answer = try await respond(request, context, yours: yours)
                } catch {
                    answer = Refused(error, log: log).response
                }
            }
            // Any page may ask, as only the client has a token. There are no cookies.
            answer.headers[.accessControlAllowOrigin] = "*"
            answer.headers[.accessControlExposeHeaders] = "*"

            return answer
        }
    }

    private func respond(
        _ request: Request, _ context: BasicRequestContext, yours: some HTTPResponder<BasicRequestContext>
    ) async throws -> Response {
        let path = (request.head.path ?? "").prefix { $0 != "?" }
        // These calls are judged as they came.
        if path.hasPrefix("/v1/") { return try await calls.passOn(request) }
        guard !path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().dropLast().contains(""),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Refused.notFound }
        // A WebSocket never comes here. This is a request without an upgrade.
        if path.hasPrefix("/stream/") { throw Refused(426, "upgrade_required", "Connect here with a WebSocket.") }
        if let answer = try await signIn.respond(to: request, path: path) { return answer }

        return try await yours.respond(to: request, context: context)
    }

    private static func preflight(_ request: Request) -> Response {
        var headers: HTTPFields = [
            .accessControlAllowMethods: "GET, POST, PUT, PATCH, DELETE", .accessControlMaxAge: "600",
        ]
        headers[.accessControlAllowHeaders] = request.headers[.accessControlRequestHeaders]

        return Response(status: .noContent, headers: headers)
    }
}

/// Says what went wrong in a call of your own as in all others, and not as Hummingbird does.
private struct Explaining: RouterMiddleware {
    let log: Logger

    func handle(
        _ request: Request, context: BasicRequestContext,
        next: (Request, BasicRequestContext) async throws -> Response
    ) async throws -> Response {
        do { return try await next(request, context) } catch { throw Refused(error, log: log) }
    }
}
