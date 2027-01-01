import Foundation

/// The outside of a JSON object: its fields, each with its value as it came. What this server does not know goes on unchanged,
/// and a price is never read and written again.
struct Frame: Sendable {
    private(set) var fields: [(name: String, value: [UInt8])]

    init(_ fields: KeyValuePairs<String, any Encodable> = [:]) {
        self.fields = []
        for (name, value) in fields { self.fields.append((name, encoded(value))) }
    }

    /// Nil when it is not an object.
    init?(_ text: some Sequence<UInt8>) {
        fields = []
        var reader = Reader(bytes: Array(text))
        guard reader.take("{") else { return nil }
        if reader.take("}") {
            if reader.isAtEnd { return }

            return nil
        }
        repeat {
            guard let name = reader.value(), let name = try? JSONDecoder().decode(String.self, from: Data(name)),
                reader.take(":"), let value = reader.value()
            else { return nil }
            fields.append((name, value))
        } while reader.take(",")
        guard reader.take("}"), reader.isAtEnd else { return nil }
    }

    subscript(name: String) -> [UInt8]? {
        get { fields.first { $0.name == name }?.value }
        set {
            let index = fields.firstIndex { $0.name == name }
            switch (index, newValue) {
            case (let index?, let value?): fields[index].value = value
            case (let index?, nil): fields.remove(at: index)
            case (nil, let value?): fields.append((name, value))
            case (nil, nil): break
            }
        }
    }

    func read<Value: Decodable>(_ name: String, as _: Value.Type = Value.self) -> Value? {
        self[name].flatMap { try? decoded($0) }
    }

    mutating func write(_ name: String, _ value: some Encodable) { self[name] = encoded(value) }

    var bytes: [UInt8] {
        var all = [UInt8(ascii: "{")]
        for (index, field) in fields.enumerated() {
            if index > 0 { all.append(UInt8(ascii: ",")) }
            all += encoded(field.name)
            all.append(UInt8(ascii: ":"))
            all += field.value
        }

        return all + [UInt8(ascii: "}")]
    }
}

func decoded<Value: Decodable>(_ json: [UInt8], as _: Value.Type = Value.self) throws -> Value {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase

    return try decoder.decode(Value.self, from: Data(json))
}

/// What is given here can always be written.
func encoded(_ value: some Encodable) -> [UInt8] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    encoder.dateEncodingStrategy = .iso8601
    encoder.keyEncodingStrategy = .convertToSnakeCase

    return (try? encoder.encode(value)).map { Array($0) } ?? Array("null".utf8)
}

private struct Reader {
    let bytes: [UInt8]
    var at = 0

    var isAtEnd: Bool {
        mutating get {
            skipSpace()

            return at == bytes.count
        }
    }

    mutating func skipSpace() {
        while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
    }

    mutating func take(_ sign: Unicode.Scalar) -> Bool {
        skipSpace()
        guard at < bytes.count, bytes[at] == UInt8(ascii: sign) else { return false }
        at += 1

        return true
    }

    /// The next value, up to the comma or bracket after it. What is inside it is not looked at.
    mutating func value() -> [UInt8]? {
        skipSpace()
        let start = at
        var depth = 0
        var inText = false
        while at < bytes.count {
            let byte = bytes[at]
            if inText {
                if byte == UInt8(ascii: "\\") { at += 1 } else if byte == UInt8(ascii: "\"") { inText = false }
            } else {
                switch byte {
                case UInt8(ascii: "\""): inText = true
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return end(start) }
                    depth -= 1
                case UInt8(ascii: ","), UInt8(ascii: ":"):
                    if depth == 0 { return end(start) }
                default: break
                }
            }
            at += 1
        }

        return nil
    }

    private func end(_ start: Int) -> [UInt8]? {
        var end = at
        while end > start, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[end - 1]) { end -= 1 }

        return end > start ? Array(bytes[start..<end]) : nil
    }
}
