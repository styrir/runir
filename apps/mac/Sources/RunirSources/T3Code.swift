import Foundation

extension T3Store {
    /// Never substitute an environment-selected home if the account cannot be looked up.
    package static var accountHome: URL? {
        getpwuid(getuid()).map { URL(fileURLWithPath: String(cString: $0.pointee.pw_dir), isDirectory: true) }
    }
}

/// T3 Code runs other agents' tools. Two of those write its name in their own files, and for the other two its own store
/// names the session. So it is a second name for records that those sources have already, and has none of its own: filters,
/// counts and Forget use this one rule, and no record is ever stored or counted twice for it. Claude Code and Codex are
/// judged record by record, because a session can change hands midway. Pi (by its exact file path) and Grok Build (by session
/// id, through T3 Code's older Grok route only) are labelled from T3 Code's links, once a pass has read them; an unreadable
/// T3 Code store keeps the labels and adds none. A Pi link covers the whole file, including work before it was continued there.
extension SourceID {
    public static let t3Code: SourceID = "t3-code"

    /// Which sources name T3 Code in `ActivityRecord.startedFrom`, and how exactly.
    private static let t3Markers: [(source: SourceID, startedFrom: String)] = [
        ("claude-code", "t3-code"), ("codex", "T3 Code"), ("pi", "t3-code"), ("grok-build", "t3-code")
    ]
    /// The sources its records come from.
    package static var t3Sources: [SourceID] { t3Markers.map(\.source) }

    /// The one name a record of this source is shown and counted under.
    func shown(startedFrom: String?) -> SourceID {
        Self.t3Markers.contains { $0.source == self && $0.startedFrom == startedFrom } ? .t3Code : self
    }

    /// The same rule for SQL, in brackets. `plus` is what keeps SQLite from using the index on the source.
    static func isT3Code(_ plus: String = "") -> String {
        "(" + t3Markers.map { "(\(plus)source='\($0.source.rawValue)' AND started_from='\($0.startedFrom)')" }.joined(separator: " OR ") + ")"
    }
}
