import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// A slow oracle: ask which records touch each clock minute, independently
/// of how the builder splits intervals, assigns windows and combines slices.
@Suite(.limited) struct StretchReferenceTests {
    @Test func seededDaysMatchMinuteByMinute() throws {
        var seed: UInt64 = 0xC0FFEE
        func pick(_ limit: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int(seed >> 32) % limit
        }
        let midnight = Date(timeIntervalSince1970: 0)
        let kinds: [ActivityKind] = [.agentTurn, .ownerTurn, .toolCall, .subagentWork, .screenText, .ownerTurn]
        let names = ["a", "b", "other", "unattributed"]
        for trial in 0..<48 {
            let base = pick(1300)
            let records = try (0..<40).map { i -> ActivityRecord in
                let kind = kinds[pick(kinds.count)]
                let start = Int64((base + pick(90)) * 60_000 + pick(60_000))
                let duration = kind == .ownerTurn || pick(2) == 0 ? 0 : pick(360_000)
                let name = names[pick(names.count)]
                var record = try ActivityRecord(
                    source: kind == .screenText ? "capture" : "test", sourceReference: String(i),
                    kind: kind, startMs: start, endMs: start + Int64(duration),
                    startedFrom: ["typed", "subagent", "sdk-cli", nil][pick(4)])
                if name != "unattributed" { record.project = .init(projectID: name, confidence: 1) }
                return record
            }
            var builder = StretchBuilder(timeZone: .gmt) { $0.startedFrom == "typed" ? .owner : .inferred(from: $0) }
            var incremental = builder
            builder.update(records)
            let day = builder.day(containing: midnight)
            incremental.update(Array(records.suffix(20)))
            _ = incremental.day(containing: midnight)
            incremental.update(Array(records.prefix(20)))
            try #require(incremental.day(containing: midnight) == day)
            var owner = 0, uncertain = 0, agent = 0, parallel = 0, active = 0, capture = 0, separate = 0
            var owners = [String: Set<Int>](), agents = [String: Set<Int>]()
            for minute in base..<(base + 100) {
                let lo = Int64(minute * 60_000), hi = lo + 60_000
                let touched = records.filter { $0.startMs < hi && max($0.startMs + 1, $0.endMs) > lo }
                if !touched.isEmpty { active += 1 }
                let screens = touched.filter { $0.kind == .screenText }
                if !screens.isEmpty { capture += 1 }
                if screens.contains(where: { $0.project == nil }) { separate += 1 }
                let work = Set(touched.filter { $0.kind != .screenText && $0.kind != .ownerTurn }
                    .map { $0.project?.projectID ?? "unattributed" })
                if !work.isEmpty { agent += 1 }
                if work.count > 1 { parallel += 1 }
                for key in work { agents[key, default: []].insert(minute) }
                let prompts = records.filter {
                    $0.kind == .ownerTurn && $0.startedFrom != "subagent" && $0.startMs < hi && $0.startMs >= lo - 240_000
                }
                if let latest = prompts.max(by: { ($0.startMs, $0.id) < ($1.startMs, $1.id) }) {
                    owners[latest.project?.projectID ?? "unattributed", default: []].insert(minute)
                    owner += 1
                    if latest.startedFrom != "typed" { uncertain += 1 }
                }
            }
            let s = day.summary
            let actual: [Int] = [s.estimatedOwnerProjectMinutes, s.estimatedOwnerWallClockMinutes, s.uncertainOwnerProjectMinutes,
                          s.agentWallClockMinutes, s.parallelAgentMinutes, s.activeWallClockMinutes,
                          s.presenceMinutes, s.unattributedCaptureMinutes]
            try #require(actual == [owner, owner, uncertain, agent, parallel, active, capture, separate], "trial \(trial)")
            for (width, slices) in [(5, day.slices), (15, day.drawingSlices)] {
                for name in names {
                    let expectedOwner = owners[name] ?? [], expectedAgent = agents[name] ?? []
                    var sums = (0, 0)
                    for slice in slices {
                        let lo = Int(slice.extent.lowerBound.timeIntervalSince1970 / 60)
                        let range = lo..<(lo + width)
                        let a = slice.projects[name]
                        let minutes = (a?.estimatedOwnerMinutes ?? 0, a?.agentMinutes ?? 0)
                        try #require(minutes.0 == expectedOwner.intersection(range).count)
                        try #require(minutes.1 == expectedAgent.intersection(range).count)
                        sums.0 += minutes.0
                        sums.1 += minutes.1
                    }
                    try #require(sums.0 == expectedOwner.count && sums.1 == expectedAgent.count)
                }
            }
        }
    }
}
