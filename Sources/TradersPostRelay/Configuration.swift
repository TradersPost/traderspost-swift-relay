import Logging
import TradersPost

/// What an app decides.
public struct RelayConfiguration: Sendable {
    /// What people see when they allow the app.
    public var name: String
    /// The address of TradersPost.
    public var api: String
    /// The public address of this server.
    public var address: String
    /// Where a sign-in may go back to: a scheme of the app or a page. On this computer the port does not count.
    public var clientAddresses: [String]
    /// The calls the client may make. Anything else is refused.
    public var allowed: [Allowed]
    /// What the client may ask for.
    public var scopes: [Scope]

    /// Keeps the sign-ins, so that they are still there after this server slept or started again, and shares them between
    /// processes. Without one they are in memory, which is for your own computer.
    public var store: (any Store)?
    /// Encrypts what goes into the store: 32 characters or more, and the same in every process. With another one people
    /// sign in again.
    public var secret = ""

    /// Keeps your own code running for everybody who is signed in, with no client connected. It needs a host that does not
    /// sleep. Without it your own code runs while a client of the person is connected, and then this server holds nothing
    /// open and can sleep.
    public var alwaysOn = false
    /// Called when your own code begins for a person, before anything is heard: each time a client connects after there was
    /// none, and with `alwaysOn` at the sign-in and when a process starts. Call `person.subscribe` in it. With more than one
    /// process it runs in one of them.
    public var start: (@Sendable (_ person: Person) async throws -> Void)?
    /// Called with what `person.subscribe` asked for, one message after the other. For one person it is never called twice at
    /// a time. Its task is cancelled when your own code must stop for the person, as another process may go on with it.
    public var happened: (@Sendable (_ person: Person, _ message: StreamMessage) async throws -> Void)?
    /// Called before the client changes something. It can change the body, or throw a `Refused` to refuse the call.
    public var before: (@Sendable (_ change: inout Change) async throws -> Void)?
    /// Called when TradersPost answered.
    public var after: (@Sendable (_ change: Change) async throws -> Void)?

    public var logger = Logger(label: "traderspost.relay")

    /// Shorter in the tests.
    var times = Times()

    public init(
        name: String, api: String = "https://api.traderspost.io", address: String, clientAddresses: [String],
        allowed: [Allowed], scopes: [Scope]
    ) {
        self.name = name
        self.api = api
        self.address = address
        self.clientAddresses = clientAddresses
        self.allowed = allowed
        self.scopes = scopes
    }
}
