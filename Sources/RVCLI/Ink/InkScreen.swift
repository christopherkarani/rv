import Foundation
import RVTheme

/// A screen that stays open while a person moves around in it: `rv keys`,
/// `rv mcp`. The caller draws whole frames and says what each key does;
/// this paints them in place and reads the keys. The first action a key
/// asks for ends `run`, with the frame still on screen: the caller does it,
/// in lines of its own, and opens the screen again.
struct InkScreen {
    enum Key: Equatable, Sendable {
        case up, down, enter, back, quit, letter(Character), other
    }

    struct Frame: Equatable {
        var lines: [String]
        /// The line the person is on, kept in sight on a short terminal.
        var at: Int?
    }

    var columns: Int
    var rows: Int
    var write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
    var read: () -> [UInt8] = InkRaw.read

    /// How many rows of the terminal the frame on screen takes.
    private(set) var drawn = 0

    init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    static func key(_ bytes: [UInt8]) -> Key {
        switch bytes {
        case [27, 91, 65], [27, 79, 65], [16]: return .up
        case [27, 91, 66], [27, 79, 66], [14]: return .down
        case [13], [10]: return .enter
        case [27], [127], [27, 91, 68], [27, 79, 68]: return .back
        case [3], [4], []: return .quit
        default:
            guard bytes.count == 1, let byte = bytes.first, (33...126).contains(byte) else { return .other }
            return .letter(Character(UnicodeScalar(byte)))
        }
    }

    /// Nil when this terminal can't be set to read single keys. `tick`, in
    /// tenths of a second, draws the frame again between keys, for a screen
    /// that shows something happening; it is painted only when it changed.
    mutating func run<Action>(tick: UInt8? = nil, frame: () -> Frame, apply: (Key) -> Action?) -> Action? {
        var screen = self
        let action: Action?? = InkRaw.hold(tick.map(InkRaw.Patience.tenths) ?? .untilAKey) {
            screen.write("\u{1B}[?25l")
            defer { screen.write("\u{1B}[?25h") }
            var shown: Frame?, idle = 0
            while true {
                let next = frame()
                if next != shown { screen.draw(next) }
                shown = next
                let began = DispatchTime.now().uptimeNanoseconds
                let bytes = screen.read()
                if tick != nil, bytes.isEmpty {
                    // A terminal that is gone answers at once, every time.
                    idle = DispatchTime.now().uptimeNanoseconds - began < 5_000_000 ? idle + 1 : 0
                    if idle < 20 { continue }
                }
                if let action = apply(Self.key(bytes)) { return action }
            }
        }
        self = screen
        return action ?? nil
    }

    /// Paints `frame` over the one on screen.
    mutating func draw(_ frame: Frame) {
        let shown = Self.fit(frame, rows: rows)
        write(erasing + shown.joined(separator: "\n") + "\n")
        drawn = InkSteps.rows(shown.joined(separator: "\n") + "\n", columns: columns)
    }

    /// Takes the frame off the screen.
    mutating func erase() {
        write(erasing)
        drawn = 0
    }

    private var erasing: String { drawn > 0 ? "\r\u{1B}[\(drawn)A\u{1B}[J" : "" }

    /// The part of a frame that fits: its header and last line always, the
    /// person's own line in between.
    static func fit(_ frame: Frame, rows: Int) -> [String] {
        let room = rows - 1
        guard rows > 0, frame.lines.count > room, room > 6 else { return frame.lines }
        let head = 2, tail = 2
        let middle = Array(frame.lines.dropFirst(head).dropLast(tail))
        let window = room - head - tail
        let at = max(0, (frame.at ?? 0) - head)
        let start = max(0, min(at - window / 2, middle.count - window))
        return frame.lines.prefix(head) + middle[start..<min(middle.count, start + window)] + frame.lines.suffix(tail)
    }
}
