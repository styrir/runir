import Foundation

/// A checked slice of a session line. Index just the immediate children of a
/// requested container. A tool result or a large attachment stays in the line.
/// Anything outside this fast path goes to the original Foundation parser,
/// including unusual numbers, Unicode escapes, duplicate keys and deep trees.
struct SessionJSON {
    let data: Data
    let range: Range<Int>

    init(_ data: Data) {
        self.data = data
        range = 0..<data.count
    }

    private init(_ data: Data, _ range: Range<Int>) {
        self.data = data
        self.range = range
    }

    func object() -> [String: Any]? {
        data.withUnsafeBytes { bytes in
            var scan = Scanner(bytes: bytes, index: range.lowerBound)
            scan.space()
            guard scan.take(123) else { return nil } // {
            var fields = [String: Any]()
            scan.space()
            if !scan.take(125) {
                repeat {
                    scan.space()
                    let key = scan.index
                    guard scan.string() else { return nil }
                    let name = bytes[(key + 1)..<(scan.index - 1)]
                    guard !name.contains(92) else { return nil }
                    scan.space()
                    guard scan.take(58) else { return nil } // :
                    scan.space()
                    let start = scan.index
                    guard scan.value(depth: 1) else { return nil }
                    let value = SessionJSON(data, start..<scan.index)
                    guard fields.updateValue(value, forKey: String(decoding: name, as: UTF8.self)) == nil else { return nil }
                    scan.space()
                } while scan.take(44)
                guard scan.take(125) else { return nil }
            }
            scan.space()
            return scan.index == range.upperBound ? fields : nil
        }
    }

    /// The outer scan checked the syntax, so the only work here is locating elements.
    func array() -> [Any]? {
        data.withUnsafeBytes { bytes in
            var scan = Scanner(bytes: bytes, index: range.lowerBound)
            guard scan.take(91) else { return nil }
            var values = [Any]()
            scan.space()
            if scan.take(93) { return values }
            repeat {
                scan.space()
                let start = scan.index
                guard scan.value(depth: 1) else { return nil }
                values.append(SessionJSON(data, start..<scan.index))
                scan.space()
            } while scan.take(44)
            return values
        }
    }

    func value() -> Any? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Any? in
            switch bytes[range.lowerBound] {
            case 110: return nil
            case 123, 91: return self
            case 116: return true
            case 102: return false
            case 34:
                let body = bytes[(range.lowerBound + 1)..<(range.upperBound - 1)]
                if !body.contains(92) { return String(decoding: body, as: UTF8.self) }
            default: break
            }
            // Preserve Foundation's exact numeric conversions and unescaping.
            return try? JSONSerialization.jsonObject(with: Data(bytes[range]), options: .fragmentsAllowed)
        }
    }

    private struct Scanner {
        let bytes: UnsafeRawBufferPointer
        var index: Int
        var next: UInt8 { index < bytes.count ? bytes[index] : 0 }

        mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        mutating func space() {
            while index < bytes.count {
                switch bytes[index] {
                case 9, 10, 13, 32: index += 1
                default: return
                }
            }
        }

        mutating func string() -> Bool {
            guard take(34) else { return false }
            let start = index
            var unicode = false
            while index < bytes.count {
                // The first high bit marks a control or non-ASCII byte,
                // quote or backslash. A borrow can only affect later bytes.
                while index + 8 <= bytes.count {
                    let word = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self))
                    let ones: UInt64 = 0x0101_0101_0101_0101
                    let quote = word ^ (ones * 34), escape = word ^ (ones * 92)
                    let special = word | (word &- ones * 32) | ((quote &- ones) & ~quote) | ((escape &- ones) & ~escape)
                    let skip = (special & 0x8080_8080_8080_8080).trailingZeroBitCount / 8
                    index += skip
                    if skip < 8 { break }
                }
                guard index < bytes.count else { return false }
                let byte = bytes[index]
                index += 1
                switch byte {
                case 34:
                    guard unicode else { return true }
                    let body = bytes[start..<(index - 1)]
                    // Foundation treats a leading raw BOM specially in both keys and values.
                    guard !body.starts(with: "\u{FEFF}".utf8) else { return false }
                    return String(bytes: body, encoding: .utf8) != nil
                case 92:
                    switch next {
                    case 34, 47, 92, 98, 102, 110, 114, 116: index += 1
                    default: return false
                    }
                case 0..<32: return false
                case 128...255: unicode = true
                default: break
                }
            }
            return false
        }

        mutating func digits() -> Bool {
            let start = index
            while (48...57).contains(next) { index += 1 }
            return index > start
        }

        mutating func value(depth: Int) -> Bool {
            guard depth < 64 else { return false }
            switch next {
            case 34: return string()
            case 123, 91:
                let object = next == 123
                let close: UInt8 = object ? 125 : 93
                index += 1
                space()
                if take(close) { return true }
                repeat {
                    space()
                    if object {
                        guard string() else { return false }
                        space()
                        guard take(58) else { return false }
                        space()
                    }
                    guard value(depth: depth + 1) else { return false }
                    space()
                } while take(44)
                return take(close)
            case 110: return take(110) && take(117) && take(108) && take(108)
            case 116: return take(116) && take(114) && take(117) && take(101)
            case 102: return take(102) && take(97) && take(108) && take(115) && take(101)
            default:
                let start = index
                _ = take(45)
                guard take(48) || digits() else { return false }
                if take(46), !digits() { return false }
                return index - start <= 32
            }
        }
    }
}
