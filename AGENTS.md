# Rules for working on this package

For AI coding agents and for people. To build an app, use the template [traderspost-swift-server](https://github.com/TradersPost/traderspost-swift-server) instead. It does
the same as [traderspost-go-relay](https://github.com/TradersPost/traderspost-go-relay): a change of what it does belongs in both.

`swift format lint --strict --recursive Package.swift Sources Tests example` and `swift test` have to pass before a change is done, without a warning. The README
says what is in which file.

1. **A token or ticket of TradersPost never leaves the server.** Not in an answer, a log or an error, and into the store only encrypted.
2. **A call is sent once.** `CallsTests.swift` has a test that the HTTP client does not repeat one by itself. Keep it, and do not use `URLSession` for calls.
3. **One renewal of a token at a time,** in all processes together. A refresh token works once.
4. **An outage signs nobody out.** Neither TradersPost nor the store may be down and cost somebody their sign-in.
5. **Your own code runs for a person in one process at a time.** The claim is given back only when the code has stopped.
6. **No `@unchecked Sendable` and no `nonisolated(unsafe)`.** What changes lives in an actor, or in a handler on its event loop. Between two `await` no other code of
   the actor runs, so what is checked there stays true. After one, check it again.
7. **One slow device holds up nobody.** What is written to a device goes into its own queue.
8. **The app is told when data is old.** When the connection to TradersPost is lost, the devices are disconnected.
9. **It builds with Swift 6.0,** where SwiftPM picks older versions of the libraries. Do not use what only the newest ones have.
10. A change of what it does comes with a test, and the tests use no account and no network.
