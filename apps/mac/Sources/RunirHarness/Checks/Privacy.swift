import Foundation
import RunirSources

// What may be stored, what search may find, and what Forget must leave behind: nothing.

extension Check {
    /// No excluded marker anywhere, and no metadata in search, after any step.
    static let excludedNowhere = Check("excluded-nowhere") { subject, scenario, lab in
        var found: [MarkerName: [String]] = [:]
        let store = try lab.store("excluded")
        try lab.play(scenario, subject, store) { step, _ in
            for (name, places) in try MarkerScan(store, for: scenario.markers.filter { $0.kind != .included }, lab.markers).places {
                let wrong = name.kind == .excluded ? places : places.filter { $0 == "search" }
                if !wrong.isEmpty { found[name, default: []].append("after step \(step) in \(wrong.joined(separator: ", "))") }
            }
        }
        var outcome = Outcome()
        for (name, places) in found.sorted(by: { $0.key < $1.key }) {
            outcome.fail("\(name)", expected: name.kind == .excluded ? "nowhere" : "not found by search", found: places.joined(separator: "; "))
        }
        return outcome
    }

    /// Search finds each included marker, in the records that hold it. Without
    /// this, an empty store would pass the check above.
    static let includedFound = Check("included-found") { subject, scenario, lab in
        var outcome = Outcome()
        let names = scenario.markers(.included)
        guard !names.isEmpty else { throw CorpusError("\(scenario) has no included marker") }
        let store = try lab.store("included")
        try lab.play(scenario, subject, store)
        let records = try store.records()
        for name in names {
            let value = lab.markers.value(name)
            let hits = try store.search(value).map(\.sourceReference).sorted()
            let holders = records.filter { $0.searchable.contains(value) }.map(\.sourceReference).sorted()
            if hits.isEmpty {
                outcome.fail("\(name)", expected: "found by search", found: "nothing")
            } else if hits != holders {
                outcome.fail("\(name)", expected: "\(holders.count) records, each once", found: "\(hits.count)")
            }
        }
        return outcome
    }

    /// Forgotten by source, time or project, in whole or in part: gone from search
    /// and every file, not back after another ingest, whatever was done to the
    /// files, and nothing else gone with it.
    static let forgottenEverywhere = Check("forgotten-everywhere") { subject, scenario, lab in
        var outcome = Outcome()
        let changes = try Change.all(subject, scenario, lab)
        let bystanderMarker = MarkerName("in:bystander")!

        for way in ["by source", "by time", "by project"] {
            let lab = try lab.another()
            try lab.lay(subject, scenario.files(lab.markers))
            let store = try lab.freshStore("forgotten", subject)
            let own = try store.records()
            guard let first = own.first, let last = own.map(\.endMs).max() else {
                outcome.fail(way, expected: "records to forget", found: "none")
                continue
            }
            let bystander = try ActivityRecord(
                source: "bystander", sourceReference: "b1", kind: .ownerTurn, startMs: last + 86_400_000, text: lab.markers.value(bystanderMarker))
            try store.ingest([bystander])

            let scope: ForgetScope
            switch way {
            case "by source": scope = .source(subject.source)
            case "by time": scope = .timeMs(first.startMs..<(last + 1))
            default:
                try store.save(Project(id: "orchard", name: "Orchard"))
                try store.attribute(ProjectAttribution(projectID: "orchard", confidence: 1), toRecordIDs: own.map(\.id))
                scope = .project("orchard")
            }
            let result = try store.forget(scope)
            if result.removed != own.count || !result.erased {
                outcome.fail("\(way), result", expected: "\(own.count) removed and erased", found: "\(result.removed) removed, erasure \(result.erasure)")
            }
            for (name, places) in try MarkerScan(store, for: scenario.markers, lab.markers).places.sorted(by: { $0.key < $1.key }) {
                // A place it may stay in is also in the file.
                let mayStay = name.kind == .metadata && !lab.stays.isDisjoint(with: places)
                let left = mayStay ? places.filter { !lab.stays.contains($0) && !$0.hasPrefix("file ") } : places
                if !left.isEmpty { outcome.fail("\(way), \(name)", expected: "gone", found: left.joined(separator: ", ")) }
            }

            /// Nothing may come back, so one store serves all the changes.
            func readAgain(_ after: String) throws {
                try store.ingest(from: subject.adapter(lab.workspace.source))
                let returned = try store.count(matching: ActivityFilter(sources: [subject.source]))
                if returned > 0 { outcome.fail("\(way), read again \(after)", expected: "nothing back", found: "\(returned) records") }
                try store.forget(.source(subject.source))
            }
            try readAgain("as it was")
            // A path can spell the folder and the session, so it has to go as well.
            let left = try StoreFiles(of: store).places(ofAny: Array(scenario.inputs.keys))
            if !left.isEmpty { outcome.fail("\(way), a file's path read again", expected: "gone", found: left.joined(separator: ", ")) }
            for change in changes {
                try change.make(lab)
                try readAgain("after \(change.name)")
                try FileManager.default.removeItem(at: lab.workspace.source)
                try FileManager.default.createDirectory(at: lab.workspace.source, withIntermediateDirectories: false)
                try lab.lay(subject, scenario.files(lab.markers))
            }
            if let places = try MarkerScan(store, for: scenario.markers(.included), lab.markers).places.first {
                outcome.fail("\(way), \(places.key) at the end", expected: "gone", found: places.value.joined(separator: ", "))
            }
            if try store.search(lab.markers.value(bystanderMarker)) != [bystander] {
                outcome.fail("\(way), another source", expected: "left alone", found: "changed or gone")
            }
        }
        try forgetOneMoment(subject, scenario, lab.another(), &outcome)
        return outcome
    }

    /// Part of a file is forgotten, and the rest of it goes on.
    private static func forgetOneMoment(_ subject: Subject, _ scenario: Scenario, _ lab: Lab, _ outcome: inout Outcome) throws {
        try lab.lay(subject, scenario.files(lab.markers))
        let store = try lab.freshStore("moment", subject)
        let names = scenario.markers(.included)
        func held(_ records: [ActivityRecord]) -> Set<MarkerName> {
            Set(names.filter { name in records.contains { $0.searchable.contains(lab.markers.value(name)) } })
        }
        let all = try store.records(), candidates = all.filter { !held([$0]).isEmpty }
        guard let chosen = candidates.dropFirst(candidates.count / 2).first else { return }
        let moment = chosen.startMs..<(chosen.startMs + 1)
        let gone = try store.records(matching: ActivityFilter(timeMs: moment)), kept = all.filter { !gone.contains($0) }
        try store.forget(.timeMs(moment))
        func look(_ when: String) throws {
            if let difference = try difference(expected: kept, found: store.records()) {
                outcome.fail("one moment, \(when)", expected: "the records before and after it", found: difference)
            }
            let places = try MarkerScan(store, for: Array(held(gone).subtracting(held(kept))), lab.markers).places
            if let (name, where_) = places.min(by: { $0.key < $1.key }) {
                outcome.fail("one moment, \(name) \(when)", expected: "gone", found: where_.joined(separator: ", "))
            }
        }
        try look("at once")
        try store.ingest(from: subject.adapter(lab.workspace.source))
        try look("after another ingest")
        try store.resetCursors(of: subject.source)
        try store.ingest(from: subject.adapter(lab.workspace.source))
        try look("after a cursor reset")
    }

    /// Corpora that differ only in their markers leave the same store after
    /// Forget. Finds hashes and other traces that no scan for words can. Where
    /// metadata may stay, it is the same in both.
    static let twinForgotten = Check("twin-forgotten") { subject, scenario, lab in
        let changing: Set<MarkerName.Kind> = lab.stays.isEmpty ? [.included, .excluded, .metadata] : [.included, .excluded]
        return try Twins.compare(subject, scenario, lab, changing: changing) { store in
            try store.forget(.source(subject.source))
        }
    }

    /// Corpora that differ only in excluded text give the same records, index
    /// and labels. Cursors may depend on it as long as the records are there.
    static let twinExcluded = Check("twin-excluded") { subject, scenario, lab in
        try Twins.compare(subject, scenario, lab, changing: [.excluded], leavingOut: ["cursors"]) { _ in }
    }
}

/// The same files are read into three new stores: text X, text Y, then text X
/// again. What differs between the two X is noise, such as a time. What differs
/// in Y only depends on the text. Y is in the middle so that a clock or counter
/// that stood still between the two X did so for Y as well.
enum Twins {
    static func compare(
        _ subject: Subject, _ scenario: Scenario, _ lab: Lab, changing: Set<MarkerName.Kind>, leavingOut: Set<String> = [],
        then finish: (ActivityStore) throws -> Void
    ) throws -> Outcome {
        var outcome = Outcome()
        // In place, so that paths and inodes are the same each time.
        try lab.lay(subject, scenario.files(lab.markers))
        let runs = try [lab.markers, Markers(seed: lab.seed, changing: changing), lab.markers].enumerated().map { index, markers in
            try lab.lay(subject, .rewriteInPlace, scenario.files(markers))
            let store = try lab.freshStore("twin \(index)", subject)
            try finish(store)
            let files = try StoreFiles(of: store)
            return (tables: try files.tables(), main: files.files.first { $0.name == "activity.sqlite" }?.bytes ?? Data())
        }

        // What each run has in the places that are not judged.
        var noise: [[String]] = [[], [], []]
        for (x, (y, again)) in zip(runs[0].tables, zip(runs[1].tables, runs[2].tables)) where !leavingOut.contains(x.name) {
            guard x.rows.count == again.rows.count, again.rows.count == y.rows.count else {
                outcome.fail(x.name, expected: "as many rows in both", found: "\(x.rows.count), \(y.rows.count) and \(again.rows.count)")
                continue
            }
            for (index, column) in x.columns.enumerated() {
                var differs = 0
                for row in x.rows.indices {
                    let cells = [x.rows[row][index], y.rows[row][index], again.rows[row][index]]
                    let (same, isNoise) = judge(cells[0], cells[2], cells[1])
                    if !same { differs += 1 }
                    if isNoise {
                        for run in cells.indices { noise[run].append(cells[run] ?? "") }
                        outcome.trace.append("\(x.name).\(column): a part that differs without a reason is not judged")
                    }
                }
                if differs > 0 {
                    outcome.fail("\(x.name).\(column)", expected: "the same whatever the text was", found: "depends on it in \(differs) of \(x.rows.count) rows")
                }
            }
        }
        // What the tables do not show: pages nobody uses any more.
        if leavingOut.isEmpty, outcome.problems.isEmpty {
            let main = zip(runs, noise).map { blanked($0.main, $1) }
            let (x, y, again) = (main[0], main[1], main[2])
            if x != again {
                outcome.trace.append("file activity.sqlite: differs without a reason and is not judged")
            } else if x.count != y.count {
                outcome.fail("file activity.sqlite", expected: "the same size whatever the text was", found: "another")
            } else if x != y {
                outcome.fail("file activity.sqlite", expected: "the same bytes whatever the text was", found: "\(zip(x, y).count { $0 != $1 }) bytes depend on it")
            }
        }
        return outcome
    }

    /// Judged word by word, so a time in a field does not hide a hash next to it,
    /// and in any order, as JSON may be written in another one each time. A word
    /// that is in both X but not in Y depends on the text.
    static func judge(_ x: String?, _ again: String?, _ y: String?) -> (same: Bool, isNoise: Bool) {
        if x == again, x == y { return (true, false) }
        let (a, b, c) = (words(x), words(again), words(y))
        if x == again { return (a == c && !a.isEmpty, a == c && !a.isEmpty) }
        return (a.allSatisfy { word, count in min(count, b[word] ?? 0) <= c[word] ?? 0 }, true)
    }

    /// How often each word occurs. A UUID is one word: parts of it are short
    /// enough to be the same twice by chance.
    private static func words(_ text: String?) -> [Substring: Int] {
        var count: [Substring: Int] = [:]
        for part in (text ?? "").split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }) {
            let isUUID = part.utf8.count == 36 && UUID(uuidString: String(part)) != nil
            for word in isUUID ? [part] : part.split(separator: "-") { count[word, default: 0] += 1 }
        }
        return count
    }

    /// A file without the given values, at the same size.
    private static func blanked(_ file: Data, _ values: [String]) -> Data {
        var file = file
        for value in values where !value.isEmpty {
            var rest = file.startIndex..<file.endIndex
            while let found = file.range(of: Data(value.utf8), in: rest) {
                file.replaceSubrange(found, with: Data(repeating: 0, count: found.count))
                rest = found.upperBound..<file.endIndex
            }
        }
        return file
    }
}
