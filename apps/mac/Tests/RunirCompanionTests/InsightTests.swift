import Foundation
import RunirSources
import Testing
import TestSupport
@testable import RunirCompanion

@Suite(.limited) struct InsightTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }
    private let now = Date(timeIntervalSince1970: 691_300) // Day 8, 00:01:40 UTC

    private func turn(_ seconds: Int64, _ session: String, _ text: String, kind: ActivityKind = .ownerTurn,
                      folder: String? = nil, origin: PromptOrigin = .app, automated: Bool = false,
                      source: SourceID = "studio") throws -> ActivityRecord {
        try ActivityRecord(source: source, sourceReference: "\(session)/\(seconds)", sessionID: session,
                           kind: kind, startMs: seconds * 1000, workingFolder: folder,
                           promptOrigin: origin, isAutomatedPrompt: automated, text: text)
    }

    @Test func onlyRecentOwnerChainsWithAnInstalledMatchEarnACard() throws {
        let chain = "weave --expanded && polish output"
        let records = try [
            turn(172_799, "old", chain), turn(190_000, "a", chain), turn(650_000, "b", chain),
            turn(691_201, "c", chain, automated: true), turn(691_202, "d", chain, origin: .parentAgent),
            turn(691_203, "e", chain, kind: .agentTurn), turn(691_204, "f", chain),
            turn(691_301, "future", chain)
        ]
        let tools = [InstalledTool(name: "glaze", description: "Weave and polish a document")]
        let cards = Insight.cards(records: records, inventory: tools, now: now, calendar: calendar)
        #expect(cards.map(\.kind) == [.commands])
        #expect(cards.first?.tool.name == "glaze")
        #expect(cards.first?.fragment == "weave → polish")
        #expect(cards.first?.evidence.map(\.time.milliseconds) == [190_000_000, 650_000_000, 691_204_000])
        #expect(Insight.cards(records: records, inventory: [.init(name: "weave", description: "Weave cloth")],
                              now: now, calendar: calendar).isEmpty)
        #expect(Insight.cards(records: Array(records.dropLast(2)), inventory: tools, now: now, calendar: calendar).isEmpty)
    }

    @Test func repeatedEditsRequireTheReplacedWordsInThatSessionsPrecedingReply() throws {
        let records = try [
            turn(200_000, "a", "Here is a draft diagram.", kind: .agentTurn),
            turn(200_001, "a", "draft diagram → vector diagram"),
            turn(600_000, "b", "A draft diagram", kind: .agentTurn),
            turn(600_001, "b", "draft diagram → vector diagram"),
            turn(691_202, "c", "draft diagram", kind: .agentTurn, source: "another"),
            turn(691_203, "c", "draft diagram → vector diagram"),
            turn(691_204, "d", "The draft diagram is ready", kind: .agentTurn),
            turn(691_205, "d", "draft diagram → vector diagram")
        ]
        let tools = [InstalledTool(name: "illustrate", description: "Create a vector diagram")]
        let cards = Insight.cards(records: records, inventory: tools, now: now, calendar: calendar)
        #expect(cards.map(\.kind) == [.corrections])
        #expect(cards.first?.fragment == "vector diagram")
        #expect(cards.first?.evidence.map(\.time.milliseconds) == [200_001_000, 600_001_000, 691_205_000])
    }

    @Test func quickRestartsRequireTheSameOpeningRequestAndFolderPair() throws {
        let records = try [
            turn(200_000, "a", "Draw the tide chart", folder: "/one"),
            turn(200_100, "b", "Draw the tide chart", folder: "/two"),
            turn(300_000, "c", "Update the moon table", folder: "/one"),
            turn(300_200, "d", "Update the moon table", folder: "/two"),
            turn(400_000, "e", "Choose another pencil shade", folder: "/one"),
            turn(401_000, "f", "Choose another pencil shade", folder: "/two"),
            turn(691_201, "g", "Compare two lunar calendars", folder: "/one"),
            turn(691_202, "h", "Compare two lunar calendars", folder: "/two")
        ]
        let tools = [InstalledTool(name: "orient", description: "Check the working directory before editing")]
        let cards = Insight.cards(records: records, inventory: tools, now: now, calendar: calendar)
        #expect(cards.map(\.kind) == [.folders])
        #expect(cards.first?.fragment == nil)
        #expect(cards.first?.evidence.map(\.time.milliseconds) == [200_100_000, 300_200_000, 691_202_000])
        #expect(cards.first?.evidence.compactMap(\.earlier?.milliseconds) == [200_000_000, 300_000_000, 691_201_000])
    }

    @Test func localMetadataCanSupplyTheMatchButInstructionsAndLooseCacheEntriesCannot() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ path: String, _ content: String) throws {
            let url = home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try write(".agents/skills/book/SKILL.md", "---\nname: booklet\ndescription: Print pages\n---\ntrim && bind")
        try write(".claude/commands/paper.md", "---\ndescription: Fold sheets\n---\ntrim && bind")
        try write(".pi/agent/extensions/lining.ts", "// trim && bind")
        try write(".codex/plugins/cache/old/.codex-plugin/plugin.json", #"{"name":"old","description":"Trim and bind"}"#)
        let records = try [turn(400_000, "a", "trim && bind"), turn(600_000, "b", "trim && bind"),
                           turn(691_205, "c", "trim && bind")]
        let tools = InstalledTool.inventory(home: home)
        #expect(tools.map(\.name).sorted() == ["booklet", "lining", "paper"])
        #expect(Insight.cards(records: records, inventory: tools, now: now, calendar: calendar).isEmpty)
        try write(".claude/plugins/press/.claude-plugin/plugin.json",
                  #"{"name":"press","description":"Trim and bind\nother instructions"}"#)
        let cards = Insight.cards(records: records, inventory: InstalledTool.inventory(home: home), now: now, calendar: calendar)
        #expect(cards.first?.tool.name == "press")
        #expect(cards.first?.tool.description == "Trim and bind")
    }

    @Test func dismissLastsThroughTodayAndMutedKindsStayHiddenAfterRelaunch() throws {
        let defaults = MemoryDefaults()
        let store = InsightDismissals(defaults: defaults)
        store.dismiss(.commands, on: now, calendar: calendar)
        store.mute(.folders)
        let reopened = InsightDismissals(defaults: defaults)
        #expect(reopened.hidden(on: now, calendar: calendar) == [.commands, .folders])
        #expect(reopened.hidden(on: Date(timeIntervalSince1970: 777_600), calendar: calendar) == [.folders])
    }

    @Test func oneDailySlotPerKindWithNoSubstitutionAsMoreActivityArrives() throws {
        var records: [ActivityRecord] = []
        for (i, start) in [200_000, 300_000, 691_201].enumerated() {
            let s = Int64(start)
            records += try [
                turn(s, "first\(i)", "draw another chart now", folder: "/one"),
                turn(s + 1, "second\(i)", "draw another chart now", folder: "/two"),
                turn(s + 2, "second\(i)", "pencil sketch", kind: .agentTurn),
                turn(s + 3, "second\(i)", "pencil sketch -> ink drawing"),
                turn(s + 4, "second\(i)", "weave && polish"),
                turn(s + 5, "second\(i)", "trim && bind")
            ]
        }
        let tools = [
            InstalledTool(name: "archive", description: "List working directory contents, weave and polish, trim and bind"),
            InstalledTool(name: "weave-polish", description: "Polish the woven pages"),
            InstalledTool(name: "ink", description: "Produce an ink drawing"),
            InstalledTool(name: "orient", description: "Check the working directory before editing")
        ]
        let cards = Insight.cards(records: records.reversed(), inventory: tools, now: now, calendar: calendar)
        #expect(cards.map(\.kind) == [.commands, .corrections, .folders])
        #expect(cards.map(\.tool.name) == ["weave-polish", "ink", "orient"])
        let afterForget = Array(records.dropLast(6))
        #expect(Insight.cards(records: afterForget, inventory: tools, now: now, calendar: calendar).isEmpty)
    }

    @Test func repeatedSubcommandsCanVaryTheirInputsWithoutQuotingThemOrParsingQuotedPipes() throws {
        let records = try [
            turn(200_000, "a", "folio trim one && folio bind one"),
            turn(400_000, "b", "folio trim two && folio bind two"),
            turn(691_201, "c", "folio trim three && folio bind three")
        ]
        let tools = [InstalledTool(name: "folio", description: "Trim and bind a booklet")]
        let cards = Insight.cards(records: records, inventory: tools, now: now, calendar: calendar)
        #expect(cards.map(\.tool.name) == ["folio"])
        #expect(cards.first?.fragment == nil)
        let quoted = try [turn(200_000, "a", "trim 'one | bind two'"), turn(400_000, "b", "trim 'one | bind two'"),
                          turn(691_201, "c", "trim 'one | bind two'")]
        #expect(Insight.cards(records: quoted, inventory: tools, now: now, calendar: calendar).isEmpty)
    }
}
