import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Ctrl-C while a box starts. Without this, the first Ctrl-C killed rv and
/// the start went on without it: a box mounted over the folder with nobody
/// at it. Now rv notes it, finishes the step it is in, and stops cleanly
/// (`WorkspaceTerminalSession` closes a box this start opened). A download
/// stops at once (the helper gets the same Ctrl-C) and keeps what arrived.
struct BoxStartInterrupt {
    private let seen: Locked<Bool>
    private let source: any DispatchSourceSignal

    /// `onInterrupt` runs once, on the first Ctrl-C, so the screen can say
    /// the start is stopping while the step in hand finishes.
    static func begin(onInterrupt: @escaping @Sendable () -> Void = {}) -> BoxStartInterrupt {
        let seen = Locked(false)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            let first = seen.withLock { seen -> Bool in
                defer { seen = true }
                return seen == false
            }
            if first { onInterrupt() }
        }
        source.resume()
        // A handler that does nothing, not SIG_IGN: an ignored signal stays
        // ignored in every child, and the download helper must still stop
        // on this Ctrl-C. A caught one goes back to default across exec.
        signal(SIGINT) { _ in }
        return BoxStartInterrupt(seen: seen, source: source)
    }

    var happened: Bool { seen.value }

    /// Ctrl-C behaves as before again. Safe to call more than once.
    func end() {
        guard source.isCancelled == false else { return }
        source.cancel()
        signal(SIGINT, SIG_DFL)
    }
}

/// The words for a start that stopped before the agent ran.
enum BoxImageAgain {
    /// The spinner's words once Ctrl-C was pressed.
    static let stopping = "Stopping the box start"

    /// The spinner's words when the box's start takes long: the usual
    /// cause is a macOS window (Keychain, password) nobody has seen.
    /// The Box row once a start waits past `slowLaunchAfter`: most often a
    /// macOS window (Keychain, a password) wants an answer.
    static func slowLaunchRow(_ boxWord: String) -> InkLiveRow {
        InkLiveRow(
            "starting the \(boxWord)", right: "waiting on a Mac window?", rightWarns: true,
            under: "If a Mac window asks to use rv's keys, choose Always Allow.", underWarns: true)
    }
    static let slowLaunchAfter = 8.0

    /// Whether macOS shows a window asking for a password or a Keychain
    /// answer now: its `SecurityAgent` runs only while one is up. The slow
    /// row says "waiting on a Mac window?" only then (23 Dec 2026: Chris
    /// saw it in yellow on every slow start with no window anywhere).
    static func macWindowAsks() -> Bool {
        #if os(macOS)
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return false }
        var name = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(min(Int(count), pids.count)) where pid > 1 {
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
            if String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == "SecurityAgent" {
                return true
            }
        }
        return false
        #else
        return false
        #endif
    }

    /// The command that starts this box again: `rv claude`, or `rv box`.
    static func command(agent: String?, presentation: BoxPresentation) -> String {
        if case .frontDoor = presentation, let agent { return "rv \(agent)" }
        return agent.map { "rv box \($0)" } ?? "rv box"
    }

    /// Ctrl-C before the launch: nothing started; a download keeps what
    /// arrived.
    static func interrupted(_ progress: BoxImageProgress?, again: String) -> BoxRefusal {
        if let progress, progress.done > 0, progress.asset != nil, progress.unpacking == false {
            return BoxRefusal(
                why: "Stopped. Nothing started.",
                fix: "the download keeps its \(BoxImageWords.amount(done: progress.done, total: progress.total)); pick it up: \(again)",
                exitCode: 130)
        }
        return BoxRefusal(why: "Stopped. Nothing started.", fix: "start it again: \(again)", exitCode: 130)
    }

    /// Ctrl-C during the launch, once the box was shut again.
    static func stoppedText(project: String, home: String?, closed: Bool) -> String {
        let place = DisplayedText.field(BoxPlan.displayPath(project, home: home))
        if closed { return "\(CommandVocabulary.Glyph.stopped.rawValue) Stopped. Nothing started; \(place) is as it was.\n" }
        return "\(CommandVocabulary.Glyph.stopped.rawValue) Stopped before the agent started.\n"
            + "  \(CommandVocabulary.Glyph.next.rawValue) the box keeps its earlier work: rv box done\n"
    }
}

#if os(macOS)
/// A box whose last session can't come back on its own (its volume went
/// with a logout or restart) is sorted out before anything downloads, and
/// rv offers the fix itself instead of naming a command (B25).
enum BoxRecoveryOffer {
    static func settle(project: String, line: InkLiveLine) async throws {
        guard case .blocked(let block) = WorkspaceHosts.inspect(project: project) else { return }
        let palette = BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())
        let ink = Ink(palette)
        let home = BoxRun.passwdHome().flatMap { BoxRun.canonical($0.rawValue) }
        let shown = DisplayedText.field(BoxPlan.displayPath(project, home: home))
        let typed = BoxPlan.shellPath(project, home: home)
        // A box rv lost track of (its host died without an end) settles
        // the same way once no helper serves it: `abandon` checks that.
        guard block.reason == .missingVolume || block.reason == .ambiguousOwnership else {
            line.stop()
            try BoxRun.refuse(BoxStartFailure.refusal("recovery blocked: \(block.reason.rawValue)"))
        }
        line.say(BoxInk.paint(
            "\(CommandVocabulary.Glyph.watched.rawValue) \(shown)'s last box "
                + (block.reason == .missingVolume ? "lost its disk in a logout or restart.\n" : "stopped without closing.\n")
                + "  " + ink.detail("Its last changes are safe in a disk image. Your folder is as it was before that box.") + "\n",
            palette: palette))
        let atTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        guard atTerminal else {
            line.stop()
            try BoxRun.refuse(BoxRefusal(
                why: "\(shown) is waiting on a box that lost its disk.",
                fix: "put the folder back and keep the old changes in a disk image: rv box close \(typed)"))
        }
        // A question and its typed answer: the steps above can't fold now.
        line.pause()
        FileHandle.standardError.write(Data("  Put \(shown) back and start a fresh box? [Y/n] ".utf8))
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer.isEmpty || answer == "y" || answer == "yes" else {
            line.stop()
            try BoxRun.refuse(BoxRefusal(
                why: "Not started: \(shown) is still waiting on that box.",
                fix: "when you're ready: rv box close \(typed)"))
        }
        _ = try await OwnerConfirmation.require(
            "put \(shown) back as it was and keep the old box's changes in a disk image")
        let started = ContinuousClock.now
        switch WorkspaceHosts.abandon(project: project) {
        case .abandoned(let report):
            var text = ink.doneLine("Put \(shown) back", seconds: BoxRun.seconds(since: started)) + "\n"
            if let image = report.retainedImage {
                text += "  " + ink.detail("the old box's changes: \(DisplayedText.field(image))") + "\n"
            }
            line.say(text)
            line.resume(BoxFrontDoorLines.startingText)
        case .refused, .failed:
            line.stop()
            try BoxRun.refuse(BoxRefusal(
                why: "rv could not put \(shown) back on its own.", fix: "see what rv found: rv doctor"))
        }
    }
}
#endif

/// Moves to the start of a clean line whether or not the cursor was at the
/// left edge, without a blank line when it was: a full row of spaces wraps
/// only from mid-line (a terminal holds the wrap at the last column), then
/// a carriage return and erase. zsh's prompt does the same.
enum BoxFreshLine {
    static func text(columns: Int) -> String {
        guard columns > 0 else { return "\n" }
        return String(repeating: " ", count: columns) + "\r\u{1B}[K"
    }
}
