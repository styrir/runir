import Foundation
@testable import RunirSources

// Invented Claude Code session lines. Only the shape of the real files is
// copied: the keys and block types, never their content.

enum ClaudeFixture {
    static let folder = "/work/alpha"
    static let branch = "feature-x"

    /// `2026-03-01T10:00:00.000Z` plus `seconds`, as the files write it.
    static func stamp(_ seconds: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date(timeIntervalSince1970: 1_772_359_200 + seconds))
    }

    static func milliseconds(_ seconds: Double) -> Int64 { Int64((1_772_359_200 + seconds) * 1000) }

    /// What the adapter calls a line.
    static func reference(_ uuid: String, session: String = "s1", at seconds: Double = 0) -> String {
        "\(session)/\(uuid)@\(milliseconds(seconds))"
    }

    static func json(_ fields: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// The fields every user and assistant line has.
    private static func common(
        _ uuid: String, session: String, at seconds: Double, entrypoint: String, sidechain: Bool
    ) -> [String: Any] {
        [
            "uuid": uuid, "sessionId": session, "timestamp": stamp(seconds), "cwd": folder, "gitBranch": branch,
            "entrypoint": entrypoint, "isSidechain": sidechain, "userType": "external", "version": "9.9.9",
            "parentUuid": "parent"
        ]
    }

    /// The owner's prompt as a plain string.
    static func user(
        _ text: String, uuid: String, session: String = "s1", at seconds: Double = 0, entrypoint: String = "cli",
        sidechain: Bool = false, extra: [String: Any] = [:]
    ) -> String {
        var fields = common(uuid, session: session, at: seconds, entrypoint: entrypoint, sidechain: sidechain)
        fields["type"] = "user"
        fields["message"] = ["role": "user", "content": text]
        return json(fields.merging(extra) { $1 })
    }

    /// A user line whose content is a list of blocks.
    static func user(
        blocks: [[String: Any]], uuid: String, session: String = "s1", at seconds: Double = 0, entrypoint: String = "cli",
        sidechain: Bool = false, extra: [String: Any] = [:]
    ) -> String {
        var fields = common(uuid, session: session, at: seconds, entrypoint: entrypoint, sidechain: sidechain)
        fields["type"] = "user"
        fields["message"] = ["role": "user", "content": blocks]
        return json(fields.merging(extra) { $1 })
    }

    static func toolResult(_ output: String, uuid: String, toolID: String, session: String = "s1", at seconds: Double = 0, sidechain: Bool = false) -> String {
        user(blocks: [["type": "tool_result", "tool_use_id": toolID, "content": output]], uuid: uuid, session: session,
             at: seconds, sidechain: sidechain)
    }

    static func assistant(
        blocks: [[String: Any]], uuid: String, session: String = "s1", at seconds: Double = 0, entrypoint: String = "cli",
        sidechain: Bool = false, model: String = "model-a", extra: [String: Any] = [:]
    ) -> String {
        var fields = common(uuid, session: session, at: seconds, entrypoint: entrypoint, sidechain: sidechain)
        fields["type"] = "assistant"
        fields["message"] = ["id": "msg-\(uuid)", "role": "assistant", "model": model, "content": blocks]
        return json(fields.merging(extra) { $1 })
    }

    static func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }
    static func thinking(_ text: String) -> [String: Any] { ["type": "thinking", "thinking": text, "signature": "sig"] }
    static func tool(_ name: String, id: String, input: [String: Any] = [:]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }

    /// A line of a type that is not activity.
    static func other(_ type: String, _ extra: [String: Any] = [:], session: String = "s1") -> String {
        json(["type": type, "sessionId": session, "timestamp": stamp(0), "content": "noiseword"].merging(extra) { $1 })
    }
}

extension Sandbox {
    var claudeRoot: URL { root.appendingPathComponent("projects", isDirectory: true) }

    /// Writes (or appends to) a session file below `projects/`, one line each.
    @discardableResult
    func writeClaude(_ relativePath: String, _ lines: [String], newline: Bool = true) throws -> String {
        let path = claudeRoot.appendingPathComponent(relativePath).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try appendClaude(lines.joined(separator: "\n") + (newline ? "\n" : ""), toPath: path)
        return path
    }

    func appendClaude(_ text: String, toPath path: String) throws {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Every file and folder below `projects/` with its bytes and times.
    func claudeSnapshot() throws -> [String: String] {
        var result: [String: String] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        for case let url as URL in FileManager.default.enumerator(at: claudeRoot, includingPropertiesForKeys: keys)! {
            let values = try url.resourceValues(forKeys: Set(keys))
            let bytes = values.isDirectory == true ? Data() : try Data(contentsOf: url)
            result[url.path] = "\(values.contentModificationDate!.timeIntervalSince1970) \(values.fileSize ?? -1) \(bytes.base64EncodedString())"
        }
        return result
    }
}
