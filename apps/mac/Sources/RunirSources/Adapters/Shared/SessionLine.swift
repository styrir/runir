import Foundation

/// A field of a JSON object. A broken value is not the same as none: the first
/// is counted, the second may be normal. Null counts as missing.
enum Field<Value> {
    case missing
    case malformed
    case value(Value)

    var value: Value? { if case .value(let value) = self { value } else { nil } }
    var isMalformed: Bool { if case .malformed = self { true } else { false } }
    var isMissing: Bool { if case .missing = self { true } else { false } }

    func then<Other>(_ convert: (Value) -> Other?) -> Field<Other> {
        switch self {
        case .missing: .missing
        case .malformed: .malformed
        case .value(let value): convert(value).map { .value($0) } ?? .malformed
        }
    }
}

/// One JSON object of a session file, with checks on what is taken out of it.
struct JSONObject {
    @TaskLocal static var foundationOnly = false
    private let fields: [String: Any]

    /// Nil unless the whole line is valid JSON, including what nobody reads.
    init?(_ line: Data) {
        if !Self.foundationOnly, let fields = SessionJSON(line).object() {
            self.fields = fields
        } else {
            guard let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            self.fields = fields
        }
    }
    init?(_ value: Any) {
        if let slice = value as? SessionJSON {
            // A nested object can have duplicate or escaped keys even when
            // its parent was straightforward.
            guard let fields = slice.object() ?? (try? JSONSerialization.jsonObject(
                with: slice.data.withUnsafeBytes { Data($0[slice.range]) }) as? [String: Any]) else { return nil }
            self.fields = fields
        } else {
            guard let fields = value as? [String: Any] else { return nil }
            self.fields = fields
        }
    }

    func any(_ key: String) -> Field<Any> {
        guard let value = fields[key], !(value is NSNull) else { return .missing }
        if let slice = value as? SessionJSON { return slice.value().map(Field.value) ?? .missing }
        return .value(value)
    }
    func string(_ key: String) -> Field<String> { any(key).then { $0 as? String } }
    func object(_ key: String) -> Field<JSONObject> { any(key).then(JSONObject.init) }
    func array(_ key: String) -> Field<[Any]> { any(key).then { ($0 as? SessionJSON)?.array() ?? $0 as? [Any] } }

    /// Only true and false; not 1, and not "true".
    func flag(_ key: String) -> Field<Bool> {
        any(key).then { value in
            let number = value as? NSNumber
            return number.flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
        }
    }

    /// A whole number from 0 up to what a double holds exactly.
    func count(_ key: String) -> Field<Int64> {
        number(key).then { $0 == $0.rounded() && (0...0x1p53).contains($0) ? Int64($0) : nil }
    }

    /// Milliseconds since 1970, in a year of at most four digits.
    func milliseconds(_ key: String) -> Field<Int64> {
        number(key).then { (0..<SessionTime.end).contains($0) ? Int64($0.rounded(.towardZero)) : nil }
    }

    private func number(_ key: String) -> Field<Double> {
        any(key).then { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue
        }
    }

    func time(_ key: String) -> Field<Int64> { string(key).then(SessionTime.milliseconds) }

    // What ends up in a record other than text. A value that does not look like
    // what it should be is never passed on, in a record or in an error.

    /// An id made by the tool: printable ASCII.
    func id(_ key: String) -> Field<String> {
        string(key).then { (1...256).contains($0.utf8.count) && $0.utf8.allSatisfy { (0x21...0x7E).contains($0) } ? $0 : nil }
    }

    /// The name of a tool. Letters, digits and `_ . : / -` only, so it cannot
    /// carry a sentence.
    func label(_ key: String) -> Field<String> {
        string(key).then { name in
            (1...128).contains(name.utf8.count) && name.utf8.allSatisfy {
                (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || "_.:/-".utf8.contains($0)
            } ? name : nil
        }
    }

    /// A folder, branch or program name. Empty counts as missing.
    func name(_ key: String, limit: Int) -> Field<String> {
        let found = string(key)
        if found.value == "" { return .missing }
        return found.then { name in
            name.utf8.count <= limit && !name.unicodeScalars.contains {
                [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            } ? name : nil
        }
    }
    func folder(_ key: String) -> Field<String> { name(key, limit: 4096) }
    func branch(_ key: String) -> Field<String> { name(key, limit: 1024) }
    func program(_ key: String) -> Field<String> { name(key, limit: 128) }
}

enum SessionTime {
    /// The first millisecond of the year 10000.
    static let end = 253_402_300_800_000.0

    /// `2026-01-02T03:04:05.678Z`, also without the fraction or with an offset
    /// such as `+02:00`. Nil for anything else, and for dates and times that do
    /// not exist.
    static func milliseconds(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        var index = 0
        func digits(_ count: Int) -> Int? {
            guard index + count <= bytes.count else { return nil }
            var value = 0
            for byte in bytes[index..<index + count] {
                guard (0x30...0x39).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            index += count
            return value
        }
        func next(_ character: Character) -> Bool {
            guard index < bytes.count, bytes[index] == character.asciiValue else { return false }
            index += 1
            return true
        }
        guard let year = digits(4), next("-"), let month = digits(2), next("-"), let day = digits(2), next("T"),
              let hour = digits(2), next(":"), let minute = digits(2), next(":"), let second = digits(2),
              (1...12).contains(month), hour < 24, minute < 60, second < 60 else { return nil }
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day) else { return nil }

        var fraction = 0
        if next(".") {
            let start = index
            var scale = 100
            while let digit = digits(1) {
                fraction += digit * scale
                scale /= 10
            }
            guard index > start else { return nil }
        }
        var offset = 0
        if !next("Z") {
            let sign = next("+") ? 1 : next("-") ? -1 : 0
            guard sign != 0, let hours = digits(2), next(":"), let minutes = digits(2), hours < 24, minutes < 60 else { return nil }
            offset = sign * (hours * 60 + minutes)
        }
        guard index == bytes.count else { return nil }

        // Days since 1970, counting years from March so that leap days come last.
        let shifted = month <= 2 ? year + 399 : year + 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = shifted * 365 + shifted / 4 - shifted / 100 + shifted / 400 + dayOfYear - 719_468 - 146_097
        return Int64((days * 1440 + hour * 60 + minute - offset) * 60 + second) * 1000 + Int64(fraction)
    }
}
