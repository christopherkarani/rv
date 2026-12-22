#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVTheme

/// `codex login` (the browser sign-in) behind rv ink (N07). Codex's own
/// lines (the local server, the whole OAuth address, the device-code tip)
/// never reach the terminal: rv shows
///
///     If the browser didn't open: https://auth.openai.com/oauth/authorize?…   (grey)
///     ⠋ Waiting for you to sign in to ChatGPT in your browser…
///
/// and the caller's `✓ Signed in to ChatGPT [14s]` replaces the spinner.
/// Codex's output is kept only to show when the sign-in fails. The
/// device-code sign-in is not run here: its code must reach the person.
enum LoginCodexSignInScreen {
    static let waiting = "Waiting for you to sign in to ChatGPT in your browser…"

    /// The most of Codex's output kept for a failure.
    static let keptBytes = 16 * 1024
    /// The most lines of it shown.
    static let shownLines = 12

    /// The sign-in page in Codex's output: the first line that is one
    /// `https://` address and nothing else, or nil.
    static func signInURL(in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let address = line.trimmingCharacters(in: .whitespaces)
            guard address.hasPrefix("https://"), address.count > 8,
                address.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F })
            else { continue }
            return address
        }
        return nil
    }

    /// `If the browser didn't open: <url>`, grey, one line.
    static func fallbackLine(_ url: String, palette: Palette) -> String {
        Ink(palette).detail("If the browser didn't open: \(DisplayedText.field(url))") + "\n"
    }

    /// Codex's own last lines, grey and indented, for a failed sign-in.
    static func failureLines(_ output: String, palette: Palette) -> String {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.isEmpty == false }
            .suffix(shownLines)
        guard lines.isEmpty == false else { return "" }
        let ink = Ink(palette)
        return lines.map { "  " + ink.detail(DisplayedText.field($0)) + "\n" }.joined()
    }

    /// The tail of `data` that fits `keptBytes`.
    static func kept(_ data: Data) -> Data {
        data.count > keptBytes ? Data(data.suffix(keptBytes)) : data
    }

    // MARK: Live

    /// Runs `codex` at `path` with its output in a pipe: the spinner turns
    /// while it waits, the fallback line shows once Codex prints the
    /// address, and Codex's own words show only when it fails. The exit
    /// status, or nil when it could not be started.
    static func run(path: String, arguments: [String], environment: [String: String]) -> Int32? {
        run(
            path: path, arguments: arguments, environment: environment,
            palette: BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment()),
            say: { FileHandle.standardError.write(Data($0.utf8)) })
    }

    /// `run` with its lines going to `say` (stderr, live); the spinner
    /// draws on stderr only when that is a terminal.
    static func run(
        path: String, arguments: [String], environment: [String: String], palette: Palette, say: (String) -> Void
    ) -> Int32? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        let (reading, writing) = (ends[0], ends[1])
        // Only the child's copy of the write end stays open in it; rv's read
        // end never leaks into the child.
        _ = fcntl(reading, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writing, F_SETFD, FD_CLOEXEC)
        _ = fcntl(reading, F_SETFL, fcntl(reading, F_GETFL) | O_NONBLOCK)
        defer { _ = close(reading) }
        var captured = Data()
        var shownURL = false
        var spinner: InkSpinner?
        let status = LoginForegroundSpawn.run(
            path: path, arguments: arguments, environment: environment, output: writing
        ) { pid in
            _ = close(writing)
            spinner = InkSpinner.start(waiting, palette: palette)
            var open = true
            while true {
                if open {
                    var ready = pollfd(fd: reading, events: Int16(POLLIN), revents: 0)
                    _ = poll(&ready, 1, 200)
                    open = drain(reading, into: &captured)
                } else {
                    usleep(200_000)
                }
                if shownURL == false, let url = signInURL(in: String(decoding: captured, as: UTF8.self)) {
                    shownURL = true
                    spinner?.stop()
                    say(fallbackLine(url, palette: palette))
                    spinner = InkSpinner.start(waiting, palette: palette)
                }
                captured = kept(captured)
                switch LoginForegroundSpawn.reap(pid, block: false) {
                case .running: continue
                case .exited(let status):
                    _ = drain(reading, into: &captured)
                    return status
                case .lost:
                    // Its end is unknown: a failure, so nothing is stored.
                    return 1
                }
            }
        }
        spinner?.stop()
        guard let status else {
            _ = close(writing)
            return nil
        }
        // Ctrl-C is the person's own stop: Codex's words add nothing then.
        if status != 0, status != 128 + SIGINT {
            say(failureLines(String(decoding: kept(captured), as: UTF8.self), palette: palette))
        }
        return status
    }

    /// Reads what is waiting on `fd`. False once the pipe is closed.
    private static func drain(_ fd: Int32, into data: inout Data) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { return false }
            return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK
        }
    }
}
