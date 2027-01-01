import Foundation
import HTTPTypes

/// A call of the client that changes something.
public struct Change: Sendable {
    public let person: Person
    public let method: HTTPRequest.Method
    public let path: String
    public var body: Data
    /// What TradersPost answered. It is only there in `after`.
    public internal(set) var status: Int?
    public internal(set) var answer = Data()
}
