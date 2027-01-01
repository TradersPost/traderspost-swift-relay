import Crypto
import Foundation
import HTTPTypes
import NIOCore
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import NIOWebSocket

/// Turns an HTTP connection into a WebSocket when a client asks for it. Until then it lets everything through.
///
/// The upgrader that comes with SwiftNIO only looks at the first request of a connection, which a proxy may have used before,
/// and the one of Hummingbird cannot say why it refuses. TradersPost says 401 for a bad ticket, and a client goes by that.
final class UpgradeHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPRequestPart
    typealias InboundOut = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart
    typealias OutboundOut = HTTPResponsePart

    enum Decision: Sendable {
        case accepted(subprotocol: String?, @Sendable (Socket) -> Void)
        case refused(HTTPResponse, ByteBuffer)
    }

    private enum State { case http, deciding, webSocket }

    private let decide: @Sendable (HTTPRequest) async -> Decision
    private let limits: SocketHandler.Limits
    private let idle: TimeAmount
    private var state = State.http
    /// The calls that are not answered yet.
    private var open = 0
    private var resting: Scheduled<Void>?

    init(
        limits: SocketHandler.Limits, idle: TimeAmount = .seconds(75),
        _ decide: @escaping @Sendable (HTTPRequest) async -> Decision
    ) {
        self.limits = limits
        self.idle = idle
        self.decide = decide
    }

    // MARK: A connection that nobody uses

    func handlerAdded(context: ChannelHandlerContext) { rest(context) }
    func handlerRemoved(context _: ChannelHandlerContext) { resting?.cancel() }

    func channelInactive(context: ChannelHandlerContext) {
        resting?.cancel()
        context.fireChannelInactive()
    }

    private func rest(_ context: ChannelHandlerContext) {
        resting?.cancel()
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        resting = context.eventLoop.scheduleTask(in: idle) { bound.value.close(promise: nil) }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if case .end = unwrapOutboundIn(data) {
            open -= 1
            if open == 0 { rest(context) }
        }
        context.write(data, promise: promise)
    }

    // MARK: The upgrade

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard state == .http else { return }
        guard case .head(let request) = unwrapInboundIn(data) else { return context.fireChannelRead(data) }
        guard request.method == .get, request.headerFields[.upgrade]?.lowercased() == "websocket", open == 0,
            let key = request.headerFields[.secWebSocketKey], request.headerFields[.secWebSocketVersion] == "13"
        else {
            open += 1
            resting?.cancel()

            return context.fireChannelRead(data)
        }
        state = .deciding
        let decision = context.eventLoop.makePromise(of: Decision.self)
        decision.completeWithTask { [decide] in await decide(request) }
        let bound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        decision.futureResult.whenSuccess { decision in
            let (handler, context) = bound.value
            guard context.channel.isActive else { return }
            switch decision {
            case .accepted(let name, let opened): handler.upgrade(context, key: key, subprotocol: name, opened)
            case .refused(let head, let body): handler.refuse(context, head, body)
            }
        }
    }

    private func refuse(_ context: ChannelHandlerContext, _ head: HTTPResponse, _ body: ByteBuffer) {
        var head = head
        head.headerFields[.connection] = "close"
        head.headerFields[.contentLength] = "\(body.readableBytes)"
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.body(body)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).thenClose(context)
    }

    private func upgrade(
        _ context: ChannelHandlerContext, key: String, subprotocol: String?, _ opened: (Socket) -> Void
    ) {
        resting?.cancel()
        state = .webSocket
        let accept = Insecure.SHA1.hash(data: Data("\(key)258EAFA5-E914-47DA-95CA-C5AB0DC85B11".utf8))
        var headers: HTTPFields = [
            .connection: "Upgrade", .upgrade: "websocket",
            .secWebSocketAccept: Data(accept).base64EncodedString(),
        ]
        headers[.secWebSocketProtocol] = subprotocol
        context.write(
            wrapOutboundOut(.head(HTTPResponse(status: .switchingProtocols, headerFields: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        let socket = SocketHandler(limits)
        let pipeline = context.pipeline.syncOperations
        do {
            // The frames go where the bytes are, before this handler. What is after it gets nothing any more.
            let http: [any RemovableChannelHandler] = [
                try pipeline.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self),
                try pipeline.handler(type: HTTPResponseEncoder.self),
                try pipeline.handler(type: HTTP1ToHTTPServerCodec.self),
            ]
            for handler in http { pipeline.removeHandler(handler, promise: nil) }
            try pipeline.addHandlers(
                [
                    WebSocketFrameEncoder(),
                    ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: SocketHandler.Limits.largestMessage)),
                    NIOWebSocketFrameAggregator(
                        minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 64,
                        maxAccumulatedFrameSize: SocketHandler.Limits.largestMessage),
                    socket,
                ], position: .before(self))
            opened(socket.socket(on: context.eventLoop))
        } catch {
            context.close(promise: nil)
        }
    }
}

extension EventLoopFuture<Void> {
    fileprivate func thenClose(_ context: ChannelHandlerContext) {
        let bound = NIOLoopBound(context, eventLoop: eventLoop)
        whenComplete { _ in bound.value.close(promise: nil) }
    }
}
