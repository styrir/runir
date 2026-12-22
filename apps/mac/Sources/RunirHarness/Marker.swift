import CryptoKit
import Foundation

/// A word planted in a corpus, written `{{in:owner-prompt}}`.
public struct MarkerName: Hashable, Sendable, Comparable, CustomStringConvertible {
    public enum Kind: String, Sendable {
        /// Search must find it.
        case included = "in"
        /// It must not be anywhere.
        case excluded = "out"
        /// It may be stored, but search must not find it.
        case metadata = "meta"
    }
    public let kind: Kind
    public let label: String

    /// `in:owner-prompt`, without the braces.
    public init?(_ text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let kind = Kind(rawValue: parts[0]),
              parts[1].wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil else { return nil }
        (self.kind, label) = (kind, parts[1])
    }

    public var description: String { "\(kind.rawValue):\(label)" }
    var braced: String { "{{\(self)}}" }
    public static func < (a: Self, b: Self) -> Bool { a.description < b.description }
}

/// What the markers of a corpus stand for in one run: 16 consonants each. All
/// are equally long, so runs with different seeds differ in nothing else.
/// Letters only, so JSON, addresses and the text index leave them as they are.
struct Markers: Sendable {
    let seed: String
    /// Kinds that get other letters than the seed alone gives.
    var changing: Set<MarkerName.Kind> = []

    func value(_ name: MarkerName) -> String { Self.value(name, seed: changing.contains(name.kind) ? seed + " twin" : seed) }

    static func value(_ name: MarkerName, seed: String) -> String {
        let letters = Array("bcdfghjklmnpqrstvwxz".utf8)
        return String(decoding: SHA256.hash(data: Data("\(seed)\0\(name)".utf8)).prefix(16).map { letters[Int($0) % letters.count] }, as: UTF8.self)
    }

    /// Either half is enough to find one. The text index stores a word without
    /// the letters it shares with the word before it, and a page can end inside one.
    static func halves(_ value: String) -> [String] { [String(value.prefix(8)), String(value.suffix(8))] }

    /// Values back to their names.
    func named(_ text: String, _ names: [MarkerName]) -> String {
        names.reduce(text) { $0.replacingOccurrences(of: value($1), with: $1.braced) }
    }
}

/// A corpus file with its markers still in braces.
struct Template: Sendable {
    enum Piece: Sendable {
        case bytes(Data)
        case marker(MarkerName)
    }
    let pieces: [Piece]

    init(_ data: Data) throws {
        var pieces: [Piece] = []
        var rest = data[...]
        while let open = rest.range(of: Data("{{".utf8)) {
            guard let close = rest[open.upperBound...].range(of: Data("}}".utf8)),
                  let name = MarkerName(String(decoding: rest[open.upperBound..<close.lowerBound], as: UTF8.self)) else {
                throw CorpusError("has {{ without a marker's name after it")
            }
            pieces += [.bytes(Data(rest[..<open.lowerBound])), .marker(name)]
            rest = rest[close.upperBound...]
        }
        self.pieces = pieces + [.bytes(Data(rest))]
    }

    var names: [MarkerName] { pieces.compactMap { if case .marker(let name) = $0 { name } else { nil } } }

    /// `changing` are markers, by their place among the markers of this file,
    /// that get a value of no other use.
    func filled(_ markers: Markers, changing: Set<Int> = []) -> Data {
        var result = Data(), index = 0
        for piece in pieces {
            switch piece {
            case .bytes(let bytes): result += bytes
            case .marker(let name):
                result += Data((changing.contains(index) ? Markers.value(name, seed: markers.seed + " changed") : markers.value(name)).utf8)
                index += 1
            }
        }
        return result
    }

    /// How many bytes of the filled file come before the middle of a marker.
    func middle(of name: MarkerName) -> Int? {
        var count = 0
        for piece in pieces {
            switch piece {
            case .bytes(let bytes): count += bytes.count
            case .marker(name): return count + 8
            case .marker: count += 16
            }
        }
        return nil
    }
}
