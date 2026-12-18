/// How the session adapters name things. README.md, "Identity", has the rule.
///
/// Parts are joined with `/`. Ids are escaped, so none of them can contain the
/// characters used here: `/` between parts, `@` before a time, and `~` before
/// anything that stands in for an id the tool left out.
struct SessionReference {
    let text: String

    /// An item with an id from its tool. `type` keeps ids of different kinds apart.
    ///
    /// A long random id names the item wherever it turns up, so a copy of it in
    /// another session is the same item. A shorter one only does within `scope`.
    /// Leave `scope` out if the id and the time together are enough.
    init(id: String, type: String? = nil, at ms: Int64? = nil, in scope: String?) {
        let name = (type.map { $0 + ":" } ?? "") + Self.escaped(id) + (ms.map { "@\($0)" } ?? "")
        text = id.utf8.count >= 32 ? name : [scope, name].compactMap { $0 }.joined(separator: "/")
    }

    /// An item its tool gave no id. `standIn` is made by the adapter.
    init(standIn: String, in scope: String) { text = scope + "/~" + standIn }

    /// A part of this item, such as a tool call in a message. `index` stands in
    /// for a missing id.
    func part(id: String?, index: Int) -> String { text + "/" + (id.map(Self.escaped) ?? "~\(index)") }

    static func scope(session id: String) -> String { escaped(id) }
    /// For a file that does not say which session it is.
    static func scope(file input: SourceInput) -> String {
        "~" + escaped(input.root.map { String(input.id.dropFirst($0.count + 1)) } ?? input.id)
    }

    private static func escaped(_ text: String) -> String {
        guard text.utf8.contains(where: { "%/@~".utf8.contains($0) }) else { return text }
        return text.replacing("%", with: "%25").replacing("/", with: "%2F").replacing("@", with: "%40").replacing("~", with: "%7E")
    }
}
