/// An answer that says no. The client gets it as an error of TradersPost.
public struct Refused: Error, Equatable, CustomStringConvertible {
    public let status: Int
    public let code: String
    public let detail: String

    public init(_ status: Int, _ code: String, _ detail: String) {
        self.status = status
        self.code = code
        self.detail = detail
    }

    public var description: String { detail }

    static let nobody = Refused(401, "unauthorized", "Sign in first.")
    static let ended = Refused(401, "unauthorized", "The sign-in has ended. Sign in again.")
    static let noTicket = Refused(401, "unauthorized", "Open a new streaming session.")
    /// Not a 401, as the client would sign out. The call was not sent.
    static let notReady = Refused(503, "not_ready", "Nothing was sent. Try again in a moment.")
    static let failed = Refused(502, "traderspost_failed", "TradersPost did not do this.")
    static let noAnswer = Refused(
        504, "no_answer", "TradersPost did not answer. The call may have arrived: look before you repeat it.")
}
