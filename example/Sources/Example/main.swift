// The server of an app: the app signs in and trades through it, and it hears what happens to their orders.
// `swift run` in this folder starts it.

import TradersPost
import TradersPostRelay

var configuration = RelayConfiguration(
    name: "Example app",
    address: "http://localhost:8010",
    clientAddresses: ["http://localhost/"],
    allowed: [
        Allowed(.get, "/v1/(account|connections|connection-accounts)"),
        Allowed(.post, "/v1/streaming/sessions"),
    ],
    scopes: [.readAccount, .readTrading, .streamTrading]
)

// Your own code. It runs while the app is connected, or with `alwaysOn` for as long as somebody is signed in.
configuration.start = { person in await person.subscribe(.trading, .orders()) }
configuration.happened = { _, message in
    if case .order(let order) = message { print("An order: \(order.event)") }
}

// Control-C and SIGTERM stop it, and another process can then go on with your own code at once.
try await Relay(configuration).serve(port: 8010) { port in print("http://localhost:\(port)") }
