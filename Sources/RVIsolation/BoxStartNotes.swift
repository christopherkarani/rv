import Foundation

/// The box helper's own lines (`rv-microvm: first start: copying …`) that
/// reach the terminal stream before the agent draws anything. They were
/// printed raw after rv's Ready line (N04); now the front door takes them
/// out of the stream and says them in its own words, and the agent's
/// first real byte still counts as its first output.
///
/// Only the start is read: once a byte that is not a helper line arrives,
/// everything passes through unchanged, so the agent's own output is never
/// held back or rewritten.
public struct BoxStartNotes: Sendable, Equatable {
    static let prefix = Array("rv-microvm: ".utf8)
    /// A helper line longer than this is not one; it passes through.
    static let longestLine = 4_096

    private var pending: [UInt8] = []
    /// True once the agent's output began: nothing is taken any more.
    public private(set) var passing = false

    public init() {}

    /// Splits `bytes` into whole helper lines (without the prefix or line
    /// end) and what goes to the terminal. A partial helper line waits for
    /// the rest.
    public mutating func take(_ bytes: Data) -> (notes: [String], output: Data) {
        guard passing == false else { return ([], bytes) }
        pending.append(contentsOf: bytes)
        var notes: [String] = []
        while pending.isEmpty == false {
            // A blank line between helper lines is the helper's too.
            if pending.first == UInt8(ascii: "\r") || pending.first == UInt8(ascii: "\n") {
                pending.removeFirst()
                continue
            }
            let compared = min(pending.count, Self.prefix.count)
            guard pending[..<compared].elementsEqual(Self.prefix[..<compared]) else {
                return (notes, release())
            }
            guard let end = pending.firstIndex(of: UInt8(ascii: "\n")) else {
                // Wait for the rest of the line, unless it can't be one.
                if pending.count > Self.longestLine { return (notes, release()) }
                return (notes, Data())
            }
            var line = Array(pending[Self.prefix.count..<end])
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            pending.removeFirst(end + 1)
            notes.append(String(decoding: line, as: UTF8.self))
        }
        return (notes, Data())
    }

    /// What is held when the stream ends: it goes out as it came.
    public mutating func flush() -> Data {
        release()
    }

    private mutating func release() -> Data {
        passing = true
        defer { pending = [] }
        return Data(pending)
    }
}

/// The words the front door says for a helper line, while its spinner
/// runs. `spinner` is new spinner text; `line` is a line of its own.
public enum BoxStartNoteWords {
    public enum Said: Equatable, Sendable {
        case spinner(String)
        case line(String)
    }

    public static func said(_ note: String) -> Said {
        let copying = "first start: copying "
        if note.hasPrefix(copying), let into = note.range(of: " into its box") {
            let path = String(note[note.index(note.startIndex, offsetBy: copying.count)..<into.lowerBound])
            let name = path.split(separator: "/").last.map(String.init) ?? path
            return .spinner("Copying \(name) into its box (only the first time)")
        }
        return .line(note.prefix(1).uppercased() + note.dropFirst())
    }
}
