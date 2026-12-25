#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVMCP
import RVTheme

/// One question `rv mcp add` asks before the owner confirmation, for a
/// conflict rv can fix itself once the person picks: a name clash with a
/// server rv already runs, or a host config that is a link. The first
/// option is the safe default; the last always leaves it out.
struct MCPAdoptQuestion: Sendable, Equatable {
    /// The `◐` line and its context lines.
    var lines: [String]
    var options: [String]
    /// What each option reads as once picked, after `›`.
    var answers: [String]
    var picks: [MCPAdoptQuestions.Pick]
}

enum MCPAdoptQuestions {
    enum Pick: Sendable, Equatable {
        case useRV(String)
        case rename(String, to: String)
        case follow(String)
        case leave
    }

    /// The questions for `survey`'s conflicts, in host order. A link whose
    /// target is in rv's own config directory gets no question: rv never
    /// writes its own files for a host.
    static func build(_ survey: MCPAdoptionSurvey, configuration: MCPConfiguration, configDirectory: URL, home: URL) -> [MCPAdoptQuestion] {
        var questions: [MCPAdoptQuestion] = []
        var asked = Set<String>()
        let taken = Set(configuration.servers.map(\.name)).union(survey.rows.map(\.name))
        for row in survey.rows {
            guard let conflict = row.conflict else { continue }
            switch conflict {
            case .clash(let rvs):
                guard asked.insert("clash:" + row.name).inserted else { continue }
                let same = survey.rows.filter { $0.name == row.name && $0.conflict == .clash(rvs: rvs) }
                let hosts = MCPHost.allCases.filter { host in same.contains { $0.host == host } }.map(\.displayName)
                let name = MCPDisplayedText.field(row.name)
                let both = hosts.count == 1 ? hosts[0] : MCPAdoptText.spelledList(hosts)
                var options = ["Use rv's \(name) in \(hosts.count == 1 ? hosts[0] : hosts.count == 2 ? "both apps" : "all \(hosts.count) apps")"]
                var answers = ["use rv's \(name)"]
                var picks: [Pick] = [.useRV(row.name)]
                // Bringing theirs in under a new name only when every app
                // runs the same one; otherwise which would it be?
                if Set(same.map(\.shown)).count == 1, let fresh = freshName(row.name, taken: taken) {
                    options.append("Bring theirs in too, as \(MCPDisplayedText.field(fresh))")
                    answers.append("theirs comes in as \(MCPDisplayedText.field(fresh))")
                    picks.append(.rename(row.name, to: fresh))
                }
                options.append(same.count == 1 ? "Leave it out" : "Leave them out")
                answers.append("left out")
                picks.append(.leave)
                questions.append(MCPAdoptQuestion(
                    lines: [
                        "\(CommandVocabulary.Glyph.watched.rawValue) \(name) in \(both) isn't the \(name) rv runs",
                        "    rv's \(name)   \(MCPDisplayedText.field(rvs))",
                        "    theirs     \(MCPDisplayedText.field(row.shown))",
                    ],
                    options: options, answers: answers, picks: picks))
            case .linked(let target):
                guard asked.insert("link:" + row.configPath).inserted else { continue }
                let resolved = URL(fileURLWithPath: target).standardizedFileURL.path
                let own = configDirectory.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved != own, resolved.hasPrefix(own + "/") == false else { continue }
                let shown = MCPDisplayedText.field(MCPReview.abbreviate(target, home: home))
                questions.append(MCPAdoptQuestion(
                    lines: ["\(CommandVocabulary.Glyph.watched.rawValue) \(row.host.displayName)'s config is a link to \(shown)"],
                    options: ["Write the link's target (backed up first)", "Leave it out"],
                    answers: ["writes the target", "left out"],
                    picks: [.follow(row.configPath), .leave]))
            }
        }
        return questions
    }

    /// `wax-2`, or the next free number.
    static func freshName(_ name: String, taken: Set<String>) -> String? {
        (2...99).lazy.map { "\(name)-\($0)" }.first { taken.contains($0) == false }
    }

    static func choices(_ picks: [Pick]) -> MCPAdoptionChoices {
        var choices = MCPAdoptionChoices()
        for pick in picks {
            switch pick {
            case .useRV(let name): choices.useRVs.insert(name)
            case .rename(let name, let fresh): choices.renamed[name] = fresh
            case .follow(let path): choices.followLinks.insert(path)
            case .leave: break
            }
        }
        return choices
    }
}

/// The arrow-key picker on the person's terminal: ↑ ↓ (or j k, or a
/// number) to move, ⏎ to pick, esc or q to leave it out. Draws on
/// standard output; reads standard input in raw mode and restores it.
enum MCPTerminalPicker {
    enum Key: Equatable { case up, down, enter, escape, digit(Int), other }

    /// The picked option, or nil when the person left it out or the
    /// terminal could not be read.
    static func ask(_ question: MCPAdoptQuestion) -> Int? {
        var selected = 0
        let paint = { (text: String) in MCPAdoptRun.paint(text) }
        // rv ink: the option under the cursor in blue, the rest grey.
        let ink = Ink(BoxInk.palette(isTerminal: isatty(STDOUT_FILENO) == 1, environment: ProcessInfo.processInfo.environment))
        func draw(first: Bool) {
            var out = ""
            if first == false { out += "\u{1B}[\(question.options.count)A" }
            for (index, option) in question.options.enumerated() {
                let line = index == selected ? "  " + ink.command("\u{276F} \(option)") : "    " + ink.detail(option)
                out += "\r\u{1B}[2K" + line + "\n"
            }
            write(out)
        }
        write(paint(question.lines.joined(separator: "\n") + "\n"))
        draw(first: true)
        let picked: Int? = withRawInput {
            while true {
                switch readKey() {
                case .up: selected = (selected + question.options.count - 1) % question.options.count
                case .down: selected = (selected + 1) % question.options.count
                case .digit(let number) where (1...question.options.count).contains(number): return number - 1
                case .enter: return selected
                case .escape: return nil
                case .digit, .other: continue
                }
                draw(first: false)
            }
        } ?? nil
        // One line stays: the question and what was picked.
        let index = picked ?? question.options.count - 1
        write("\u{1B}[\(question.lines.count + question.options.count)A\r\u{1B}[J")
        write(paint((question.lines.first ?? "") + "  \u{203A} " + question.answers[index] + "\n"))
        return picked
    }

    /// Waits for ⏎ (true) or anything else (false).
    static func confirmKey() -> Bool {
        withRawInput { readKey() == .enter } ?? false
    }

    static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    /// Runs `body` with standard input in raw mode, or nil when it is not a terminal.
    static func withRawInput<T>(_ body: () -> T) -> T? {
        var original = termios()
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = rawMode(original)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        return body()
    }

    static func rawMode(_ original: termios) -> termios {
        var raw = original
        // ISIG too: Ctrl-C arrives as a key and cancels, so the terminal is
        // always put back.
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        setControl(&raw, VMIN, 1)
        setControl(&raw, VTIME, 0)
        return raw
    }

    static func setControl(_ term: inout termios, _ index: Int32, _ value: cc_t) {
        withUnsafeMutableBytes(of: &term.c_cc) { bytes in bytes[Int(index)] = value }
    }

    static func readKey() -> Key {
        var byte: UInt8 = 0
        guard read(STDIN_FILENO, &byte, 1) == 1 else { return .escape }
        switch byte {
        case 0x0D, 0x0A: return .enter
        case UInt8(ascii: "k"): return .up
        case UInt8(ascii: "j"): return .down
        case UInt8(ascii: "q"), 0x03: return .escape
        case UInt8(ascii: "1")...UInt8(ascii: "9"): return .digit(Int(byte - UInt8(ascii: "0")))
        case 0x1B:
            // An arrow is ESC [ A/B; a lone ESC has nothing after it.
            var pending = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 50) == 1 else { return .escape }
            var rest: [UInt8] = [0, 0]
            let count = read(STDIN_FILENO, &rest, 2)
            guard count == 2, rest[0] == UInt8(ascii: "[") || rest[0] == UInt8(ascii: "O") else { return .escape }
            switch rest[1] {
            case UInt8(ascii: "A"): return .up
            case UInt8(ascii: "B"): return .down
            default: return .other
            }
        default: return .other
        }
    }
}

/// Restarting the apps `rv mcp add` changed, only those already open, and
/// only after the person presses ⏎. Command-line hosts (Claude Code,
/// Codex, OpenCode, Gemini) pick the change up in their next session.
struct MCPAppRestarter: Sendable {
    /// The open apps among `hosts`.
    var running: @Sendable ([MCPHost]) -> [MCPHost]
    /// Restarts `hosts`; returns the ones that did not come back.
    var restart: @Sendable ([MCPHost]) -> [MCPHost]

    static let none = MCPAppRestarter(running: { _ in [] }, restart: { $0 })

    /// The macOS application name of a desktop host.
    static func appName(_ host: MCPHost) -> String? {
        switch host {
        case .claudeDesktop: "Claude"
        case .cursor: "Cursor"
        case .windsurf: "Windsurf"
        case .antigravity: "Antigravity"
        case .vscode: "Visual Studio Code"
        case .claudeCode, .codex, .opencode, .gemini, .muse: nil
        }
    }

    /// The process name `pgrep -x` matches for `appName`.
    static func processName(_ host: MCPHost) -> String? {
        host == .vscode ? "Code" : appName(host)
    }

    #if os(macOS)
    static let live = MCPAppRestarter(
        running: { hosts in hosts.filter { host in processName(host).map(isRunning) ?? false } },
        restart: { hosts in
            hosts.filter { host in
                guard let app = appName(host), let process = processName(host) else { return true }
                _ = run("/usr/bin/osascript", ["-e", "tell application \"\(app)\" to quit"])
                for _ in 0..<60 where isRunning(process) { usleep(250_000) }
                guard isRunning(process) == false else { return true }
                return run("/usr/bin/open", ["-a", app]) == false
            }
        })

    static func isRunning(_ process: String) -> Bool {
        run("/usr/bin/pgrep", ["-xq", process])
    }

    static func run(_ path: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }
    #else
    static let live = none
    #endif
}
