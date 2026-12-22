import Foundation

/// The two character sets rv trims commands with. `trimmed(_:)` returns
/// what Foundation's `trimmingCharacters(in:)` returns for the same set.
///
/// Reading one command trims thousands of short pieces, and Foundation's
/// version took about a sixth of the time (22 Dec, sampled). Almost every
/// piece starts and ends in ASCII, which is decided here from its bytes;
/// anything else is still Foundation's answer.
package enum TrimSet: Sendable, CaseIterable {
    case whitespaces
    case whitespacesAndNewlines

    package var characterSet: CharacterSet {
        switch self {
        case .whitespaces: .whitespaces
        case .whitespacesAndNewlines: .whitespacesAndNewlines
        }
    }

    /// The set's ASCII members.
    fileprivate func contains(ascii byte: UInt8) -> Bool {
        switch self {
        case .whitespaces: byte == 0x20 || byte == 0x09
        case .whitespacesAndNewlines: byte == 0x20 || (0x09...0x0D).contains(byte)
        }
    }
}

extension String {
    package func trimmed(_ set: TrimSet) -> String {
        self[...].trimmed(set)
    }
}

extension Substring {
    package func trimmed(_ set: TrimSet) -> String {
        let bytes = utf8
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end {
            let byte = bytes[start]
            guard byte < 0x80 else { return trimmingCharacters(in: set.characterSet) }
            guard set.contains(ascii: byte) else { break }
            start = bytes.index(after: start)
        }
        while start < end {
            let before = bytes.index(before: end)
            let byte = bytes[before]
            guard byte < 0x80 else { return trimmingCharacters(in: set.characterSet) }
            guard set.contains(ascii: byte) else { break }
            end = before
        }
        return String(self[start..<end])
    }
}
