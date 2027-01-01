import TradersPost

/// A TradersPost account that is signed in, with the permissions it gave, on one or more devices.
public struct Person: Sendable {
    let member: Member

    /// The id of the TradersPost account.
    public var accountID: String { member.account.id }
    /// The name of the TradersPost account.
    public var name: String { member.account.name }
    /// The SDK for this person, for your own calls.
    public var client: TradersPostClient { member.client }

    /// Gets your own code live data, which `happened` is told. Call it in `start`, or later while your own code runs.
    public func subscribe(_ endpoint: StreamEndpoint, _ subscription: StreamSubscription) async {
        await member.subscribe(endpoint, subscription)
    }
}
