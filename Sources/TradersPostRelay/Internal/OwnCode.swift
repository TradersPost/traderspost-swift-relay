import Foundation
import Logging
import TradersPost

/// Your own code while it runs for a person in this process. It has a queue of its own, so slow code holds up no device.
struct OwnCode: Sendable {
    /// What your own code may be behind.
    private static let behind = 8192

    let running: Task<Void, Never>
    private let heard: AsyncStream<String>.Continuation
    private let logger: Logger

    init(for member: Member) {
        let (messages, heard) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(Self.behind))
        self.heard = heard
        let app = member.app
        logger = app.logger
        running = Task {
            let person = Person(member: member)
            await guarding(app.logger) { try await app.start?(person) }
            for await text in messages {
                guard !Task.isCancelled else { break }
                await guarding(app.logger) { try await app.happened?(person, StreamMessage.decode(text)) }
            }
        }
    }

    func hear(_ text: String) {
        if case .dropped = heard.yield(text) { logger.warning("Your own code is too slow: a message was dropped.") }
    }

    func stop() { running.cancel() }
}

/// What your own code throws is written down, and nothing else ends with it.
func guarding(_ logger: Logger, _ work: () async throws -> Void) async {
    do {
        try await work()
    } catch is CancellationError {
    } catch {
        logger.error("Your own code failed: \(error)")
    }
}

/// Your own code runs for a person while it is wanted, and in one process at a time.
extension Member {
    /// Sees to it that your own code runs somewhere.
    func need() {
        guard app.start != nil || app.happened != nil, working == nil, !isStopped else { return }
        working = Task { await work() }
    }

    /// Runs your own code for as long as it is wanted and this process has the claim. The others ask for the claim too, and
    /// get it when this one gives it back or dies.
    private func work() async {
        let (vault, times, log) = (sessions.vault, app.times, app.logger)
        let (claim, holder) = ("own/\(hash(key))", newSecret())
        var claimed = ContinuousClock.now
        while isWanted || own != nil {
            guard isWanted else {
                await endOwnCode(claim, holder)
                continue
            }
            let asked = ContinuousClock.now
            var isMine: Bool
            do {
                isMine = try await vault.claim(claim, holder: holder, lasts: times.claimLasts)
                if isMine { claimed = asked }
            } catch {
                log.warning("The store did not say who runs your own code: \(error)")
                // Nobody else gets the claim before it is over. It stops while there is time to ask once more.
                let left = times.claimLasts - times.claimEvery - Times.store
                isMine = own != nil && claimed.duration(to: .now) < left
            }
            // It may have ended while the store was asked.
            if isMine, own == nil, isWanted { own = OwnCode(for: self) }
            if isMine, own == nil { await vault.giveBack(claim, holder: holder) }
            if !isMine, own != nil { await endOwnCode(claim, holder) }
            await rest(times.claimEvery)
        }
        working = nil
    }

    private func rest(_ time: Duration) async {
        guard isWanted else { return }
        let nap = Task { _ = try? await Task.sleep(for: time) }
        self.nap = nap
        await nap.value
        self.nap = nil
    }

    /// The claim stays until your own code has stopped. Otherwise two processes could do the same.
    private func endOwnCode(_ claim: String, _ holder: String) async {
        let (vault, times, log) = (sessions.vault, app.times, app.logger)
        let running = own?.running
        running?.cancel()
        let keeping = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: times.claimEvery)
                if (try? await vault.claim(claim, holder: holder, lasts: times.claimLasts)) != true {
                    log.warning("Your own code is slow to stop, and may run in another process by now.")
                }
            }
        }
        await running?.value
        keeping.cancel()
        _ = await keeping.result
        own = nil
        for (endpoint, mine) in owned {
            for one in mine { line(endpoint)?.end(one) }
        }
        owned = [:]
        settle()
        await vault.giveBack(claim, holder: holder)
    }

    func subscribe(_ endpoint: StreamEndpoint, _ subscription: StreamSubscription) {
        guard let own, !own.running.isCancelled else {
            return app.logger.warning(
                "Nothing was subscribed: your own code does not run for this person here. Subscribe in `start`.")
        }
        ownCount += 1
        let one = Subscription(seat: nil, id: "own-\(ownCount)", command: nil, what: Command(subscription))
        owned[endpoint, default: []].append(one)
        do {
            let line = try need(endpoint)
            guard line.hello != nil else { return }
            line.asked[one.upstream] = one
            line.connection?.ask(one.what.subscribe(as: one.upstream))
        } catch {
            app.logger.error("Your own code gets no live data: \(error)")
        }
    }
}
