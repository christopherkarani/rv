import Foundation

/// The two blank sets the engine trims by. `trimmingCharacters(in:)` with
/// one of them, as every bare `.whitespaces` in this module reads, answers
/// like Foundation's `CharacterSet` of the same name and skips its bridge
/// when the first and last kept bytes are ASCII. The engine trims thousands
/// of short words per command.
enum BlankSet: Sendable {
    case whitespaces
    case whitespacesAndNewlines

    var characters: CharacterSet { self == .whitespaces ? .whitespaces : .whitespacesAndNewlines }

    /// The set's ASCII members.
    fileprivate func holds(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
            || (self == .whitespacesAndNewlines && (0x0A...0x0D).contains(byte))
    }
}

extension String {
    func trimmingCharacters(in set: BlankSet) -> String {
        self[...].trimmingCharacters(in: set)
    }
}

extension Substring {
    func trimmingCharacters(in set: BlankSet) -> String {
        let kept = utf8.drop(while: set.holds)
        guard let first = kept.first, let last = kept.lastIndex(where: { set.holds($0) == false }) else { return "" }
        // A blank outside ASCII may stand at either end.
        if first >= 0x80 || kept[last] >= 0x80 { return trimmingCharacters(in: set.characters) }
        return String(self[kept.startIndex..<utf8.index(after: last)])
    }
}
