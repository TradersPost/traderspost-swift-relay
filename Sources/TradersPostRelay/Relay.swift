import HTTPTypes
import Hummingbird
import Logging
import ServiceLifecycle

/// Stands between the client of an app and TradersPost, in the server of that app.
///
/// To the client it looks like TradersPost, so the client uses the TradersPost SDK as always, with another address. The
/// sign-in, the calls and the live data all go through it, and code of yours can stand in the way of a call, hear what happens
/// and act on it, also when no client is there.
///
/// It connects to nothing before it is needed.
public final class Relay: Sendable {
    let sessions: Sessions
    private let front: Front
    private let logger: Logger

    /// - Throws: when the configuration cannot work, such as a store without a secret.
    public init(_ configuration: RelayConfiguration) throws {
        let address = configuration.address.trimmingEnd("/")
        guard address.hasPrefix("http://") || address.hasPrefix("https://") else { throw Unusable.address(address) }
        logger = configuration.logger
        sessions = try Sessions(configuration)
        let devices = Devices(sessions: sessions, address: address)
        front = Front(
            signIn: SignIn(sessions: sessions, address: address),
            calls: try Calls(sessions: sessions, devices: devices), devices: devices, log: configuration.logger)
    }

    /// Adds a call of your own, such as `relay.handle(.get, "/hello")`, for people who are signed in. Add them before the
    /// server runs. `context.parameters` has the parts of a path such as `/trades/{id}`.
    public func handle<Answer: ResponseGenerator>(
        _ method: HTTPRequest.Method, _ path: RouterPath,
        _ answer: @escaping @Sendable (Request, BasicRequestContext, Person) async throws -> Answer
    ) {
        front.yours.withLockedValue { yours in
            yours.append { [calls = front.calls] router in
                router.on(path, method: method) { request, context in
                    try await answer(request, context, calls.person(of: request))
                }
            }
        }
    }

    /// Runs a web server until the process is told to stop. Your own code then stops, and another process can go on with it
    /// at once.
    public func serve(
        host: String = "127.0.0.1", port: Int, onRunning: @escaping @Sendable (_ port: Int) async -> Void = { _ in }
    ) async throws {
        try await ServiceGroup(
            services: [service(host: host, port: port, onRunning: onRunning)],
            gracefulShutdownSignals: [.sigterm, .sigint], logger: logger
        ).run()
    }

    /// The same as a service, for a program that runs more than this.
    public func service(
        host: String = "127.0.0.1", port: Int, onRunning: @escaping @Sendable (_ port: Int) async -> Void = { _ in }
    ) -> some Service {
        RelayService(sessions: sessions, front: front, host: host, port: port, onRunning: onRunning)
    }
}
