import CoreGraphics
import Foundation
import Testing
import TestSupport
@testable import RunirSources
@testable import RunirCompanion

/// Development only. A closed snapshot must never open a writing connection.
private struct DevelopmentTimeline {
    let directory: URL
    func timeline(in range: Range<Date>) async throws -> TimelineData {
        let path = directory.appendingPathComponent("activity.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return TimelineData() }
        let now = Date.now
        let snapshot = try ActivityStore.timelineSnapshot(directory: directory, time: range)
        var builder = StretchBuilder()
        try builder.replace(range: range, with: snapshot.records)
        var days: [TimelineDay] = []
        var date = range.lowerBound
        while date < range.upperBound {
            let day = builder.day(containing: date, asOf: now)
            days.append(day)
            date = day.extent.upperBound
        }
        return TimelineData(days: days, names: snapshot.names)
    }
}

@Suite(.limited) struct TimelineTests {
    private let start = Date(timeIntervalSince1970: 0)

    private func event(_ project: String, _ minute: Int, _ kind: ActivityKind) throws -> ActivityRecord {
        var record = try ActivityRecord(source: "test", sourceReference: "\(project)-\(minute)", sessionID: "one",
                                        kind: kind, startMs: Int64(minute) * 60_000)
        record.project = ProjectAttribution(projectID: project, confidence: project == "a" ? 1 : 0.5)
        return record
    }

    private func sample() throws -> TimelineData {
        let records = try [event("b", 0, .ownerTurn), event("a", 2, .ownerTurn), event("a", 5, .agentTurn),
                           event("b", 5, .agentTurn),
                           event("b", 15, .agentTurn), event("a", 60, .ownerTurn)]
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: start..<start.addingTimeInterval(86400), with: records)
        return TimelineData(days: [builder.day(containing: start)])
    }

    @Test @MainActor func projectColoursSurviveRankChangesAndReopeningTheStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = Calendar.current.startOfDay(for: start)
        let second = Calendar.current.date(byAdding: .day, value: 1, to: first)!
        let end = Calendar.current.date(byAdding: .day, value: 7, to: first)!
        let ids = ["z", "a", "b", "c", "d", "e", "other"]
        let old: TimelineData
        do {
            let store = try ActivityStore(directory: dir)
            let live = StoreTimeline(store: store)
            for (i, id) in ids.enumerated() {
                let folder = "/invented/" + id
                let record = try ActivityRecord(source: "test", sourceReference: id, kind: .agentTurn,
                                                startMs: second.milliseconds, workingFolder: folder)
                _ = try store.ingest([record])
                if i == 0 {
                    let early = try ActivityRecord(source: "test", sourceReference: "early", kind: .agentTurn,
                                                   startMs: first.milliseconds, workingFolder: folder)
                    _ = try store.ingest([early])
                }
                try store.assignProject(Project(id: id, name: id), toWorkingFolder: folder)
            }
            old = try await live.timeline(in: first..<second)
        }
        let reopened = StoreTimeline(store: try ActivityStore(directory: dir))
        let day = try await reopened.timeline(in: second..<Calendar.current.date(byAdding: .day, value: 1, to: second)!)
        let week = try await reopened.timeline(in: first..<end)
        #expect(old.color("z") == day.color("z"))
        #expect(day.color("other") == Theme.Strand.other.color)
        #expect(Set(ids.map(day.color)).count == ids.count)
        #expect(ids.map(day.color) == ids.map(week.color))
    }

    @Test @MainActor func correctionAppliesOnlyToTheChosenRecordedFolderAndRefreshesTheTimeline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ActivityStore(directory: dir)
        let folder = dir.appendingPathComponent("work").path
        let child = folder + "/child"
        let parentEvent = try ActivityRecord(source: "test", sourceReference: "one", kind: .ownerTurn,
                                             startMs: 0, workingFolder: folder)
        let childEvent = try ActivityRecord(source: "test", sourceReference: "two", kind: .agentTurn,
                                            startMs: 60_000, workingFolder: child)
        _ = try store.ingest([parentEvent, childEvent])
        try store.save(Project(id: "correct", name: "Correct"))
        let live = StoreTimeline(store: store)
        let first = Calendar.current.startOfDay(for: start)
        let range = first..<Calendar.current.date(byAdding: .day, value: 1, to: first)!
        let data = try await live.timeline(in: range)
        let stretch = try #require(data.days.first?.stretches.first)
        let choices = try await live.correctionChoices(for: stretch)
        #expect(choices.folders == [folder, child])
        #expect(choices.projects.map(\.id) == ["correct"])
        let revision = live.revision
        try await live.correct(stretch, folder: folder, projectID: "correct")
        #expect(live.revision > revision)
        let changed = try await live.timeline(in: range)
        #expect(changed.days.first?.stretches.map(\.projectID) == ["correct", "unattributed"])
        #expect(try store.record(id: parentEvent.id)?.project?.rule == .owner)
        #expect(try store.record(id: childEvent.id)?.project == nil)
        await #expect(throws: ActivityStoreError.self) {
            try await live.correct(stretch, folder: folder, projectID: "correct")
        }
    }

    @Test func cubicAreasAreExactAndSilenceHasNoWidth() {
        for left in [0.0, 1, 15, 30] {
            for value in 0...30 {
                for right in [0.0, 1, 15, 30] {
                    let y = TimelineGeometry.Envelope(left, Double(value), right).y
                    #expect(y.allSatisfy { $0 >= 0 })
                    #expect(abs((y.reduce(0, +) + y[3]) / 8 - Double(value)) < 0.000001)
                    #expect(y[6] == TimelineGeometry.Envelope(Double(value), right, 0).y[0])
                }
            }
        }
    }

    @Test func stackHitIsolationAndAgentOnlyQuarter() throws {
        let data = try sample()
        let river = TimelineGeometry.make(data, lanes: false, measure: .owner)[0]
        let lanes = TimelineGeometry.make(data, lanes: true, measure: .agent)[0]
        #expect(river.bands.prefix(2).map(\.project) == data.projects)
        #expect(lanes.bands.map(\.project) == river.bands.map(\.project))
        #expect(river.bands[0].bottom == river.bands[1].top)
        #expect(!river.bands[0].faint && river.bands[1].faint)
        #expect(river.bands[2].top == river.bands[2].bottom && river.bands[2].agent)
        let quiet = try #require(river.strands["b"]?.faint)
        #expect(quiet.thread.boundingBoxOfPath.maxX == 10)
        #expect(quiet.agentDots.boundingBoxOfPath.midX == 15)
        #expect(lanes.strands["b"]?.faint.thread.isEmpty == false)
        #expect(lanes.bands[2].top != lanes.bands[2].bottom)
        #expect(river.strands["a"]?.tick != nil)
        for band in river.bands.prefix(2) {
            let bounds = band.bounds(at: 5)
            let hit = river.hit(CGPoint(x: 5, y: (bounds.lowerBound + bounds.upperBound) / 2))
            #expect(hit.project == band.project)
            #expect(hit.time == start.addingTimeInterval(300))
            #expect(data.projects.filter { TimelineGeometry.isVisible($0, isolated: hit.project) } == [band.project])
        }
        #expect(river.hit(CGPoint(x: 25, y: 160)).project == nil)
        #expect(river.gaps.first?.rect.minX == 960 * 6.0 / 1440)
        #expect(river.gaps.first?.rect.maxX == 10)
        #expect(river.gaps.first?.gap.estimatedOwnerMinutes == 1)
        #expect(river.gaps.first?.gap.label == "No session events · Includes estimated owner time")
        #expect(river.moved(start, by: -1) == start)
        #expect(river.moved(start, by: 1) == start.addingTimeInterval(300))
        #expect(river.moved(start, by: 288) == start.addingTimeInterval(86100))
    }

    @Test func noStrandCrossesAnIdleRun() throws {
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: start..<start.addingTimeInterval(2 * 86400), with: [
            event("a", 0, .ownerTurn), event("a", 1, .agentTurn),
            event("a", 15, .screenText), event("b", 30, .ownerTurn),
            event("a", 60, .ownerTurn), event("a", 61, .agentTurn)
        ])
        let day = builder.day(containing: start)
        let next = builder.day(containing: day.extent.upperBound)
        let single = TimelineData(days: [day])
        let multi = TimelineData(days: [day, next])
        for measure in TimelineMeasure.allCases {
            for (data, lanes) in [(single, false), (single, true), (multi, false)] {
                let chart = TimelineGeometry.make(data, lanes: lanes, measure: measure)[0]
                let strand = try #require(chart.strands["a"])
                let bands = chart.bands.filter { $0.project == "a" }
                #expect(bands.map(\.x) == [0..<10, 40..<50])
                #expect(bands.allSatisfy { $0.top.first == $0.bottom.first && $0.top.last == $0.bottom.last })
                #expect((strand.tick?.x ?? 0) >= 40)
                #expect(strand.solid.agentDots.isEmpty)
                #expect(strand.solid.glows.allSatisfy { $0.x <= 10 || $0.x >= 40 })
                for x in 11..<40 {
                    #expect(!strand.active.contains(CGPoint(x: Double(x), y: chart.height / 2)))
                }
                for path in [strand.solid.fine, strand.solid.bright, strand.solid.thread, strand.solid.capture] {
                    var previous = 0.0
                    var crossed = false
                    path.applyWithBlock { element in
                        let e = element.pointee
                        let end = e.points[e.type == .addCurveToPoint ? 2 : 0].x
                        if e.type != .moveToPoint && min(previous, end) < 40 && max(previous, end) > 10 {
                            crossed = true
                        }
                        previous = end
                    }
                    #expect(!crossed)
                }
            }
        }
    }

    @Test func listAndTotalsUseTheOriginalStretches() throws {
        let data = try sample()
        let day = data.days[0]
        let rows = TimelineRow.rows(for: day)
        #expect(rows.count == day.stretches.count)
        for stretch in day.stretches {
            #expect(rows.contains { $0.project == stretch.projectID && $0.extent == stretch.extent && $0.detail == stretch.activity.details })
        }
        // The second prompt takes over after two minutes. Parallel agents
        // touch two distinct minutes across three project contributions.
        #expect(data.active == 5 && data.owner == 12)
        #expect(day.summary.estimatedOwnerProjectMinutes == data.owner)
        let header = try #require(data.summary.split(separator: "\n").first)
        #expect(header.contains("5 min with recorded events"))
        #expect(header.contains("12 estimated owner min including time after prompts"))
        #expect(data.summary.contains("2 minutes with agent activity"))
        #expect(data.parallel == 1 && data.agentProjectSum == 3)
        #expect(data.summary.contains("multiple projects for 1 min"))
        #expect(data.last("a")?.actor == "You")
        #expect(data.last("a")?.agent == start.addingTimeInterval(300))
        #expect(data.last("b")?.actor == "Agent")
        #expect(data.last("b")?.owner == start)
        let moment = try #require(rows.first { $0.project == "b" })
        #expect(moment.isMoment && moment.intersects(start..<start.addingTimeInterval(300)))
        #expect(!moment.intersects(start.addingTimeInterval(-300)..<start))
        #expect(moment.detail.contains("Uncertain project"))
    }

    @Test func captureStaysSeparateFromEffortAndGapsKeepTheirEvidence() throws {
        let records = try [
            ActivityRecord(source: "capture", sourceReference: "first", kind: .screenText, startMs: 0),
            ActivityRecord(source: "capture", sourceReference: "log", kind: .gap, detail: "Locked",
                           startMs: 120_000, endMs: 180_000)
        ]
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: start..<start.addingTimeInterval(86400), with: records)
        let cutoff = start.addingTimeInterval(225)
        let day = builder.day(containing: start, asOf: cutoff)
        let next = builder.day(containing: day.extent.upperBound)
        let data = TimelineData(days: [day, next])
        let charts = TimelineGeometry.make(data, lanes: false, measure: .both)
        #expect(charts.count == 2)
        #expect(charts[0].bands.isEmpty && charts[0].quiet.count == 1)
        #expect(charts[1].quiet.isEmpty && charts[1].gaps.isEmpty)
        #expect(charts[1].unloaded?.width == CGFloat(TimelineGeometry.width))
        #expect(charts[0].unloaded?.minX == charts[0].gaps.last?.rect.maxX)
        // A point after a partial five-minute cell must not snap back to loaded evidence.
        #expect(charts[0].hit(CGPoint(x: 3, y: 35)).time == cutoff)
        #expect(charts[0].moved(cutoff, by: 1) == start.addingTimeInterval(300))
        #expect(!data.summary.contains("overlap"))
        let gap = try #require(day.gaps.first)
        #expect(day.gaps.count == 1 && gap.extent == start..<cutoff)
        #expect(gap.segments == day.presence)
        #expect(gap.segments.map { $0.presence.label } == [
            "Presence unknown", "Locked · Capture gap", "Presence unknown"
        ])
        #expect(TimelineRow.rows(for: day).first?.detail.contains("1 capture min") == true)
        try builder.update([event("a", 1, "unsupported")])
        #expect(builder.day(containing: start, asOf: cutoff).gaps.first?.label == "Session activity unknown")
    }

    @Test @MainActor func developmentSnapshotOnlyReadsClosedSupportedStores() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = DevelopmentTimeline(directory: dir)
        let range = start..<start.addingTimeInterval(86400)
        #expect(try await provider.timeline(in: range).days.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        let midnight = Calendar.current.startOfDay(for: start)
        let end = Calendar.current.date(byAdding: .day, value: 2, to: midnight)!
        do {
            let store = try ActivityStore(directory: dir)
            let live = StoreTimeline(store: store)
            let empty = try await live.timeline(in: midnight..<end)
            #expect(empty.days.count == 2 && empty.projects.isEmpty)
            let record = try ActivityRecord(source: "test", sourceReference: "one", kind: .agentTurn, startMs: 0, text: "fixture")
            _ = try store.ingest([record])
            try store.save(Project(id: "a", name: "A"))
            try store.attribute(ProjectAttribution(projectID: "a", confidence: 1, rule: .git), toRecordIDs: [record.id])
            await live.invalidate()
            let refreshed = try await live.timeline(in: midnight..<end)
            #expect(refreshed.projects == ["a"] && refreshed.names["a"] == "A")
            #expect(refreshed.agent == 1 && live.revision == 1)
        }
        let file = dir.appendingPathComponent("activity.sqlite")
        let before = try Data(contentsOf: file)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let snapshot = try ActivityStore.timelineSnapshot(directory: dir, time: range)
        #expect(snapshot.names["a"] == "A")
        #expect(snapshot.records.first?.project?.projectID == "a")
        #expect(snapshot.records.first?.text == "")
        #expect(snapshot.records.first?.project?.rule == .git)
        let data = try await provider.timeline(in: midnight..<end)
        #expect(data.days.count == 2 && data.projects == ["a"])
        #expect(data.agent == 1 && data.owner == 0)
        #expect(data.summary.contains("1 minute with agent activity"))
        #expect(data.days.allSatisfy { $0.loadedExtent == $0.extent })
        #expect(try Data(contentsOf: file) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == files)
        let newer = StoreSchema.migrations.count + 1
        do {
            _ = try ActivityStore(directory: dir, migrations: StoreSchema.migrations + ["SELECT 1"])
        }
        #expect(throws: ActivityStoreError.newerSchema(found: newer, supported: newer - 1)) {
            try ActivityStore.timelineSnapshot(directory: dir, time: range)
        }
    }
}
