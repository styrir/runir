import Foundation
import CSQLite

/// One typed word. The text index keeps letters and digits only, so it finds
/// `c++` wherever there is a `c`. What it drops is checked in the text itself.
struct SearchTerm: Equatable {
    let typed: String
    /// For FTS5. See `ActivityStore.literalTerms`.
    let quoted: String
    /// The parts the index keeps.
    let tokens: [String]
    let hasSymbols: Bool
    let endsInSymbol: Bool

    private var letters: Int { tokens.reduce(0) { $0 + $1.unicodeScalars.count } }
    /// So little is left without the symbols that it says nothing by itself.
    var needsItsSymbols: Bool { hasSymbols && letters < 3 }
    /// One or two letters begin too many words to mean anything, and a symbol
    /// at the end says that the word was finished.
    var canBeABeginning: Bool { letters >= 3 && !endsInSymbol }

    init(typed: String, quoted: String) {
        self.typed = typed
        self.quoted = quoted
        let scalars = typed.unicodeScalars
        tokens = scalars.split { Self.part(of: $0) == .dropped }.map { String(String.UnicodeScalarView($0)) }
            .filter { $0.unicodeScalars.contains { Self.part(of: $0) == .kept } }
        hasSymbols = scalars.contains { Self.part(of: $0) == .dropped }
        endsInSymbol = scalars.last.map { Self.part(of: $0) == .dropped } ?? false
    }

    private enum Part { case kept, dropped, joined }
    /// As the index's tokenizer, unicode61, has it. Accents and joiners belong
    /// to what they follow.
    private static func part(of scalar: Unicode.Scalar) -> Part {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .privateUse: .kept
        case .nonspacingMark, .spacingMark, .enclosingMark, .format: .joined
        default: .dropped
        }
    }

    // MARK: In a text

    /// Where the term stands in a text as it was typed, ignoring case, accents
    /// and the shape of quotes. It must not be part of a longer word; with
    /// `asBeginning` it may be the start of one, and then that word is meant.
    func ranges(in text: NSString, asBeginning: Bool = false) -> [NSRange] { Self.ranges(of: typed, in: text, asBeginning: asBeginning) }

    /// What to mark: the term as typed, or else the parts of it.
    func marks(in text: NSString, asBeginning: Bool) -> [NSRange] {
        let whole = ranges(in: text, asBeginning: asBeginning)
        if !whole.isEmpty || !hasSymbols { return whole }
        return tokens.enumerated().flatMap { index, token in
            Self.ranges(of: token, in: text, asBeginning: asBeginning && index == tokens.count - 1)
        }
    }

    private static func ranges(of words: String, in text: NSString, asBeginning: Bool) -> [NSRange] {
        var words = words, text = text
        if words.contains(where: { "'\"’‘“”".contains($0) }) {
            // One UTF-16 unit each, so that places stay the same.
            for (curly, straight) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\"")] {
                words = words.replacingOccurrences(of: curly, with: straight)
                text = text.replacingOccurrences(of: curly, with: straight) as NSString
            }
        }
        let startsAWord = words.unicodeScalars.first.map { part(of: $0) == .kept } ?? false
        let endsAWord = words.unicodeScalars.last.map { part(of: $0) != .dropped } ?? false
        var found: [NSRange] = []
        var from = 0
        while from < text.length {
            var range = text.range(of: words, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: text.length - from))
            guard range.location != NSNotFound, range.length > 0 else { break }
            from = range.location + 1
            if startsAWord, isLetter(before: range.location, in: text) { continue }
            if endsAWord, isLetter(at: range.upperBound, in: text) {
                guard asBeginning else { continue }
                while isLetter(at: range.upperBound, in: text) { range.length += 1 }
            }
            found.append(range)
            from = range.upperBound
        }
        return found
    }

    private static func isLetter(before place: Int, in text: NSString) -> Bool { place > 0 && isLetter(at: place - 1, in: text) }
    /// Half of a character outside the basic plane counts as the whole of it.
    private static func isLetter(at place: Int, in text: NSString) -> Bool {
        guard place < text.length else { return false }
        let unit = text.character(at: place)
        if let scalar = Unicode.Scalar(unit) { return part(of: scalar) != .dropped }
        let first = UTF16.isLeadSurrogate(unit) ? place : place - 1
        guard first >= 0, first + 1 < text.length,
              let character = text.substring(with: NSRange(location: first, length: 2)).unicodeScalars.first else { return false }
        return part(of: character) != .dropped
    }

    // MARK: In SQL

    /// `runir_holds(term, text, title, address)`: whether any of the three has
    /// the term as it was typed. For what the index has already found.
    static func addFunction(to handle: OpaquePointer) -> Int32 {
        sqlite3_create_function_v2(handle, "runir_holds", 4, SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_DIRECTONLY, nil, { context, _, values in
            sqlite3_result_int(context, SearchTerm.holds(values!) ? 1 : 0)
        }, nil, nil, nil)
    }

    private static func holds(_ values: UnsafeMutablePointer<OpaquePointer?>) -> Bool {
        func text(_ index: Int) -> UnsafeBufferPointer<UInt8>? {
            guard let start = sqlite3_value_text(values[index]) else { return nil }
            return UnsafeBufferPointer(start: start, count: Int(sqlite3_value_bytes(values[index])))
        }
        guard let typed = text(0) else { return false }
        let term = SearchTerm(typed: String(decoding: typed, as: UTF8.self), quoted: "")
        // Most texts can be ruled out without decoding them.
        let sure = typed.split { $0 >= 0x80 || $0 == 0x27 || $0 == 0x22 }.max { $0.count < $1.count }.map { $0.map(lowercase) } ?? []
        return (1...3).contains { index in
            guard let bytes = text(index), contains(sure, in: bytes) else { return false }
            return !term.ranges(in: String(decoding: bytes, as: UTF8.self) as NSString).isEmpty
        }
    }

    private static func lowercase(_ byte: UInt8) -> UInt8 { byte &- 0x41 < 26 ? byte | 0x20 : byte }

    private static func contains(_ part: [UInt8], in text: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let first = part.first else { return true }
        guard text.count >= part.count else { return false }
        return (0...(text.count - part.count)).contains { start in
            lowercase(text[start]) == first && part.indices.allSatisfy { lowercase(text[start + $0]) == part[$0] }
        }
    }
}
