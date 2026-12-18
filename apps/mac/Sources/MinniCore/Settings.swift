import Darwin
import Foundation

extension DataDirectory {
    private static func configURL(_ dir: URL) -> URL { dir.appendingPathComponent("config.json") }

    /// The current settings, or nil when there is no settings file. Creates nothing and changes no permission.
    public static func readConfig(at dir: URL) throws -> MinniConfig? {
        try configData(dir).map { try JSONDecoder().decode(MinniConfig.self, from: $0) }
    }

    /// The current settings. The first call in a new directory creates them.
    public static func loadConfig(at dir: URL) throws -> MinniConfig {
        try prepare(dir)
        let url = configURL(dir)
        if !FileManager.default.fileExists(atPath: url.path) { try create(url, JSONEncoder().encode(MinniConfig.forNewFile())) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard let data = try configData(dir) else { throw CocoaError(.fileReadNoSuchFile) }
        return try JSONDecoder().decode(MinniConfig.self, from: data)
    }

    /// The way to change the settings: reads the file, applies `change` and saves the result.
    ///
    /// Callers take turns, whether they are threads of one process or different
    /// processes, so each change is made to what the one
    /// before it saved. That is the protection; every writer must use this.
    ///
    /// A program that takes no turn, such as an editor or an older build, is only
    /// usually noticed: just before replacing the file it is compared with what was
    /// read, and if it differs `change` is applied again to the new file. What such a
    /// program saves between that comparison and the replacement is lost. So `change` can run more than once and should set only what it means to.
    /// Turns are not in order of arrival: if a later choice must win, make the
    /// calls one after another.
    ///
    /// Keys this build does not know are kept, and keys the file does not have are
    /// not added unless `change` gives them another value.
    ///
    /// Nothing is written when the file is missing or unreadable, when `change`
    /// throws, or when another process holds the turn for over two seconds.
    /// Do not call this inside `change`.
    @discardableResult
    public static func updateConfig(at dir: URL, _ change: (inout MinniConfig) throws -> Void) throws -> MinniConfig {
        try withConfigLock(dir) {
            for _ in 0..<10 {
                guard let before = try configData(dir) else { throw MinniError.invalid("There is no settings file to change") }
                var config = try ConfigCoding.decode(before)
                try change(&config)
                let after = try ConfigCoding.encode(config)
                guard try configData(dir) == before else { continue }
                try write(after, to: configURL(dir))
                return config
            }
            throw MinniError.database("The settings kept changing; nothing was saved")
        }
    }

    private static func configData(_ dir: URL) throws -> Data? {
        do { return try Data(contentsOf: configURL(dir)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    /// Puts a complete file in place unless there is one by then. Needs no turn, so a
    /// process that holds one cannot keep the agent from starting.
    private static func create(_ url: URL, _ data: Data) throws {
        let partial = url.deletingLastPathComponent().appendingPathComponent(".config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: partial) }
        try write(data, to: partial)
        guard renamex_np(partial.path, url.path, UInt32(RENAME_EXCL)) == 0 || errno == EEXIST else {
            throw MinniError.invalid("The settings file could not be created")
        }
    }

    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// An advisory lock on the directory itself: saving replaces `config.json`, so a lock on that
    /// file would be lost with it, and this way no extra file is needed.
    private static func withConfigLock<T>(_ dir: URL, _ body: () throws -> T) throws -> T {
        let descriptor = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw MinniError.invalid("There is no settings directory") }
        defer { Darwin.close(descriptor) }
        let deadline = Date().addingTimeInterval(2)
        while fileLock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw MinniError.database("Another process is changing the settings; nothing was saved")
            }
            usleep(10_000)
        }
        defer { _ = fileLock(descriptor, LOCK_UN) }
        return try body()
    }
}

/// Settings written by a newer build that this one does not know. They are kept
/// and written back, so saving here does not delete them.
struct UnknownKeys: Equatable, Sendable {
    private var values: [String: JSONValue] = [:]

    init() {}
    init<Known: CodingKey>(in decoder: Decoder, besides known: Known.Type) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        for key in container.allKeys where Known(stringValue: key.stringValue) == nil {
            values[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in values { try container.encode(value, forKey: AnyKey(stringValue: key)) }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// Reads and writes the settings file when it is changed. Unknown numbers that Swift's number types cannot hold
/// exactly, such as 1e999, pass through as they were written: each stands in the decoded settings
/// as a marked string and is put back when they are encoded.
private enum ConfigCoding {
    private static let mark = "minni-number:"
    private static let string = #""(?:[^"\\]|\\.)*""#

    static func decode(_ data: Data) throws -> MinniConfig {
        // Strings are matched first, so digits inside one are not taken for a number.
        let marked = replace(string + #"|-?[0-9][0-9.eE+-]*"#, in: data) { token in
            token.hasPrefix("\"") || isExact(token) ? nil : "\"\(mark)\(token)\""
        }
        return try JSONDecoder().decode(MinniConfig.self, from: marked)
    }
    static func encode(_ config: MinniConfig) throws -> Data {
        replace(string, in: try JSONEncoder().encode(config)) { token in
            let number = token.dropFirst(mark.count + 1).dropLast()
            guard token.hasPrefix("\"" + mark), number.range(of: #"^-?[0-9][0-9.eE+-]*$"#, options: .regularExpression) != nil else { return nil }
            return String(number)
        }
    }

    private static func isExact(_ token: String) -> Bool {
        if Int64(token) != nil || UInt64(token) != nil { return true }
        let parts = token.lowercased().split(separator: "e", maxSplits: 1)
        let digits = parts[0].filter(\.isNumber).count, exponent = parts.count > 1 ? Int(parts[1]) : 0
        return digits <= 15 && exponent.map { abs($0) < 290 } == true
    }
    private static func replace(_ pattern: String, in data: Data, _ change: (String) -> String?) -> Data {
        guard let text = String(data: data, encoding: .utf8), let expression = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return data }
        var result = "", end = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let new = change(String(text[range])) else { continue }
            result += text[end..<range.lowerBound] + new
            end = range.upperBound
        }
        return end == text.startIndex ? data : Data((result + text[end...]).utf8)
    }
}

/// Any JSON value. Whole numbers are exact within 64 bits; other numbers have the precision of a Double.
private enum JSONValue: Codable, Equatable, Sendable {
    /// A number too large for a Double, met by a decoder other than `ConfigCoding`. The rest of the
    /// settings stay readable, and encoding them is refused so that it is not lost.
    case unrepresentable
    case null, bool(Bool), integer(Int64), unsigned(UInt64), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let unsigned = try? value.decode(UInt64.self) { self = .unsigned(unsigned) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else if let object = try? value.decode([String: JSONValue].self) { self = .object(object) }
        else { self = .unrepresentable }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .unrepresentable:
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "A setting holds a number this build cannot write back"))
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .unsigned(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
