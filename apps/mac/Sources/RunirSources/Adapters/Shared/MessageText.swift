import Foundation

/// Takes what a tool or app added out of a message, so that only what was
/// written by the person or the agent is indexed.
///
/// Tools wrap what they add in tags. A wrapped part is cut out wherever it is.
/// If it cannot be told where one ends, because it is cut short or has the tag
/// inside it, the whole text is withheld rather than guessed at. Text that was
/// added without a mark cannot be recognised and stays.
///
/// Tags nobody listed are recognised by where they are, see `Wrapping`.
struct MessageText {
    enum Part {
        /// The tool's own words. A message that is nothing else is not a message.
        case notice
        /// Something sent along with a message, such as a file.
        case attachment
        /// Typed by the person; only the tags go.
        case typed
    }

    struct Wrapper {
        let opening: [UInt8], closing: [UInt8]
        let part: Part
        /// Written one right after the other. Text in between means that one of
        /// them ended early.
        let isAdjacent: Bool
        /// With an attribute name, only a tag with that attribute first counts.
        /// People write tags like `<file>` themselves.
        init(_ tag: String, _ part: Part, attribute: String? = nil, isAdjacent: Bool = false) {
            opening = Array(("<" + tag + (attribute.map { " \($0)=\"" } ?? "")).utf8)
            closing = Array("</\(tag)>".utf8)
            self.part = part
            self.isAdjacent = isAdjacent
            needsBoundary = attribute == nil
        }
        fileprivate let needsBoundary: Bool
    }

    /// Added by apps that drive any of the tools.
    static let common = [Wrapper("t3_context", .attachment), Wrapper("system-reminder", .notice)]

    enum Result: Equatable {
        case text(String)
        /// Holds what was between tags that mean a person typed it.
        case typed(String)
        /// There was a message, but not which words are its own.
        case withheld
        case notAMessage
    }

    let wrappers: [Wrapper]

    func read(_ text: String) -> Result {
        guard text.utf8.contains(UInt8(ascii: "<")) else { return .text(text) }
        let bytes = Array(text.utf8)
        var kept: [UInt8] = []
        var removed: [Int] = []
        var position = 0
        while let found = next(in: bytes, from: position) {
            let wrapper = wrappers[found.wrapper]
            let gap = bytes[position..<found.start]
            if wrapper.isAdjacent, removed.last == found.wrapper, !Self.isBlank(gap) { return .withheld }
            guard let tagEnd = bytes[(found.start + wrapper.opening.count)...].firstIndex(of: UInt8(ascii: ">")),
                  let end = Self.find(wrapper.closing, in: bytes, from: tagEnd + 1) else { return .withheld }
            let body = bytes[(tagEnd + 1)..<end]
            if opens(wrapper, in: Array(body)) { return .withheld }
            kept += gap
            if wrapper.part == .typed { kept += body }
            removed.append(found.wrapper)
            position = end + wrapper.closing.count
        }
        if removed.isEmpty && !hasStray(bytes, removed) { return .text(text) }
        kept += bytes[position...]
        // A tag left over belonged to something that was cut in the wrong place.
        if hasStray(kept, removed) { return .withheld }
        let result = String(decoding: kept, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty, !removed.contains(where: { wrappers[$0].part != .notice }) { return .notAMessage }
        return removed.contains { wrappers[$0].part == .typed } ? .typed(result) : .text(result)
    }

    /// Where blocks in tags are in a text. `<b>this</b>` in the middle of a
    /// sentence is the person's own.
    enum Wrapping {
        case none
        /// There is nothing else. Programs write such messages. Some type them
        /// into the tool's terminal, so the tool takes them for a person's.
        case whole
        /// At the start or the end, beside other words.
        case beside
    }

    static func wrapping(_ text: String) -> Wrapping {
        let bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard bytes.first == UInt8(ascii: "<") || bytes.last == UInt8(ascii: ">") else { return .none }
        var position = 0
        while let end = endOfBlock(in: bytes, at: position) {
            position = end
            while position < bytes.count, isSpace(bytes[position]) { position += 1 }
            if position == bytes.count { return .whole }
        }
        if position > 0 { return .beside }
        // Does the closing tag at the very end have an opening one?
        guard let last = bytes.lastIndex(of: UInt8(ascii: "<")), last + 1 < bytes.count, bytes[last + 1] == UInt8(ascii: "/"),
              let name = name(in: bytes, at: last + 2), name.endIndex == bytes.count - 1, bytes.last == UInt8(ascii: ">") else { return .none }
        var open = 0
        for tag in tags(named: name, in: bytes, from: 0) {
            if tag.end == bytes.count { return open > 0 ? .beside : .none }
            open = tag.isClosing ? max(0, open - 1) : open + 1
        }
        return .none
    }

    /// Where a block `<tag …>…</tag>` that starts here ends. One that mentions
    /// its own tag without closing it goes on to the end of the text if that is
    /// its closing tag.
    private static func endOfBlock(in bytes: [UInt8], at start: Int) -> Int? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "<"), let name = name(in: bytes, at: start + 1) else { return nil }
        var depth = 0, end = 0
        for tag in tags(named: name, in: bytes, from: start) {
            depth += tag.isClosing ? -1 : 1
            if tag.isClosing { end = tag.end }
            if depth == 0 { return end }
        }
        return end == bytes.count ? end : nil
    }

    private static func name(in bytes: [UInt8], at start: Int) -> ArraySlice<UInt8>? {
        let name = bytes[min(start, bytes.count)...].prefix { isLetter($0) || (0x30...0x39).contains($0) || "_:.-".utf8.contains($0) }
        return name.first.map(isLetter) == true ? name : nil
    }

    /// The opening and closing tags of one name, in order. Goes over the text once.
    private static func tags(named name: ArraySlice<UInt8>, in bytes: [UInt8], from start: Int) -> [(isClosing: Bool, end: Int)] {
        var found: [(isClosing: Bool, end: Int)] = []
        var index = start
        while let open = bytes[index...].firstIndex(of: UInt8(ascii: "<")) {
            index = open + 1
            let isClosing = index < bytes.count && bytes[index] == UInt8(ascii: "/")
            let end = index + (isClosing ? 1 : 0) + name.count
            guard end < bytes.count, bytes[(end - name.count)..<end].elementsEqual(name) else { continue }
            if isClosing {
                if bytes[end] == UInt8(ascii: ">") { found.append((true, end + 1)) }
            } else if bytes[end] == UInt8(ascii: ">") || isSpace(bytes[end]),
                      let close = bytes[end...].firstIndex(of: UInt8(ascii: ">")), bytes[close - 1] != UInt8(ascii: "/") {
                found.append((false, close + 1))
                index = close + 1
            }
        }
        return found
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }

    private func next(in bytes: [UInt8], from position: Int) -> (start: Int, wrapper: Int)? {
        var index = position
        while let start = bytes[index...].firstIndex(of: UInt8(ascii: "<")) {
            if let wrapper = wrappers.firstIndex(where: { Self.opens($0, at: start, in: bytes) }) { return (start, wrapper) }
            index = start + 1
        }
        return nil
    }

    private static func opens(_ wrapper: Wrapper, at start: Int, in bytes: [UInt8]) -> Bool {
        let end = start + wrapper.opening.count
        guard end < bytes.count, bytes[start..<end].elementsEqual(wrapper.opening) else { return false }
        return !wrapper.needsBoundary || bytes[end] == UInt8(ascii: ">") || isSpace(bytes[end])
    }

    private func opens(_ wrapper: Wrapper, in body: [UInt8]) -> Bool {
        body.indices.contains { body[$0] == UInt8(ascii: "<") && Self.opens(wrapper, at: $0, in: body) }
    }

    /// `</file>` on its own is only suspicious if a file was cut out; the other
    /// tags are nobody's but the tool's.
    private func hasStray(_ bytes: [UInt8], _ removed: [Int]) -> Bool {
        if next(in: bytes, from: 0) != nil { return true }
        return wrappers.indices.contains { index in
            (wrappers[index].needsBoundary || removed.contains(index)) && Self.find(wrappers[index].closing, in: bytes, from: 0) != nil
        }
    }

    private static func find(_ needle: [UInt8], in bytes: [UInt8], from position: Int) -> Int? {
        bytes.withUnsafeBytes { bytes in
            guard position < bytes.count, let base = bytes.baseAddress,
                  let found = memmem(base + position, bytes.count - position, needle, needle.count) else { return nil }
            return UnsafeRawPointer(found) - base
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
    private static func isBlank(_ bytes: ArraySlice<UInt8>) -> Bool { bytes.allSatisfy(isSpace) }
}

/// What the text parts of one message come to.
struct MessageWords {
    private(set) var texts: [String] = []
    /// There is a message even if none of its words can be kept.
    private(set) var isMessage = false
    /// Another agent sent it, by its own words.
    private(set) var isFromAgent = false
    /// Blocks in tags nobody listed that were taken for a program's.
    private(set) var unknownBlocks = 0
    /// Whether these are to be the words of a person. A reply may well be in tags.
    let isPrompt: Bool

    init(isPrompt: Bool) { self.isPrompt = isPrompt }

    /// The words themselves, without blank parts.
    var text: String { texts.joined(separator: "\n") }

    mutating func add(_ text: String, _ filter: MessageText) {
        switch filter.read(text) {
        case .text(let words):
            let isBlank = words.allSatisfy(\.isWhitespace)
            if isBlank && words == text { return }
            if PromptForm.isFromAgent(words) { isFromAgent = true }
            if isPrompt && !isFromAgent {
                switch MessageText.wrapping(words) {
                case .none: break
                case .whole:
                    unknownBlocks += 1
                    return
                case .beside:
                    unknownBlocks += 1
                    isMessage = true
                    return
                }
            }
            if !isBlank { texts.append(words) }
            isMessage = true
        case .typed(let words):
            if !words.allSatisfy(\.isWhitespace) { texts.append(words) }
            isMessage = true
        case .withheld: isMessage = true
        case .notAMessage: break
        }
    }

    /// An image or a file that came with the message.
    mutating func addAttachment() { isMessage = true }
    /// A part whose words cannot be told from an app's.
    mutating func withhold() { isMessage = true }
}
