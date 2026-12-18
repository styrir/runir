import Foundation

/// The line the capture agent last showed under its switch for background reading. The agent keeps it in its own
/// preferences so the window's Settings can show the same line; both sides use this one type.
public struct ReaderSwitchRecord: Equatable, Sendable {
    public static let agentDomain = "com.styrir.minni"
    private static let key = "backgroundReadingLine"

    public var line: String
    public var checkedAt: Date

    public init(line: String, checkedAt: Date) {
        self.line = line
        self.checkedAt = checkedAt
    }

    public func store(in defaults: UserDefaults) {
        defaults.set(["line": line, "at": checkedAt.timeIntervalSince1970], forKey: Self.key)
    }

    public static func load(from defaults: UserDefaults) -> ReaderSwitchRecord? {
        guard let kept = defaults.dictionary(forKey: key), let line = kept["line"] as? String,
              let at = kept["at"] as? Double else { return nil }
        return ReaderSwitchRecord(line: line, checkedAt: Date(timeIntervalSince1970: at))
    }
}
