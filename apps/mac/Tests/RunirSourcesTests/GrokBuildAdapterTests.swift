import Foundation
import Testing
import TestSupport
@testable import RunirSources

// Every session below is invented. What every source has to get right is checked by SourceAcceptanceTests.

@Suite(.limited) struct GrokBuildAdapterTests {
    private let sandbox: Sandbox
    private var sessions: URL { sandbox.root.appendingPathComponent("sessions", isDirectory: true) }
    private var adapter: GrokBuildAdapter { GrokBuildAdapter(root: sessions) }
    private static let parent = "00000000-0000-0000-0000-000000000002"
    /// Its path comes first, so only the copies' own ids say which is the original.
    private static let child = "00000000-0000-0000-0000-000000000001"

    init() throws { sandbox = try Sandbox() }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func summarise(_ session: String, kind: String? = nil, folder cwd: String = "/work/alpha") throws {
        let folder = sessions.appendingPathComponent("work-alpha/\(session)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var summary: [String: Any] = ["info": ["id": session, "cwd": cwd]]
        summary["session_kind"] = kind
        try Data(json(summary).utf8).write(to: folder.appendingPathComponent("summary.json"), options: .atomic)
    }

    private func write(_ lines: [String], to session: String) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: sessions.appendingPathComponent("work-alpha/\(session)/updates.jsonl"))
    }

    /// `event` is the id Grok Build gave it, which a fork keeps. Parts of one prompt have the same `prompt`.
    private func line(_ kind: String, _ text: String, event: String, at ms: Int64, in session: String, prompt: Int? = nil) -> String {
        var update: [String: Any] = ["sessionUpdate": kind, "content": ["type": "text", "text": text]]
        if let prompt { update["_meta"] = ["promptIndex": prompt] }
        return json(["timestamp": ms / 1000, "method": "session/update", "params": [
            "sessionId": session, "update": update,
            "_meta": ["eventId": event, "agentTimestampMs": ms]
        ] as [String: Any]])
    }

    /// Grok Build can say only afterwards that a session is a subagent's. No line of it changes then, and after a Forget
    /// the store knows least about what it has read.
    @Test func aSessionThatTurnsOutToBeASubagentsKeepsNoWords() throws {
        try summarise(Self.parent)
        try write([line("user_message_chunk", "walrus question", event: Self.parent + "-1", at: base, in: Self.parent),
                   line("user_message_chunk", "puffin task", event: Self.parent + "-2", at: base + 1_000, in: Self.parent),
                   line("agent_message_chunk", "heron answer", event: Self.parent + "-3", at: base + 2_000, in: Self.parent)], to: Self.parent)
        let store = try sandbox.store()
        try store.ingest(from: adapter)
        #expect(try store.search("puffin").map(\.kind) == [.ownerTurn])
        try store.forget(.timeMs(base..<base + 1))
        // Reads the file once more. From then on it is known as read, and nothing else of it.
        try store.ingest(from: adapter)

        try summarise(Self.parent, kind: "subagent")
        for pass in ["the next", "one more", "from the start"] {
            if pass == "from the start" { try store.resetCursors(of: adapter.source) }
            let report = try store.ingest(from: adapter)
            #expect(report.updated == (pass == "the next" ? 2 : 0), "\(pass)")
            let records = try store.records()
            #expect(records.map(\.kind) == [.subagentWork, .subagentWork] && records.allSatisfy(\.text.isEmpty), "\(pass)")
            for word in ["puffin", "heron"] { #expect(try !sandbox.storeFilesContain(word), "\(word), \(pass)") }
        }
    }

    /// A fork starts with copies of its parent's lines, under its own session id. A count that starts again gives an
    /// event id a second time.
    @Test(arguments: [true, false])
    func aForkAddsOnlyWhatIsNewInIt(_ isParentFirst: Bool) throws {
        func own(_ text: String, _ count: Int, _ ms: Int64, in session: String) -> String {
            line("user_message_chunk", text, event: "\(Self.parent)-\(count)", at: ms, in: session)
        }
        func copied(in session: String) -> [String] {
            [own("walrus question", 1, base, in: session), own("heron question", 1, base + 60_000, in: session)]
        }
        let store = try sandbox.store()
        func parent() throws {
            try summarise(Self.parent)
            try write(copied(in: Self.parent), to: Self.parent)
        }
        func fork() throws {
            try summarise(Self.child, kind: "fork")
            try write(copied(in: Self.child) + [line("user_message_chunk", "puffin question", event: Self.child + "-2", at: base + 90_000, in: Self.child)], to: Self.child)
        }
        for write in isParentFirst ? [parent, fork] : [fork, parent] {
            try write()
            try store.ingest(from: adapter)
        }
        let records = try store.records().sorted { $0.startMs < $1.startMs }
        #expect(records.map(\.text) == ["walrus question", "heron question", "puffin question"])
        #expect(records.map(\.sessionID) == [Self.parent, Self.parent, Self.child])
    }

    /// What a fork copied says nothing of who said it. Here one original was a command's and is gone, and another was
    /// gone before anybody read it.
    @Test func aForkDoesNotMakeItsCopiesThePersonsOwn() throws {
        func prompt(_ text: String, _ count: Int, in session: String) -> String {
            line("user_message_chunk", text, event: "\(Self.parent)-\(count)", at: base + Int64(count), in: session)
        }
        try summarise(Self.parent, kind: "headless")
        try write([prompt("walrus", 1, in: Self.parent)], to: Self.parent)
        let store = try sandbox.store()
        try store.ingest(from: adapter)
        try FileManager.default.moveItem(at: sessions.appendingPathComponent("work-alpha/\(Self.parent)"), to: sandbox.root.appendingPathComponent("gone"))

        try summarise(Self.child, kind: "fork")
        try write([prompt("walrus", 1, in: Self.child), prompt("heron", 2, in: Self.child)], to: Self.child)
        for _ in 1...2 { try store.ingest(from: adapter) }
        let records = try store.records().sorted { $0.startMs < $1.startMs }
        #expect(records.count == 2 && records.allSatisfy(\.text.isEmpty))
        #expect(records.first?.kind == .subagentWork)
        for word in ["walrus", "heron"] { #expect(try !sandbox.storeFilesContain(word), "\(word)") }
    }

    @Test func whatIsNoLongerInASubagentsLogKeepsNoWordsEither() throws {
        let kept = line("user_message_chunk", "puffin task", event: Self.parent + "-2", at: base + 1_000, in: Self.parent)
        try summarise(Self.parent)
        try write([line("user_message_chunk", "walrus question", event: Self.parent + "-1", at: base, in: Self.parent), kept], to: Self.parent)
        let store = try sandbox.store()
        try store.ingest(from: adapter)

        try write([kept], to: Self.parent)
        try summarise(Self.parent, kind: "subagent")
        for _ in 1...2 { try store.ingest(from: adapter) }
        #expect(try store.records().map(\.kind) == [.subagentWork, .subagentWork])
        for word in ["walrus", "puffin"] { #expect(try !sandbox.storeFilesContain(word), "\(word)") }
    }

    @Test func aCorrectedFolderIsTakenAfterAForgetToo() throws {
        try summarise(Self.parent)
        try write([line("user_message_chunk", "walrus question", event: Self.parent + "-1", at: base, in: Self.parent),
                   line("user_message_chunk", "puffin question", event: Self.parent + "-2", at: base + 1_000, in: Self.parent)], to: Self.parent)
        let store = try sandbox.store()
        try store.ingest(from: adapter)
        try store.forget(.timeMs(base..<base + 1))
        try store.ingest(from: adapter)

        try summarise(Self.parent, folder: "/work/beta")
        #expect(try store.ingest(from: adapter).updated == 1)
        #expect(try store.records().map(\.workingFolder) == ["/work/beta"])
        #expect(try store.ingest(from: adapter).updated == 0)
        // Nothing the Forget took away came back with it.
        #expect(try store.cursor(of: adapter.source, inputID: sessions.appendingPathComponent("work-alpha/\(Self.parent)/updates.jsonl").path) == nil)
    }

    /// The store knows the prompt from a fork's copy when its own session says that a command ran it.
    @Test func anOriginalThatComesBackIsStillKeptFromWhatWasSaidOfIt() throws {
        func prompt(_ text: String, _ count: Int, in session: String) -> String {
            line("user_message_chunk", text, event: "\(Self.parent)-\(count)", at: base + Int64(count), in: session)
        }
        let store = try sandbox.store()
        try summarise(Self.child, kind: "fork")
        try write([prompt("walrus", 1, in: Self.child)], to: Self.child)
        try store.ingest(from: adapter)
        try summarise(Self.parent, kind: "headless")
        try write([prompt("heron", 2, in: Self.parent)], to: Self.parent)
        try store.ingest(from: adapter)

        try summarise(Self.parent)
        try write([prompt("walrus", 1, in: Self.parent), prompt("heron", 2, in: Self.parent)], to: Self.parent)
        for _ in 1...2 { try store.ingest(from: adapter) }
        #expect(try store.records().map(\.kind) == [.subagentWork, .subagentWork])
        for word in ["walrus", "heron"] { #expect(try !sandbox.storeFilesContain(word), "\(word)") }
    }

    @Test func aPromptAnAgentSentStaysSoWithoutThePartThatSaidIt() throws {
        let first = line("user_message_chunk", "puffin", event: Self.parent + "-1", at: base, in: Self.parent, prompt: 0)
        try summarise(Self.parent)
        try write([first, line("user_message_chunk", "Act as the planner sub-agent for this task.",
                               event: Self.parent + "-2", at: base + 1, in: Self.parent, prompt: 0)], to: Self.parent)
        let store = try sandbox.store()
        try store.ingest(from: adapter)
        #expect(try store.records().map(\.kind) == [.subagentWork])

        try write([first], to: Self.parent)
        for _ in 1...2 { try store.ingest(from: adapter) }
        #expect(try store.records().map(\.kind) == [.subagentWork])
        #expect(try !sandbox.storeFilesContain("puffin"))
    }
}
