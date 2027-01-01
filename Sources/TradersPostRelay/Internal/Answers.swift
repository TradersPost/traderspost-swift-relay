import Foundation
import HTTPTypes
import Hummingbird
import Logging
import TradersPost

extension Refused {
    static let notFound = Refused(404, "not_found", "There is nothing here.")

    /// The answer for something that went wrong.
    init(_ error: any Error, log: Logger) {
        switch error {
        case let refused as Refused: self = refused
        case let error as TradersPostError:
            // The sign-in can have ended just now, or TradersPost refused a call of your own or did not answer.
            let status = error.status.flatMap { $0 >= 400 ? $0 : nil } ?? Self.failed.status
            self = error.underlying as? Refused ?? Refused(status, Self.failed.code, Self.failed.detail)
        case is OAuthError: self = .failed
        case let error as any HTTPResponseError where error.status == .notFound: self = .notFound
        case let error as any HTTPResponseError where error.status.code < 500:
            self = Refused(error.status.code, "invalid_request", "This request is not valid.")
        default:
            log.error("A request failed: \(error)")
            self = Refused(500, "failed", "This did not work.")
        }
    }

    /// As TradersPost writes it.
    var answer: (head: HTTPResponse, body: ByteBuffer) {
        let body = Frame([
            "type": "about:blank", "title": detail, "status": status, "code": code, "detail": detail,
        ])
        let head = HTTPResponse(
            status: .init(code: status), headerFields: [.contentType: "application/problem+json"])

        return (head, ByteBuffer(bytes: body.bytes))
    }

    var response: Response {
        let (head, body) = answer

        return Response(status: head.status, headers: head.headerFields, body: .init(byteBuffer: body))
    }
}

func json(_ body: Frame, status: HTTPResponse.Status = .ok) -> Response {
    Response(
        status: status, headers: [.contentType: "application/json"],
        body: .init(byteBuffer: ByteBuffer(bytes: body.bytes)))
}

/// The fields of a query or a form. The first of a name counts.
func fields(_ text: String) -> [String: String] {
    let pairs = text.split(separator: "&").map { pair in
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }

        return (parts[0], parts.count > 1 ? parts[1] : "")
    }

    return Dictionary(pairs) { first, _ in first }
}

func escape(_ text: String) -> String {
    let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    return text.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
}
