import Foundation
import RunirSources

/// One source, as the suite sees it. A new source adds one of these, a
/// corpus folder of the same name, and nothing else.
public struct Subject: Sendable, CustomStringConvertible {
    public let source: SourceID
    /// The adapter the app uses, pointed at a folder the harness made.
    public let adapter: @Sendable (_ folder: URL) throws -> any SourceAdapter
    /// Turns corpus files into the source's own files. The default writes them
    /// byte for byte.
    public let lay: @Sendable (_ files: CorpusFiles, _ folder: URL) throws -> Void

    public init(
        _ source: SourceID,
        lay: @escaping @Sendable (CorpusFiles, URL) throws -> Void = { try $0.write(to: $1) },
        adapter: @escaping @Sendable (URL) throws -> any SourceAdapter
    ) {
        self.source = source
        self.lay = lay
        self.adapter = adapter
    }

    public var description: String { source.rawValue }
}

/// Every source that has to pass the suite.
public let allSubjects = [
    Subject("claude-code") { ClaudeCodeAdapter(root: $0) },
    Subject("codex") { CodexSessionAdapter(root: $0) },
    Subject("pi") { PiSessionAdapter(sessionsFolder: $0) },
    Subject("grok-build", lay: layGrokBuild) { GrokBuildAdapter(root: $0) }
]

/// Grok Build says in a file beside the stream whose session it is. The corpus has the stream alone, so that every
/// change the checks make is made to lines.
@Sendable private func layGrokBuild(_ files: CorpusFiles, in folder: URL) throws {
    try files.write(to: folder)
    guard files.manner == .lay else { return }
    for path in files.files.keys {
        let session = folder.appendingPathComponent(path).deletingLastPathComponent()
        let summary = #"{"info":{"id":"\#(session.lastPathComponent)","cwd":"/work/orchard"},"session_summary":""}"#
        try Data(summary.utf8).write(to: session.appendingPathComponent("summary.json"))
    }
}

/// Files of a source, and how they get there.
public struct CorpusFiles: Sendable {
    public enum Manner: String, Sendable, Codable {
        /// New files.
        case lay
        /// More bytes at the end of files that exist.
        case append
        /// Another file takes over the path.
        case replace
        /// The same file gets other bytes.
        case rewriteInPlace
        /// The files go. Their bytes are ignored.
        case delete
    }
    public let manner: Manner
    /// Path inside the source's folder, and the bytes.
    public let files: [String: Data]

    public init(_ manner: Manner, _ files: [String: Data]) {
        self.manner = manner
        self.files = files
    }

    public func write(to folder: URL) throws {
        for (path, bytes) in files.sorted(by: { $0.key < $1.key }) {
            let file = folder.appendingPathComponent(path)
            switch manner {
            case .lay:
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: file, options: .withoutOverwriting)
            case .replace:
                try bytes.write(to: file, options: .atomic)
            case .append, .rewriteInPlace:
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                if manner == .append { try handle.seekToEnd() } else { try handle.truncate(atOffset: 0) }
                try handle.write(contentsOf: bytes)
            case .delete:
                try FileManager.default.removeItem(at: file)
            }
        }
    }
}
