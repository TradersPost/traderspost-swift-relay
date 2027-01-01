import Hummingbird
import HummingbirdCore
import NIOCore
import ServiceLifecycle

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The web server of a relay.
struct RelayService: Service {
    let sessions: Sessions
    let front: Front
    let host: String
    let port: Int
    let onRunning: @Sendable (Int) async -> Void

    func run() async throws {
        let (devices, app) = (front.devices, sessions.app)
        let limits = SocketHandler.Limits(
            silent: .init(app.times.silent), closing: .init(app.times.closing))
        // At most half of them, as a device can need a connection to TradersPost too. The next ones wait.
        let most = openFiles() / 2
        let server = Application(
            responder: front.responder(),
            server: .http1(
                configuration: .init(
                    additionalChannelHandlers: [UpgradeHandler(limits: limits) { await devices.connect($0) }])),
            configuration: .init(
                address: .hostname(host, port: port), backlog: 1024,
                availableConnectionsDelegate: MaximumAvailableConnections(most)),
            onServerRunning: { channel in await onRunning(channel.localAddress?.port ?? port) },
            logger: app.logger)
        await sessions.watch()
        try await withTaskCancellationOrGracefulShutdownHandler {
            do {
                try await server.run()
            } catch {
                await sessions.stop()
                throw error
            }
        } onCancelOrGracefulShutdown: {
            // Your own code stops at once, and does not wait for the calls that are still on their way.
            Task { await sessions.stop() }
        }
        await sessions.stop()
    }
}

/// How many files and connections this process may have open. It first asks for as many as it can get.
private func openFiles() -> Int {
    var limit = rlimit()
    #if canImport(Darwin)
        let kind = RLIMIT_NOFILE
        let most = rlim_t(OPEN_MAX)
    #else
        let kind = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        let most = rlim_t(1 << 20)
    #endif
    guard getrlimit(kind, &limit) == 0 else { return 1024 }
    if limit.rlim_cur < min(most, limit.rlim_max) {
        limit.rlim_cur = min(most, limit.rlim_max)
        _ = setrlimit(kind, &limit)
        _ = getrlimit(kind, &limit)
    }

    return Int(min(limit.rlim_cur, 1 << 20))
}
