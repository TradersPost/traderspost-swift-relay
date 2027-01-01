import NIOCore
import NIOWebSocket

/// A WebSocket of a client. It can be used from anywhere.
final class Socket: Sendable {
    /// What the client sends. It ends with the connection.
    let messages: AsyncStream<ByteBuffer>
    private let eventLoop: any EventLoop
    private let handler: NIOLoopBound<SocketHandler>

    fileprivate init(_ handler: SocketHandler, messages: AsyncStream<ByteBuffer>, eventLoop: any EventLoop) {
        self.messages = messages
        self.eventLoop = eventLoop
        self.handler = NIOLoopBound(handler, eventLoop: eventLoop)
    }

    /// Never waits. A client that is too far behind is disconnected.
    func send(_ text: ByteBuffer) { eventLoop.execute { self.handler.value.send(text) } }

    /// Says why before it closes, as TradersPost does.
    func end(_ why: Closing) { eventLoop.execute { self.handler.value.end(why) } }
}

/// Reads and writes the frames of one WebSocket, on its event loop.
final class SocketHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    struct Limits: Sendable {
        /// What a client may be behind before it is cut off. It then connects again and gets a snapshot.
        var behind = 1024
        /// How long the client may take nothing.
        var stuck = TimeAmount.seconds(10)
        /// How long the client may say nothing.
        var silent: TimeAmount
        /// How long the client may take to answer that the connection closes.
        var closing = TimeAmount.seconds(5)
        /// What a client may ask before it is answered.
        var waiting = 256
        static let largestMessage = 32 * 1024
    }

    private let limits: Limits
    private let incoming: AsyncStream<ByteBuffer>.Continuation
    private let messages: AsyncStream<ByteBuffer>
    private var context: ChannelHandlerContext?
    /// What the system does not take yet.
    private var queue = CircularBuffer<ByteBuffer>()
    private var ended = false
    private var heard = NIODeadline.now()
    private var silence: Scheduled<Void>?
    private var stuck: Scheduled<Void>?

    init(_ limits: Limits) {
        self.limits = limits
        (messages, incoming) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(limits.waiting))
    }

    func socket(on eventLoop: any EventLoop) -> Socket { Socket(self, messages: messages, eventLoop: eventLoop) }

    // MARK: The life of the connection

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        listen(for: limits.silent)
    }

    func handlerRemoved(context _: ChannelHandlerContext) { over() }

    func channelInactive(context: ChannelHandlerContext) {
        over()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // The server stops.
        if event is ChannelShouldQuiesceEvent { end(.restart) } else { context.fireUserInboundEventTriggered(event) }
    }

    func errorCaught(context _: ChannelHandlerContext, error _: any Error) { end(.protocolError) }

    private func over() {
        ended = true
        context = nil
        queue.removeAll()
        silence?.cancel()
        stuck?.cancel()
        incoming.finish()
    }

    private func listen(for time: TimeAmount) {
        guard let context else { return }
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        silence = context.eventLoop.scheduleTask(in: time) {
            let handler = bound.value
            let left = handler.heard + handler.limits.silent - .now()
            if left <= .zero { handler.end(.normal) } else { handler.listen(for: left) }
        }
    }

    // MARK: What the client sends

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .binary:
            heard = .now()
            guard !ended else { return }
            if case .dropped = incoming.yield(frame.unmaskedData) { end(.behind) }
        case .ping: write(.pong, frame.unmaskedData, in: context)
        case .connectionClose:
            if !ended { write(.connectionClose, frame.unmaskedData, in: context) }
            context.close(promise: nil)
        default: break
        }
    }

    // MARK: What it gets

    func send(_ text: ByteBuffer) {
        guard !ended else { return }
        queue.append(text)
        flush()
        if queue.count > limits.behind { end(.behind) }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        stuck?.cancel()
        stuck = nil
        flush()
        context.fireChannelWritabilityChanged()
    }

    private func flush() {
        guard let context, !queue.isEmpty else { return }
        while context.channel.isWritable, let text = queue.popFirst() {
            context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: text)), promise: nil)
        }
        context.flush()
        guard !queue.isEmpty, stuck == nil, !ended else { return }
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        stuck = context.eventLoop.scheduleTask(in: limits.stuck) { bound.value.end(.behind) }
    }

    private func write(_ opcode: WebSocketOpcode, _ data: ByteBuffer, in context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: opcode, data: data)), promise: nil)
    }

    func end(_ why: Closing) {
        guard !ended, let context else { return }
        // What still waits is old. Why it ends goes first.
        queue.removeAll()
        if why != .normal {
            var goodbye = Frame(["type": "goodbye", "reason": why.reason])
            if why == .restart { goodbye.write("reconnect_after_ms", 1000) }
            write(.text, ByteBuffer(bytes: goodbye.bytes), in: context)
        }
        ended = true
        var data = context.channel.allocator.buffer(capacity: 2 + why.reason.utf8.count)
        data.writeInteger(why.code)
        data.writeString(why.reason)
        write(.connectionClose, data, in: context)
        incoming.finish()
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: limits.closing) { bound.value.close(promise: nil) }
    }
}
