/// The question about one box port, as `rv-microvm run` puts it at the
/// person's terminal on Linux (a Mac shows a dialog). It has a screen of its
/// own, so the agent's comes back as it was.
///
/// The answer is a line: `y` or `n`, then Enter. The person may be typing to
/// the agent when it appears, so a single key never answers, and neither does
/// a line begun before they could have read it.
package struct BoxPortPrompt: Sendable {
    package enum Step: Equatable, Sendable {
        /// Still open; these bytes go to the terminal.
        case wait(echo: [UInt8])
        case done(BoxPortAnswer)
    }

    /// As long as the Mac's dialog.
    package static let seconds = 120.0
    /// A key this soon was meant for the agent.
    static let unreadSeconds = 0.5
    private static let longestLine = 16

    package let port: Int
    private let project: String
    private let openedAt: Double
    private var line: [UInt8] = []
    /// The line has a key that was meant for the agent.
    private var begunBefore = false

    /// `now`: seconds on any clock that does not go back.
    package init(port: Int, project: String, now: Double) {
        self.port = port
        self.project = String(BoxGuestInitOutput.printable(project, keepingNewlines: false).prefix(60))
        openedAt = now
    }

    /// Its own screen, and the question on it.
    package var opening: [UInt8] {
        let lines =
            BoxPortForward.isEphemeral(port)
            ? [
                "A program in the box for \(project) is listening on port \(port),",
                "often a sign-in page waiting for your browser to come back.",
                "",
                "Let \(BoxPortForward.here) reach it at \(BoxPortForward.url(port: port))?",
            ]
            : [
                "An agent in the box for \(project) is serving on port \(port).",
                "",
                "Open it at \(BoxPortForward.url(port: port)) on \(BoxPortForward.here)?",
            ]
        let text = (["◆ rv", ""] + lines + ["rv remembers your answer for this project. Esc: not now.", ""])
            .map { "  \($0)\r\n" }.joined()
        // Plain letters, whatever character set the agent draws with.
        return Array("\u{1B}[?1049h\u{1B}(B\u{0F}\u{1B}[0m\u{1B}[2J\u{1B}[H\r\n\(text)\(Self.request)".utf8)
    }

    package static let closing = Array("\u{1B}[0m\u{1B}[?1049l".utf8)

    private static let request = "  Type y or n, then Enter: "

    package mutating func typed(_ bytes: [UInt8], now: Double) -> Step {
        if now - openedAt < Self.unreadSeconds {
            begunBefore = bytes.last.map { Self.endsLine($0) == false } ?? begunBefore
            return .wait(echo: [])
        }
        // An arrow key, or the terminal answering something the agent asked.
        if bytes.count > 1, bytes.contains(0x1b) { return .wait(echo: []) }
        var echo: [UInt8] = []
        for byte in bytes {
            switch byte {
            // Esc, Ctrl-C, Ctrl-D, Ctrl-]
            case 0x1b, 0x03, 0x04, 0x1d:
                return .done(.none)
            case _ where Self.endsLine(byte):
                let said = begunBefore ? nil : Self.answer(line)
                begunBefore = false
                line = []
                if let said { return .done(said) }
                echo += Array("\r\u{1B}[K\(Self.request)".utf8)
            case 0x7f, 0x08:
                if line.popLast() != nil { echo += [0x08, 0x20, 0x08] }
            case 0x20...0x7e where line.count < Self.longestLine:
                line.append(byte)
                echo.append(byte)
            default:
                continue
            }
        }
        return .wait(echo: echo)
    }

    private static func endsLine(_ byte: UInt8) -> Bool { byte == 0x0d || byte == 0x0a }

    private static func answer(_ line: [UInt8]) -> BoxPortAnswer? {
        switch String(decoding: line, as: UTF8.self).lowercased() {
        case "y", "yes": .yes
        case "n", "no": .no
        default: nil
        }
    }
}
