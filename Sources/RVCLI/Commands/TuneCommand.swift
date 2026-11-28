import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVPolicy
import RVTheme

/// `rv tune`: five of this week's judge calls, answered y or n (Everyday
/// Magic, "Tune"). Each answer is kept on this Mac as training data for
/// the judge's next retrain (`TuneLabelStore`).
///
/// It changes nothing rv does: it never touches the judge's mode, its
/// thresholds, policy or packs, and it never talks to rvd or the network.
/// Answering needs a terminal, and an agent's `rv tune` is stopped by
/// `SelfProtectionGuard`, since the answers steer the judge. `--json` and
/// `--export` only read.
struct TuneCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tune",
        abstract: "Teach rv's judge: was rv right to worry?"
    )

    @Flag(name: .long, help: "Print your answers as Laya eval corpus rows (JSONL).")
    var export = false

    @OptionGroup
    var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "tune", format: format)
        let home = try ctx.requireHome()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let store = TuneLabelStore(configDirectory: configDirectory)
        let labels: [TuneLabel]
        switch store.labels() {
        case .success(let read): labels = read
        case .failure: try ctx.fail(TuneScreen.labelsUnreadable(store.file, home: home))
        }
        if export {
            ctx.writeStdout(try TuneExport.jsonl(labels))
            return
        }
        let now = Date()
        let read = TuneRead.evidence(configDirectory: configDirectory, answered: Set(labels.map(\.command)), now: now)
        let calls = TuneSelection.calls(read.evidence, home: home)
        if ctx.explicitRobot {
            let robot = TuneRobot(calls: calls, answered: labels.count, keepsLog: read.keepsLog)
            ctx.writeStdout(try RobotJSON.encode(robot, options: .compactISO8601) + "\n")
            return
        }
        let palette = format.plain || format.noColor
            ? colorOffPalette
            : BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: CLIProcess.environment())
        guard allowsInteractiveAllowOnce(ctx.tty) else {
            ctx.writeStderr(BoxInk.paint(TuneScreen.needsTerminal, palette: palette))
            throw ExitCode(1)
        }
        let screen = TuneScreen(calls: calls, keepsLog: read.keepsLog)
        ctx.writeStdout(BoxInk.paint(screen.heading, palette: palette))
        guard calls.isEmpty == false else { return }
        let outcome = TuneSession.run(
            screen: screen,
            read: { readLine(strippingNewline: true) },
            write: { ctx.writeStdout(BoxInk.paint($0, palette: palette)) },
            save: { call, right in store.append(TuneLabel(call: call, right: right, time: Date(), home: home)) }
        )
        ctx.writeStdout(BoxInk.paint(screen.closing(outcome, file: store.file, home: home), palette: palette))
        if outcome.failed { throw ExitCode(1) }
    }
}

/// One typed answer.
enum TuneAnswer: Equatable {
    /// rv was right to worry.
    case yes
    /// A false alarm.
    case no
    /// Enter or `s`: no answer for this one.
    case skip
    /// `q`, or the end of input (Ctrl-D): stop asking.
    case stop
    case unclear

    init(_ line: String?) {
        guard let line else {
            self = .stop
            return
        }
        switch line.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes": self = .yes
        case "n", "no": self = .no
        case "", "s", "skip": self = .skip
        case "q", "quit": self = .stop
        default: self = .unclear
        }
    }
}

/// The question loop, over injected input and output so tests drive it.
/// Each answer is saved as it is given, so stopping early keeps the
/// answers already typed.
enum TuneSession {
    struct Outcome: Equatable {
        var saved = 0
        /// An answer could not be written; asking stopped there.
        var failed = false
    }

    static func run(
        screen: TuneScreen,
        read: () -> String?,
        write: (String) -> Void,
        save: (TuneCall, Bool) -> Bool
    ) -> Outcome {
        var outcome = Outcome()
        cards: for index in screen.calls.indices {
            write(screen.card(index))
            while true {
                let right: Bool
                switch TuneAnswer(read()) {
                case .yes: right = true
                case .no: right = false
                case .skip: continue cards
                case .stop: break cards
                case .unclear:
                    write(TuneScreen.hint)
                    write(screen.card(index))
                    continue
                }
                guard save(screen.calls[index], right) else {
                    outcome.failed = true
                    break cards
                }
                outcome.saved += 1
                continue cards
            }
        }
        return outcome
    }
}

/// Reads what `rv tune` asks about from the files rvd already wrote. Read-only.
enum TuneRead {
    /// The judge log's tail rv reads: about a week of rows on a busy Mac.
    static let judgeLogTailBytes = 32 * 1024 * 1024

    struct Evidence: Sendable {
        var evidence: TuneEvidence
        /// False when this Mac keeps no decision log, so no commands.
        var keepsLog: Bool
    }

    static func evidence(configDirectory: URL, answered: Set<String>, now: Date) -> Evidence {
        let since = now.addingTimeInterval(-NewsWeek.window)
        let log = DecisionLog(configDirectory: configDirectory)
        let decisions = log.records(since: since, now: now)
        let keepsLog = decisions.isEmpty == false || FileManager.default.fileExists(atPath: log.directory.path)
        let judgeLog = configDirectory.appendingPathComponent("judge-log.jsonl", isDirectory: false)
        let tail: Data
        if case .success(let data?) = OwnerOnlyFile.readTail(judgeLog, maximumBytes: judgeLogTailBytes) {
            tail = data
        } else {
            tail = Data()
        }
        let notes = JudgeNote.parseAll(tail).filter { $0.time >= since.addingTimeInterval(-TuneSelection.pairing) }
        let overrides = AuditLedger(configDirectory: configDirectory).events(
            AuditFilter(since: since, kinds: [AuditEventKind.commandOverride.rawValue]))
        return Evidence(
            evidence: TuneEvidence(decisions: decisions, notes: notes, overrides: overrides, answered: answered),
            keepsLog: keepsLog)
    }
}
