import Foundation
import enum RVDomain.PathText

/// Claude's own exit lines, `Resume this session with:` and the
/// `claude --resume <id>` under it, name a command that runs Claude unboxed
/// on the Mac. A box's terminal leaves the two lines out and keeps the
/// session's id, so rv's own exit line can name the same session, boxed.
///
/// Output passes through as it comes. The only bytes held back are the
/// current line while it could still be that header, and the line under a
/// header until it ends; ``drain()`` hands them back when output pauses or
/// the run ends, so a held line is late by one pause at most.
///
/// Codex's exit lines get the same treatment (19 Dec 2026, box ending
/// choice 11): `Token usage: total=…` becomes the receipt's tokens and
/// `To continue this session, run codex resume <id>` becomes
/// `rv codex resume <id>`.
public struct ClaudeResumeHint: Sendable, Equatable {
    /// The session Claude's dropped lines named; nil until they come.
    public private(set) var sessionID: String?
    /// The session Codex's dropped lines named.
    public private(set) var codexSessionID: String?
    /// The run's total tokens, when the agent printed them.
    public private(set) var tokens: Int?
    /// A complete header line, held until the line under it shows whether
    /// it is Claude's resume command.
    private var header: Data?
    /// The current line's bytes not yet written.
    private var line = Data()

    static let headerText = "Resume this session with:"
    static let codexHeaderText = "To continue this session, run:"
    /// Codex's one-line exit lines, held whole until they end.
    static let codexLines = ["Token usage:", "To continue this session, run", "Or run codex resume"]
    /// Longer than any resume command; past it the held lines go out as they are.
    static let maxHeld = 4096

    public init() {}

    /// The bytes of `output` to write now.
    public mutating func pass(_ output: Data) -> Data {
        var out = Data()
        line.append(output)
        while let end = line.firstIndex(of: UInt8(ascii: "\n")) {
            let complete = Data(line[line.startIndex...end])
            line = Data(line[line.index(after: end)...])
            out.append(take(complete))
        }
        if let held = header {
            if line.count > Self.maxHeld {
                out.append(held)
                out.append(line)
                header = nil
                line = Data()
            }
        } else if Self.couldBeHeader(line) == false {
            out.append(line)
            line = Data()
        }
        return out
    }

    /// Everything held, for a pause in the output or the end of the run.
    public mutating func drain() -> Data {
        var out = header ?? Data()
        out.append(line)
        header = nil
        line = Data()
        return out
    }

    /// One complete line: what of it, and of a held header, to write.
    private mutating func take(_ complete: Data) -> Data {
        if let held = header {
            header = nil
            if let id = Self.resumedSession(complete) {
                sessionID = id
                return Data()
            }
            if let id = Self.codexSession(complete) {
                codexSessionID = id
                return Data()
            }
            // Not Claude's command after all: both lines go out.
            return held + take(complete)
        }
        let shown = Self.text(complete)
        if shown == Self.headerText || shown == Self.codexHeaderText {
            header = complete
            return Data()
        }
        if shown.hasPrefix("Token usage:"), let total = Self.total(shown) {
            tokens = total
            return Data()
        }
        if shown.hasPrefix("To continue this session, run"), let id = Self.codexSession(complete) {
            codexSessionID = codexSessionID ?? id
            return Data()
        }
        // Codex's other unboxed way back; rv's line names the boxed one.
        if shown.hasPrefix("Or run codex resume") { return Data() }
        return complete
    }

    /// The id in `codex resume <id>`, anywhere on the line.
    static func codexSession(_ line: Data) -> String? {
        let words = text(line).split(whereSeparator: \.isWhitespace).map(String.init)
        for index in words.indices.dropLast(2)
        where PathText.lastComponent(words[index]) == "codex" && words[index + 1] == "resume" {
            let value = words[index + 2].trimmingCharacters(in: CharacterSet(charactersIn: "`'\".,"))
            if let id = UUID(uuidString: value) { return id.uuidString.lowercased() }
        }
        return nil
    }

    /// `total=46,612` (or `total: 46612`) in Codex's token line.
    static func total(_ shown: String) -> Int? {
        guard let range = shown.range(of: "total") else { return nil }
        let digits = shown[range.upperBound...].drop { $0 == "=" || $0 == ":" || $0 == " " }
            .prefix { $0.isNumber || $0 == "," }.filter(\.isNumber)
        return Int(digits)
    }

    /// The id in `claude … --resume <id>` (or `-r <id>`).
    static func resumedSession(_ line: Data) -> String? {
        let words = text(line).split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.contains(where: { PathText.lastComponent($0) == "claude" }) else { return nil }
        for (index, word) in words.enumerated() {
            let value: String?
            if word == "--resume" || word == "-r" {
                value = index + 1 < words.count ? words[index + 1] : nil
            } else if word.hasPrefix("--resume=") {
                value = String(word.dropFirst("--resume=".count))
            } else {
                value = nil
            }
            if let value, let id = UUID(uuidString: value) { return id.uuidString.lowercased() }
        }
        return nil
    }

    /// An unfinished line that may still turn into the header.
    static func couldBeHeader(_ partial: Data) -> Bool {
        let shown = text(partial)
        guard shown.isEmpty == false else { return false }
        if headerText.hasPrefix(shown) || codexHeaderText.hasPrefix(shown) { return true }
        return codexLines.contains { $0.hasPrefix(shown) || shown.hasPrefix($0) }
    }

    /// A line as it reads on screen: escape sequences and line ends removed,
    /// surrounding blanks trimmed.
    static func text(_ bytes: Data) -> String {
        var kept: [UInt8] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = bytes[index]
            index = bytes.index(after: index)
            guard byte == 0x1B else {
                if byte >= 0x20, byte != 0x7F { kept.append(byte) }
                continue
            }
            guard index < bytes.endIndex else { break }
            let kind = bytes[index]
            index = bytes.index(after: index)
            switch kind {
            case UInt8(ascii: "["):
                // CSI: parameters, then one final byte in 0x40...0x7E.
                while index < bytes.endIndex {
                    let next = bytes[index]
                    index = bytes.index(after: index)
                    if (0x40...0x7E).contains(next) { break }
                }
            case UInt8(ascii: "]"):
                // OSC: up to BEL or ESC \.
                while index < bytes.endIndex {
                    let next = bytes[index]
                    index = bytes.index(after: index)
                    if next == 0x07 { break }
                    if next == 0x1B, index < bytes.endIndex, bytes[index] == UInt8(ascii: "\\") {
                        index = bytes.index(after: index)
                        break
                    }
                }
            case UInt8(ascii: "("), UInt8(ascii: ")"):
                // Character set: one more byte.
                if index < bytes.endIndex { index = bytes.index(after: index) }
            default:
                break
            }
        }
        return String(decoding: kept, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}
