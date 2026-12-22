#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A screen that stays open on the person's terminal: it redraws in place
/// and hands over keys as they come. Only where `InkPicker.available` is
/// true. `close` puts the terminal back and leaves the last frame.
struct InkBoard {
    private var original: termios
    private var drawn = 0

    /// Nil when the terminal can't be read a key at a time.
    static func open() -> InkBoard? {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        // Ctrl-C arrives as a key: the terminal is never left half changed.
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        MCPTerminalPicker.setControl(&raw, VMIN, 1)
        MCPTerminalPicker.setControl(&raw, VTIME, 0)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        write("\u{1B}[?25l")
        return InkBoard(original: original)
    }

    /// Replaces the last frame. Lines must fit the terminal's width, and
    /// the frame its height (`rows`), or cursor-up would miss its top.
    mutating func draw(_ lines: [String]) {
        var out = drawn > 0 ? "\r\u{1B}[\(drawn)A" : ""
        for line in lines { out += "\u{1B}[2K" + line + "\n" }
        out += "\u{1B}[J"
        Self.write(out)
        drawn = lines.count
    }

    /// The next key's bytes, or nil when none came in `milliseconds`. An
    /// input that ended reads as Ctrl-C.
    func key(within milliseconds: Int32) -> [UInt8]? {
        var pending = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&pending, 1, milliseconds) == 1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        return count > 0 ? Array(buffer.prefix(count)) : [3]
    }

    /// Keys typed while the board was busy are not answers to what it asks next.
    func dropTyped() { _ = tcflush(STDIN_FILENO, TCIFLUSH) }

    func close() {
        var original = original
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
        Self.write("\u{1B}[?25h")
    }

    private static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }
}
