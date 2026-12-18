import Foundation
import os
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct StretchBuilderTests {
    private let midnight = Date(timeIntervalSince1970: 0)

    private func event(
        _ id: String, _ kind: ActivityKind, _ minute: Int, until: Int? = nil,
        project: String? = "a", source: SourceID = "alpha", session: String? = "one",
        from: String? = nil, detail: String? = nil
    ) throws -> ActivityRecord {
        var record = try ActivityRecord(
            source: source, sourceReference: id, sessionID: session, kind: kind, detail: detail,
            startMs: Int64(minute) * 60_000, endMs: until.map { Int64($0) * 60_000 }, startedFrom: from)
        record.project = project.map { .init(projectID: $0, confidence: 1) }
        return record
    }

    @Test func parallelProjectsAndLongRecordsRollUpWithoutMultiplyingMinutes() throws {
        let records = try [
            event("ask", .ownerTurn, 3),
            event("work", .agentTurn, 4, until: 8),
            event("call", .toolCall, 5, source: "beta"),
            event("child", .subagentWork, 5, until: 7, project: "b"),
            event("more", .agentTurn, 5, project: "c"),
            event("later", .toolCall, 15)
        ]
        var builder = StretchBuilder(timeZone: .gmt)
        builder.update(Array(records.prefix(3)))
        let alone = builder.day(containing: midnight)
        builder.update(Array(records.dropFirst(3)))
        let day = builder.day(containing: midnight)
        #expect(day.slices.map { $0.projects["a"]?.estimatedOwnerMinutes } == [2, 3, 0])
        #expect(day.slices.map { $0.projects["a"]?.agentMinutes } == [1, 3, 1])
        #expect(day.slices[1].activity.sourceCounts == ["alpha": 4, "beta": 1])
        #expect(day.slices[1].activity.sessions.count == 2)
        #expect(day.drawingSlices.count == 2)
        #expect(day.drawingSlices[0].projects["a"]?.sourceCounts == ["alpha": 2, "beta": 1])
        #expect(day.drawingSlices[0].activity.agentMinutes == 4)
        #expect(day.stretches.map(\.projectID).sorted() == ["a", "a", "b", "c"])
        #expect(day.stretches[0].extent == records[0].start..<records[1].end)
        #expect(day.stretches[0].activity == day.drawingSlices[0].projects["a"])
        #expect(day.leftOff["a"]?.recordID == records.last?.id)
        #expect(day.summary.estimatedOwnerProjectMinutes == alone.summary.estimatedOwnerProjectMinutes)
        #expect(day.summary.estimatedOwnerProjectMinutes == 5)
        #expect(day.summary.activeWallClockMinutes == 6)
        #expect(day.summary.agentProjectMinutes == 8)
        #expect(day.summary.agentWallClockMinutes == 5)
        #expect(day.summary.parallelAgentMinutes == 2)
        #expect(day.summary.projectIDs == ["a", "b", "c"])
        #expect(day.summary.sources == ["alpha", "beta"])
        #expect(day.summary.sessions.count == 2)
    }

    @Test func windowIsAdjustableAndCaptureCannotExtendIt() throws {
        let records = try [
            event("unknown", .ownerTurn, 4, source: "pi"),
            event("typed", .ownerTurn, 6),
            event("screen", .screenText, 9, source: "capture"),
            event("late", .toolCall, 15)
        ]
        var builder = StretchBuilder(timeZone: .gmt, ownerWindowMinutes: 3) {
            $0.sourceReference == "typed" ? .owner : .inferred(from: $0)
        }
        builder.update(records)
        let day = builder.day(containing: midnight)
        #expect(day.summary.ownerTurns == 2)
        #expect(day.summary.estimatedOwnerProjectMinutes == 5)
        #expect(day.summary.estimatedOwnerWallClockMinutes == 5)
        #expect(day.summary.uncertainOwnerWallClockMinutes == 2)
        #expect(day.summary.uncertainOwnerProjectMinutes == 2)
        #expect(day.summary.ownerMinutesByOrigin == [.owner: 3, .unknown: 2])
        #expect(day.slices[1].projects["a"]?.uncertainOwnerMinutes == 1)
        #expect(day.slices.last?.projects["a"]?.estimatedOwnerMinutes == 0)
    }

    @Test func onlyCaptureLogLabelsExplainEmptySessionSlices() throws {
        let records = try [
            event("active", .agentTurn, 0),
            event("screen", .screenText, 6, project: nil, source: "capture", session: nil),
            event("again", .clipboard, 6, project: nil, source: "capture", session: nil),
            event("known", .screenText, 7, source: "capture", session: nil),
            event("awake", .presence, 6, until: 8, source: "capture", detail: "Awake and unlocked"),
            event("stopped", .gap, 8, until: 11, source: "capture", detail: "Locked, asleep or paused"),
            event("excluded", .gap, 11, source: "capture", detail: "Excluded from capture"),
            event("off", .gap, 12, until: 14, source: "capture", detail: "Capture off or Mac asleep"),
            event("guess", .gap, 14, detail: "Away"),
            event("only", .screenText, 16, project: "unattributed", source: "capture", session: nil)
        ]
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: midnight..<midnight.addingTimeInterval(86_400), with: records)
        let day = builder.day(containing: midnight)
        let segments = try #require(day.gaps.first?.segments)
        #expect(segments.map(\.presence) == [
            .unknown, .awake("Awake and unlocked"), .gap("Locked, asleep or paused"),
            .gap("Excluded from capture"), .gap("Capture off or Mac asleep"), .unknown
        ])
        #expect(segments.map { Int($0.extent.lowerBound.timeIntervalSince1970 / 60) } == [1, 6, 8, 11, 12, 14])
        #expect(day.gaps.first?.presence == .unknown)
        #expect(day.gaps.last?.extent.upperBound == day.extent.upperBound)
        #expect(day.summary.sessionWallClockMinutes == 1)
        #expect(day.summary.activeWallClockMinutes == 4)
        #expect(day.summary.presenceMinutes == 3)
        #expect(day.summary.unattributedCaptureMinutes == 2)
        #expect(day.slices[1].unattributedCapture.captureMinutes == 1)
        #expect(day.drawingSlices[0].projects["a"]?.captureMinutes == 1)
        #expect(day.stretches.count == 2)
        #expect(day.leftOff["a"]?.time == records[3].start)
        #expect(day.leftOff.count == 1)
        #expect(day.summary.estimatedOwnerProjectMinutes == 0)
    }

    @Test func repeatedAndContradictorySamplesAreOrderIndependent() throws {
        let records = try [
            event("later", .presence, 4, source: "capture", detail: "Unknown"),
            event("missing", .gap, 3, source: "capture"),
            event("conflict", .gap, 1, source: "capture", detail: "Excluded from capture"),
            event("first", .presence, 0, until: 2, source: "capture", detail: "Awake and unlocked"),
            event("repeat", .presence, 0, until: 2, source: "capture", detail: "Awake and unlocked")
        ]
        var builder = StretchBuilder(timeZone: .gmt)
        builder.update(records)
        let day = builder.day(containing: midnight)
        #expect(day.presence.map(\.presence) == [.awake("Awake and unlocked"), .unknown])
        #expect(day.presence.last?.extent.lowerBound == midnight.addingTimeInterval(60))
        #expect(day.summary.presenceMinutes == 1)
        var reversed = StretchBuilder(timeZone: .gmt)
        reversed.update(records.reversed())
        #expect(reversed.day(containing: midnight) == day)
    }

    @Test func lateUpsertMovesBetweenCachedDaysAndMatchesBatch() throws {
        let early = try event("work", .agentTurn, 1_439, until: 1_442)
        let late = try event("prompt", .ownerTurn, 1_439)
        let moved = try event("work", .toolCall, 5, project: "b")
        let next = Date(timeIntervalSince1970: 86_400)
        var incremental = StretchBuilder(timeZone: .gmt)
        incremental.update([early])
        #expect(incremental.day(containing: midnight).summary.agentProjectMinutes == 1)
        #expect(incremental.day(containing: midnight).leftOff["a"]?.time.milliseconds == next.milliseconds)
        #expect(incremental.day(containing: next).summary.agentProjectMinutes == 2)
        incremental.update([late, late])
        var batch = StretchBuilder(timeZone: .gmt)
        batch.update([late, early])
        #expect(incremental.day(containing: midnight) == batch.day(containing: midnight))
        #expect(incremental.day(containing: midnight).summary.estimatedOwnerProjectMinutes == 1)
        #expect(incremental.day(containing: next).summary.ownerTurns == 0)
        incremental.update([moved], removing: [late.id])
        var fresh = StretchBuilder(timeZone: .gmt)
        fresh.update([moved])
        #expect(incremental.day(containing: midnight) == fresh.day(containing: midnight))
        #expect(incremental.day(containing: next) == fresh.day(containing: next))
    }

    @Test func localDaysSkipAndRepeatHoursWithoutLosingUTCMinutes() throws {
        var builder = StretchBuilder(timeZone: try #require(TimeZone(identifier: "America/New_York")))
        let spring = try Date("2026-03-08T05:00:00Z", strategy: .iso8601)
        let fall = try Date("2026-11-01T04:00:00Z", strategy: .iso8601)
        let start = Int(fall.timeIntervalSince1970 / 60)
        builder.update(try [
            event("previous", .ownerTurn, start - 1),
            event("first", .toolCall, start + 90),
            event("second", .toolCall, start + 150),
            event("tomorrow", .toolCall, start + 1_500)
        ])
        #expect(builder.day(containing: spring).extent.upperBound == spring.addingTimeInterval(23 * 3600))
        let day = builder.day(containing: fall)
        #expect(day.extent == fall..<fall.addingTimeInterval(25 * 3600))
        #expect(day.summary.ownerTurns == 0)
        #expect(day.summary.agentProjectMinutes == 2)
        #expect(day.slices.map { $0.extent.lowerBound.timeIntervalSince(fall) } == [5_400, 9_000])
    }
}

extension StretchBuilderTests {
    @Test func interactiveAndAutomatedPromptsRemainSessionEvidence() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        builder.update(try [
            event("sdk", .ownerTurn, 0, source: "claude-code", from: "sdk-cli"),
            event("sdk2", .ownerTurn, 5, source: "codex", from: "sdk-cli"),
            event("child", .ownerTurn, 15, source: "pi", from: "subagent"),
            event("job", .ownerTurn, 25, from: "scheduled")
        ])
        let day = builder.day(containing: midnight)
        #expect(day.summary.ownerTurns == 2)
        #expect(day.summary.sessionWallClockMinutes == 4)
        #expect(day.summary.sources.count == 4)
        #expect(day.summary.excludedPrompts == 2)
        #expect(day.summary.ownerMinutesByOrigin == [.app: 10])
        #expect(day.summary.ownerMinutesByStartedFrom["sdk-cli"] == 10)
        let anonymous = try event("front", .ownerTurn, 40, source: "codex", from: "example-desktop")
        #expect(StretchBuilder.PromptOrigin.inferred(from: anonymous) == .unknown)
        #expect(day.summary.estimatedOwnerWallClockMinutes == 10)

        // A prompt that names T3 Code counts once, under that name, and is still part of the Codex session it stands in.
        builder.update(try [event("marked", .ownerTurn, 45, project: "t3", source: "codex", from: "T3 Code"),
                            event("marked child", .ownerTurn, 46, project: "t3", source: "codex", from: "T3 Code", detail: "delegated-task")])
        let more = builder.day(containing: midnight)
        #expect(more.slices.last?.projects["t3"]?.sourceCounts == ["t3-code": 2])
        #expect(more.slices.last?.projects["t3"]?.sessions == [TimelineSession(source: "codex", id: "one")])
        #expect(more.summary.ownerTurns == 3 && more.summary.excludedPrompts == 3)
    }

    @Test func ownerMinutesFollowLatestPromptAcrossBoundaries() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        for minute in 0..<5 {
            builder.update([try event("one", .ownerTurn, minute)])
            #expect(builder.day(containing: midnight).summary.estimatedOwnerWallClockMinutes == 5)
        }
        builder.update(try [event("b", .ownerTurn, 6, project: "b"), event("a", .toolCall, 7)])
        let day = builder.day(containing: midnight)
        #expect(day.summary.estimatedOwnerProjectMinutes == 7)
        #expect(day.drawingSlices.first?.projects["a"]?.estimatedOwnerMinutes == 2)
    }

    @Test func unknownCoverageAndKindsDoNotAssertInactivity() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        #expect(builder.day(containing: midnight).gaps.isEmpty)
        #expect(builder.day(containing: Date()).gaps.allSatisfy { $0.extent.upperBound <= Date() })
        try builder.replace(range: midnight..<midnight.addingTimeInterval(86_400),
                        with: [try event("new", "unrecognised", 1)])
        #expect(builder.day(containing: midnight).summary.unknownKinds["unrecognised"] == 1)
        #expect(!builder.day(containing: midnight).gaps.contains { $0.reason == "No session activity" })
    }

    @Test func presenceAndLongSpansLimitEstimates() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        builder.update(try [
            event("ask", .ownerTurn, 0), event("reply", .agentTurn, 0, until: 30),
            event("lock", .gap, 1, until: 3, source: "capture", detail: "Locked, asleep or paused"),
            event("off", .gap, 3, until: 5, source: "capture", detail: "Capture off or Mac asleep")
        ])
        let day = builder.day(containing: midnight)
        #expect(day.summary.estimatedOwnerProjectMinutes == 1)
        #expect(day.summary.agentProjectMinutes == 30)
        #expect(day.presence.map(\.presence).contains(.gap("Locked, asleep or paused")))
        #expect(day.lastActivity["a"]?.lastOwnerPrompt == midnight)
        #expect(day.lastActivity["a"]?.kind == .agentTurn)
        #expect(day.lastActivity["a"]?.lastAgentActivity == Date(timeIntervalSince1970: 1800))
        #expect(day.leftOff["a"]?.time == Date(timeIntervalSince1970: 1800))
        builder.update([try event("reply", .agentTurn, 0, until: 14_400)])
        let middle = builder.day(containing: midnight.addingTimeInterval(86_400))
        #expect(middle.summary.agentProjectMinutes == 0)
        #expect(middle.summary.clippedAgentRecords == 1)
    }

    @Test func attributionAndActualPauseReachTheList() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        var first = try event("one", .toolCall, 4)
        builder.update([first])
        let original = builder.day(containing: midnight)
        first.project = .init(projectID: "a", confidence: 0.5, rule: .sibling)
        builder.update([first])
        #expect(builder.day(containing: midnight) != original)
        builder.update([try event("two", .toolCall, 10)])
        let spaced = builder.day(containing: midnight)
        #expect(spaced.stretches.first?.extent.lowerBound == first.start)
        #expect(spaced.stretches.first?.activity.attributions.first?.rule == .sibling)
        #expect(spaced.drawingSlices.first?.projects["a"]?.minimumConfidence == 0.5)
        #expect(spaced.stretches.count == 2)
        var wider = StretchBuilder(timeZone: .gmt, pauseMinutes: 7)
        wider.update([first, try event("two", .toolCall, 10)])
        #expect(wider.day(containing: midnight).stretches.count == 1)
        builder.update([try event("one", .toolCall, 0), try event("two", .toolCall, 9)])
        #expect(builder.day(containing: midnight).stretches.count == spaced.stretches.count)
    }

    @Test func changesOfEvidenceDoNotCreateMoreBreaks() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: midnight..<midnight.addingTimeInterval(172_800), with: (0..<60).map {
            try event("sample-\($0)", .gap, $0, source: "capture", detail: $0.isMultiple(of: 2) ? "Locked, asleep or paused" : "Excluded from capture")
        })
        let gaps = builder.day(containing: midnight).gaps
        let tomorrow = builder.day(containing: midnight.addingTimeInterval(86_400))
        #expect(gaps.count == 1)
        #expect(gaps.first?.segments.count == 61)
        let after = try #require(tomorrow.gaps.first)
        #expect(gaps.last?.joins(after) == true)
    }
}

extension StretchBuilderTests {
    @Test func rangeRefreshUsesOnlyTimelineMetadataAndReflectsRemovals() async throws {
        let sandbox = try Sandbox()
        let store = try sandbox.store()
        let next = midnight.addingTimeInterval(86_400)
        let today = midnight..<next
        try store.ingest([record("prior", at: -1, until: 1), record("private", at: 1, title: "invented"),
                          record("other", at: next.milliseconds)])
        let records = try store.timelineRecords(in: today)
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.text.isEmpty && $0.windowTitle == nil && $0.workingFolder == nil })
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: today, with: records)
        let partial = builder.day(containing: midnight, asOf: midnight.addingTimeInterval(3600))
        #expect(partial.loadedExtent?.upperBound == midnight.addingTimeInterval(3600))
        #expect(partial.gaps.last?.extent.upperBound == partial.loadedExtent?.upperBound)
        #expect(builder.day(containing: next).loadedExtent == nil)
        try builder.replace(range: today, with: [])
        #expect(builder.day(containing: midnight).summary.sessions.isEmpty)
        #expect(builder.day(containing: midnight).gaps.first?.reason == "No session activity")
        let cache = TimelineCache(store: store, timeZone: .gmt)
        let original = try await cache.day(containing: midnight)
        #expect(original.summary.agentMinutesTouched == 1)
        try store.ingest([record("late", at: 61_000)])
        await cache.invalidate(today)
        let refreshed = try await cache.day(containing: midnight)
        #expect(refreshed.summary.agentMinutesTouched == 2)
    }

    @Test func distinctMinutesTouchedExactFinishAndStableTie() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        var records: [ActivityRecord] = try (0..<60).map { (i: Int) -> ActivityRecord in
            let start = Int64(i) * 60_000
            return try ActivityRecord(source: "test", sourceReference: String(i), kind: .toolCall,
                               startMs: start, endMs: start + 1_000)
        }
        let edge = try ActivityRecord(source: "test", sourceReference: "edge", kind: .agentTurn,
                                      startMs: 4_199_500, endMs: 4_200_500)
        let tie = try ActivityRecord(source: "test", sourceReference: "tie", kind: .toolCall,
                                     startMs: edge.startMs, endMs: edge.endMs)
        records += [edge, tie, try event("other", .toolCall, 0, project: "other")]
        builder.update(records)
        let day = builder.day(containing: midnight)
        #expect(day.summary.agentMinutesTouched == 62)
        #expect(day.summary.parallelProjectAgentMinutes == 1)
        #expect(day.summary.projectIDs.isEmpty)
        #expect(day.slices.first?.projects.keys.sorted() == ["other", "unattributed"])
        #expect(day.lastActivity["unattributed"]?.recordID == max(edge.id, tie.id))
        #expect(day.lastActivity["unattributed"]?.lastAgentActivity == edge.end)
        #expect(day.drawingSlices.first?.extent.upperBound == midnight.addingTimeInterval(900))
        #expect(day.drawingSlices[0].projects["unattributed"]?.agentMinutesTouched == 15)
    }

    @Test func localMidnightLimitsPromptsOnShortAndLongDays() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        for (stamp, hours) in [("2026-03-08T05:00:00Z", 23), ("2026-11-01T04:00:00Z", 25)] {
            let start = try Date(stamp, strategy: .iso8601)
            let next = start.addingTimeInterval(Double(hours * 3600))
            let last = Int(next.timeIntervalSince1970 / 60) - 1
            var builder = StretchBuilder(timeZone: zone)
            builder.update([try event("late", .ownerTurn, last, until: last + 3)])
            #expect(builder.day(containing: start).summary.estimatedOwnerWallClockMinutes == 1)
            #expect(builder.day(containing: next).summary.ownerTurns == 0)
        }
    }
}

extension StretchBuilderTests {
    @Test func cacheFollowsCommittedWritesEvenWithoutInvalidation() async throws {
        let box = try Sandbox()
        let store = try box.store()
        let cache = TimelineCache(store: store, timeZone: .gmt)
        let first = try event("first", .toolCall, 2)
        let second = try event("second", .agentTurn, 12)
        try store.ingest([first])
        let before = try await cache.day(containing: midnight)
        #expect(before.summary.agentMinutesTouched == 1)
        try store.ingest([second])
        await cache.invalidate(second.start..<second.end)
        let added = try await cache.day(containing: midnight)
        #expect(added.summary.agentMinutesTouched == 2)
        let writer = try box.store()
        try writer.save(Project(id: "new", name: "New"))
        try writer.attribute(.init(projectID: "new", confidence: 1), toRecordIDs: [first.id])
        let assigned = try await cache.day(containing: midnight)
        #expect(assigned.summary.projectIDs == ["new"])
        try store.forget(.source("alpha"))
        let forgotten = try await cache.day(containing: midnight)
        #expect(forgotten.summary.sessions.isEmpty && forgotten.stretches.isEmpty)
        let today = Date.now
        let unfinished = try await cache.day(containing: today, asOf: .distantFuture)
        let coverage = try #require(unfinished.loadedExtent)
        #expect(coverage.upperBound <= Date.now)
        #expect(coverage.upperBound < unfinished.extent.upperBound)
    }

    @Test func gapsOnlyWithholdEvidenceWhereItIsMissing() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        let range = midnight..<midnight.addingTimeInterval(86_400)
        try builder.replace(range: range, with: [
            event("parent", .ownerTurn, 10, from: "parent-agent"),
            event("unknown", "new-kind", 20, until: 30),
            event("known", .toolCall, 30),
            event("long", .agentTurn, 60, until: 421)
        ])
        let day = builder.day(containing: midnight)
        #expect(day.gaps.map(\.absenceKnown) == [true, false, true, false, true])
        #expect(day.summary.excludedPrompts == 1)
        #expect(day.summary.clippedAgentRecords == 1)
        #expect(day.lastActivity["a"]?.time == midnight.addingTimeInterval(421 * 60))
        #expect(day.summary.agentMinutesTouched == 3)
        builder.update([try event("long", .agentTurn, 60, until: 420)])
        let exact = builder.day(containing: midnight)
        #expect(exact.summary.agentMinutesTouched == 361)
        #expect(exact.summary.clippedAgentRecords == 0)
        #expect(exact.gaps.map(\.absenceKnown) == [true, false, true, true])
    }

    @Test func cachedMiddleDayTracksLongSpansAcrossAddRemoveAndReplace() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        let range = midnight..<midnight.addingTimeInterval(86_400)
        try builder.replace(range: range, with: [])
        let empty = builder.day(containing: midnight)
        let long = try event("across", .agentTurn, -120, until: 1_500)
        builder.update([long])
        let middle = builder.day(containing: midnight)
        #expect(middle.summary.clippedAgentRecords == 1)
        #expect(middle.gaps.first?.reason == "Unknown")
        builder.update([], removing: [long.id])
        #expect(builder.day(containing: midnight) == empty)
        builder.update([long])
        try builder.replace(range: range, with: [])
        #expect(builder.day(containing: midnight) == empty)
    }

    @Test func pauseCutoffAndPromptMinuteSurviveCacheReads() throws {
        let range = midnight..<midnight.addingTimeInterval(86_400)
        let records = try [
            event("ask", .ownerTurn, 0),
            event("lock", .gap, 0, until: 2, source: "capture", detail: "Locked, asleep or paused"),
            event("work", .toolCall, 5),
            event("other", .ownerTurn, 12)
        ]
        var builder = StretchBuilder(timeZone: .gmt, pauseMinutes: 6)
        try builder.replace(range: range, with: records)
        let full = builder.day(containing: midnight)
        #expect(full.summary.estimatedOwnerWallClockMinutes == 6)
        #expect(full.gaps.map { $0.extent.lowerBound.timeIntervalSince1970 } == [360, 780])
        let cutoff = midnight.addingTimeInterval(12 * 60 + 1)
        let partial = builder.day(containing: midnight, asOf: cutoff)
        #expect(partial.summary.estimatedOwnerWallClockMinutes == 2)
        #expect(partial.loadedExtent?.upperBound == cutoff)
        #expect(builder.day(containing: midnight) == full)
    }
}

extension StretchBuilderTests {
    @Test func explicitInvalidationReappliesPromptSettingsWithoutAStoreWrite() async throws {
        let box = try Sandbox()
        let store = try box.store()
        let prompt = try event("ask", .ownerTurn, 1)
        try store.ingest([prompt, event("call", .toolCall, 7)])
        let origin = OSAllocatedUnfairLock(initialState: StretchBuilder.PromptOrigin.owner)
        let cache = TimelineCache(store: store, timeZone: .gmt, ownerWindowMinutes: 2, pauseMinutes: 6) { _ in
            origin.withLock { $0 }
        }
        let full = try await cache.day(containing: midnight)
        #expect(full.summary.estimatedOwnerWallClockMinutes == 2)
        #expect(full.gaps.count == 2)
        origin.withLock { $0 = .parentAgent }
        let next = midnight.addingTimeInterval(86_400)
        await cache.invalidate(next..<next)
        let untouched = try await cache.day(containing: midnight)
        #expect(untouched == full)
        await cache.invalidate(prompt.start..<prompt.end)
        let excluded = try await cache.day(containing: midnight)
        #expect(excluded.summary.excludedPrompts == 1)
        origin.withLock { $0 = .app }
        await cache.invalidate(midnight..<next)
        let app = try await cache.day(containing: midnight)
        #expect(app.summary.ownerMinutesByOrigin == [.app: 2])
        origin.withLock { $0 = .owner }
        await cache.invalidate()
        let refreshed = try await cache.day(containing: midnight)
        #expect(refreshed == full)
        // A partial read must neither reuse nor overwrite the completed day.
        let partial = try await cache.day(containing: midnight, asOf: prompt.start)
        #expect(partial.summary.ownerTurns == 0)
        let complete = try await cache.day(containing: midnight)
        #expect(complete == full)
        await cache.invalidate()
        _ = try await cache.day(containing: midnight, asOf: prompt.start)
        let afterPartial = try await cache.day(containing: midnight)
        #expect(afterPartial == full)
    }

    @Test func changedTimeZoneRejectsSnapshotAndLeavesMomentsQueryable() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        var builder = StretchBuilder(timeZone: zone)
        let start = builder.calendar.startOfDay(for: midnight)
        let end = start.addingTimeInterval(86_400)
        try builder.replace(range: start..<end, with: [event("one", .ownerTurn, 0)])
        let day = builder.day(containing: start)
        #expect(throws: StretchBuilder.SnapshotError.expectedLocalMidnights) {
            try builder.replace(range: midnight..<end, with: [])
        }
        #expect(throws: StretchBuilder.SnapshotError.expectedLocalMidnights) {
            try builder.replace(range: start..<midnight, with: [])
        }
        #expect(builder.day(containing: start) == day)
        let moment = try #require(day.stretches.first)
        #expect(moment.intersects(midnight..<midnight.addingTimeInterval(1)))
        #expect(moment.intersects(midnight..<midnight))
        #expect(!moment.intersects(start..<midnight))
        #expect(day.gaps.map(\.estimatedOwnerMinutes) == [0, 4])
        #expect(day.gaps.first?.reason == "No session activity")
        #expect(day.gaps.last?.reason.contains("estimated owner") == true)
    }

    @Test func timelineReadsBothSidesOfLookbackExactlyOnce() throws {
        let box = try Sandbox()
        let store = try box.store()
        try store.ingest([
            record("ends-at-start", at: -30_000_000, until: 0),
            record("old", at: -21_600_001, until: 1),
            record("boundary", at: -21_600_000, until: 2),
            record("prior", at: -1, until: 3),
            record("moment", at: 0),
            record("later", at: 60_000)
        ])
        let range = midnight..<midnight.addingTimeInterval(60)
        let found = try store.timelineRecords(in: range)
        #expect(found.map(\.sourceReference).sorted() == ["boundary", "moment", "old", "prior"])
        #expect(try store.timelineRecords(in: midnight..<midnight).isEmpty)
    }

    @Test func simultaneousPromptsAndCutoffUseExactEvidence() throws {
        let first = try event("first", .ownerTurn, 9, project: "a")
        let second = try event("second", .ownerTurn, 9, project: "b")
        let winner = first.id > second.id ? "a" : "b"
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: midnight..<midnight.addingTimeInterval(86_400), with: [second, first])
        let partial = builder.day(containing: midnight, asOf: first.start.addingTimeInterval(1))
        #expect(partial.summary.estimatedOwnerWallClockMinutes == 1)
        #expect(partial.slices.first?.projects[winner]?.estimatedOwnerMinutes == 1)
        let full = builder.day(containing: midnight)
        #expect(full.summary.estimatedOwnerWallClockMinutes == 5)
        #expect(full.lastActivity[winner]?.lastOwnerPrompt == first.start)
    }
}
