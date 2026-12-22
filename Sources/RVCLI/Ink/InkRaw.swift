#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The terminal's keys one read at a time, with nothing echoed: what the
/// screens that wait for a person run in. The terminal goes back to how it
/// was when `hold` ends.
enum InkRaw {
    /// How long a read waits for a key.
    enum Patience {
        case untilAKey
        /// Tenths of a second, so a screen can do something in between.
        case tenths(UInt8)
    }

    /// Nil when standard input is not a terminal rv can set.
    static func hold<T>(_ patience: Patience, _ body: () -> T) -> T? {
        var original = termios()
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        switch patience {
        case .untilAKey:
            MCPTerminalPicker.setControl(&raw, VMIN, 1)
            MCPTerminalPicker.setControl(&raw, VTIME, 0)
        case .tenths(let tenths):
            MCPTerminalPicker.setControl(&raw, VMIN, 0)
            MCPTerminalPicker.setControl(&raw, VTIME, cc_t(tenths))
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        return body()
    }

    /// What was typed, at most 4 KiB. Empty when nothing was in time.
    static func read() -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        #if canImport(Darwin)
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        #else
        let count = Glibc.read(STDIN_FILENO, &buffer, buffer.count)
        #endif
        return count > 0 ? Array(buffer.prefix(count)) : []
    }
}
