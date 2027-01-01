import HTTPTypes

/// A call that the client may make.
public struct Allowed: Sendable {
    public let method: HTTPRequest.Method
    /// A regular expression for the whole path, as it is written in the request.
    public let path: String

    public init(_ method: HTTPRequest.Method, _ path: String) {
        self.method = method
        self.path = path
    }
}
