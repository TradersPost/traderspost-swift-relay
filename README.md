# traderspost-swift-relay

**A Swift package for the server of a trading app on [TradersPost](https://traderspost.io).** It stands between your app and TradersPost. To the app it looks like TradersPost, so the app uses a
[TradersPost SDK](https://docs.traderspost.io) as always, with your address as its base URL. Your server holds the tokens and the live connections, decides
which calls the app may make, and runs your own code. You do not need it for an app that talks to TradersPost by itself.

```swift
.package(url: "https://github.com/TradersPost/traderspost-swift-relay", .upToNextMinor(from: "0.1.0")),
```

You need [Swift](https://www.swift.org/install/) 6.0 or newer, on Linux or macOS 14. [`example`](example/Sources/Example/main.swift) is a whole server.

**To start an app, copy the template** [traderspost-swift-server](https://github.com/TradersPost/traderspost-swift-server): `tp new my-app --server swift` of the
[TradersPost command line](https://github.com/TradersPost/traderspost-cli) does that. It uses this package, and adds a client, PostgreSQL and tests.

**The public API is not open to everyone yet.** The [documentation](https://docs.traderspost.io) has the news.

- **It can sleep.** It connects to TradersPost when a device connects, and disconnects half a minute after the last one left. Then it holds nothing open, and
  the next device wakes it. With `alwaysOn` your own code runs for everybody who is signed in, with no device connected and again after a restart. That needs
  a host that never sleeps.
- **You decide where sign-ins are kept.** Without a `Store` they are in memory and end with the process. Write the five functions of
  [`Store`](Sources/TradersPostRelay/Store.swift) for your database, and set a `secret` of 32 characters or more: what the store gets is encrypted with it.
- **More than one process can run,** behind any load balancer, with the same store and secret. One of them renews a token at a time, and your own code runs for a
  person in one of them. When that process dies, another goes on with it within two minutes.
- **`before` sees every change before it is sent,** and can change it or refuse it. `after` gets the answer. A call is never sent twice.
- **`happened` can hear a thing twice, and miss one.** After an interruption there is a new snapshot: compare it with what you knew, and look at the open orders
  before you send one. An error that it throws is logged and the server goes on, but a crash of Swift, such as `!` on `nil`, ends the whole process.
- **`relay.handle` adds calls of your own** for people who are signed in, as in [Hummingbird](https://github.com/hummingbird-project/hummingbird).
- **Full is not broken.** It takes half as many connections as the process may have files open. The next ones wait until one ends. On Linux raise the limit with
  `ulimit -n` or `LimitNOFILE`.
- The devices of a person share one connection for each kind of data in a process, and with it the
  [limits of a connection](https://docs.traderspost.io/docs/developer-resources/public-api-streaming).

Everybody trades only in accounts of their own: never use the sign-in of one person for another.

## Work on it

```bash
swift format lint --strict --recursive Package.swift Sources Tests example && swift test
```

The tests need no account and no network.

| File in `Sources/TradersPostRelay` | What is in it |
| ---------------------------------- | ------------- |
| `Relay.swift`, `Configuration.swift` | What you call, and the places for your own code |
| `Person.swift`, `Change.swift`, `Allowed.swift`, `Refused.swift` | What your own code works with |
| `Store.swift`, `Internal/Vault.swift` | What is kept, and its encryption |
| `Internal/Front.swift`, `SignIn.swift`, `Calls.swift` | The sign-in and the calls |
| `Internal/Session.swift`, `Sessions.swift`, `SignIns.swift` | Who is signed in, and the renewal of their tokens |
| `Internal/Member.swift`, `Line.swift`, `Feed.swift` | The live data, shared by the devices of a person |
| `Internal/Device.swift`, `Devices.swift`, `Socket.swift`, `UpgradeHandler.swift` | The connections of the devices |
| `Internal/OwnCode.swift` | Runs your own code, in one process at a time |

It uses a few libraries that most Swift servers already have:

| Library | Why |
| ------- | --- |
| [TradersPost SDK](https://github.com/TradersPost/traderspost-swift-sdk) | The sign-in, and the connection of the live data |
| [Hummingbird](https://github.com/hummingbird-project/hummingbird) | The web server. It is small, and made for the concurrency of Swift |
| [SwiftNIO](https://github.com/apple/swift-nio) | What Hummingbird is made of. It also reads and writes the frames of a WebSocket |
| [AsyncHTTPClient](https://github.com/swift-server/async-http-client) | It sends a call once. `URLSession` can send one again by itself |
| [swift-crypto](https://github.com/apple/swift-crypto) | AES-GCM, HKDF and SHA-256 |

The WebSockets do not use `hummingbird-websocket`: it needs a newer Swift, and cannot answer a bad ticket with a 401.

## License

[Apache 2.0](LICENSE)
