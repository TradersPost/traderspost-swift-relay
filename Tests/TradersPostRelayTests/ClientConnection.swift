import NIOCore
import NIOPosix

/// A bare connection to a server, for what no client would send.
enum ClientConnection {
    static func open(
        port: Int, isDeaf: Bool = false, _ heard: @escaping @Sendable (String) -> Void
    ) async throws -> any Channel {
        try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .channelOption(.autoRead, value: !isDeaf)
            .channelOption(.socketOption(.so_rcvbuf), value: 4096)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Listener(heard))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()
    }

    private final class Listener: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        private let heard: @Sendable (String) -> Void

        init(_ heard: @escaping @Sendable (String) -> Void) { self.heard = heard }

        func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
            heard(String(buffer: unwrapInboundIn(data)))
        }
    }
}

extension ByteBuffer {
    /// A text frame of a client, short and with a mask of zeros.
    init(text: String) {
        self.init(bytes: [0x81, 0x80 | UInt8(text.utf8.count), 0, 0, 0, 0] + Array(text.utf8))
    }
}
