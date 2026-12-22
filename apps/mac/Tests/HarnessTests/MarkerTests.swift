import Foundation
@testable import RunirHarness
import RunirSources
import CSQLite
import Testing
import TestSupport

@Suite(.limited) struct MarkerTests {
    private let secret = MarkerName("out:secret")!
    private let markers = Markers(seed: "1")

    @Test func markersAreLettersOfOneLengthAndAllDifferent() {
        let values = ["in:a", "out:a", "meta:a", "in:b"].flatMap { name in ["1", "2"].map { Markers.value(MarkerName(name)!, seed: $0) } }
        #expect(Set(values).count == 8)
        #expect(values.allSatisfy { $0.wholeMatch(of: /[b-z]{16}/) != nil && !$0.contains(/[aeiou]/) })
        #expect(["in", "in:", "on:a", "in:A", "in:a b", "in:a:b"].allSatisfy { MarkerName($0) == nil })
    }

    @Test func aFileCanEndInsideAMarker() throws {
        let template = try Template(Data("a {{in:x}} b {{out:secret}} c".utf8))
        let whole = String(decoding: template.filled(markers), as: UTF8.self)
        #expect(whole == "a \(markers.value(MarkerName("in:x")!)) b \(markers.value(secret)) c")
        let cut = try #require(template.middle(of: secret))
        #expect(whole.prefix(cut).hasSuffix(markers.value(secret).prefix(8)))
        #expect(throws: CorpusError.self) { try Template(Data("{{secret}}".utf8)) }
    }

    /// Either half, in each way of writing it.
    @Test func halfAMarkerIsFoundHoweverItIsWritten() {
        let value = markers.value(secret), needles = Needle.all(for: value)
        func isFound(_ bytes: Data) -> Bool { needles.contains(where: Haystack(Data("left ".utf8) + bytes + Data(" right".utf8)).contains) }
        for half in [String(value.prefix(8)), String(value.suffix(8))] {
            #expect(isFound(Data(half.utf8)))
            #expect(isFound(Data(half.uppercased().utf8)))
            #expect(isFound(half.data(using: .utf16LittleEndian)!) && isFound(half.data(using: .utf16BigEndian)!))
            #expect(isFound(Data(String(half.reversed()).utf8)))
            #expect(isFound(Data(half.utf8.map { String(format: "%02X", $0) }.joined().utf8)))
            for lead in ["", "a", "ab", "abc"] { #expect(isFound(Data((lead + half + "xyz").utf8).base64EncodedData())) }
        }
        #expect(!isFound(Data(value.dropFirst(4).prefix(7).utf8)))
        #expect(!isFound(Data(markers.value(MarkerName("out:other")!).utf8)))
    }

    /// The scan asks the database for its tables, so a new one is looked at too.
    @Test func theScanLooksInEveryTableFileAndName() throws {
        let lab = try Lab(), store = try lab.store("scanned"), value = markers.value(secret)
        #expect(try MarkerScan(store, for: [secret], markers).places.isEmpty)

        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        #expect(sqlite3_open(store.file.path, &database) == SQLITE_OK)
        #expect(sqlite3_exec(database, "CREATE TABLE added_later(a, b); INSERT INTO added_later VALUES(1, x'\(value.suffix(8).utf8.map { String(format: "%02x", $0) }.joined())')", nil, nil, nil) == SQLITE_OK)
        try Data().write(to: store.file.deletingLastPathComponent().appendingPathComponent("\(value).tmp"))
        #expect(try MarkerScan(store, for: [secret], markers).places == [secret: ["added_later.b", "file activity.sqlite-wal", "name of a file"]])
    }

    /// The index leaves out what a word shares with the one before it, so the
    /// beginning of a marker may not be in the file although the word is.
    @Test func aWordTheIndexShortenedIsFound() throws {
        let lab = try Lab(), store = try lab.store("shortened"), value = markers.value(secret)
        for (index, text) in [String(value.prefix(5)), value].enumerated() {
            try store.ingest([ActivityRecord(source: "words", sourceReference: "\(index)", kind: .ownerTurn, startMs: 1, text: text)])
        }
        let places = try #require(try MarkerScan(store, for: [secret], markers).places[secret])
        #expect(places.contains("records_fts_data.block") && places.contains("search") && places.contains("record text"))
    }

    /// Nothing the scan does disturbs the store it looks at.
    @Test func aScannedStoreGoesOn() throws {
        let lab = try Lab(), store = try lab.store("scanned")
        for index in 0..<3 {
            try store.ingest([ActivityRecord(source: "words", sourceReference: "\(index)", kind: .ownerTurn, startMs: 1, text: "pears")])
            _ = try MarkerScan(store, for: [secret], markers)
        }
        #expect(try store.search("pears").count == 3)
        #expect(try store.forget(.source("words")).erased)
    }
}
