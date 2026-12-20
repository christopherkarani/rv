#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVTheme
import Synchronization

/// `rv doctor` as the approved doctor mockup plays it
/// (https://claude.ai/artifact/T7f8fzW6qynCwJR1B2dDY2): `rv 0.3.2`, then
/// `⠋ Proving rv on this Mac…` while the checks run, then the report one
/// line after another, the verdict shimmering once when all is well. Only
/// for a person at a terminal (`InkMotion.allowed`); otherwise doctor
/// prints the same words at once.
struct DoctorMotion {
    private var steps: InkSteps
    /// The grey `rv 0.3.2` line already on screen, dropped from the report.
    private let versionLine: String?

    /// The spinner's words while the checks run.
    static let proving = "Proving rv on this Mac"
    static let provingAgain = "Proving again"

    /// Starts the motion, or nil when there is none: robot output, a pipe,
    /// CI, `RV_NO_MOTION`. `version` is the glance's version line.
    static func start(palette: Palette?, version: String?) -> DoctorMotion? {
        guard let palette else { return nil }
        let steps = InkSteps.stdout(palette: palette)
        guard steps.animate else { return nil }
        var motion = DoctorMotion(steps: steps, versionLine: version.map { Ink(palette).detail($0) })
        // As in the mockup, no cursor while doctor plays: a resting cursor
        // at the start of each line leaves a mark in an unfocused window.
        DoctorCursor.hide()
        if let line = motion.versionLine { motion.steps.line(line, pause: InkMotion.reportLineNs) }
        motion.steps.begin(proving)
        return motion
    }

    /// A second pass after a fix: the same spinner, new words.
    mutating func again() {
        DoctorCursor.hide()
        steps.begin(Self.provingAgain)
    }

    /// Ends the spinner, never before it has been up its minimum.
    mutating func settle() {
        if steps.stepOpen { steps.finish { _ in .none } }
    }

    /// Ends the spinner and plays `report`, doctor's rendered stdout.
    mutating func reveal(_ report: String, healthy: Bool) {
        settle()
        var lines = report.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        if let versionLine, lines.first == versionLine { lines.removeFirst() }
        // The verdict is the first ✓ line (under the header and its gap).
        let verdictAt = lines.firstIndex { $0.hasPrefix(steps.ink.done) }
        for (index, line) in lines.enumerated() {
            if index == verdictAt, healthy {
                steps.verdict(line)
            } else {
                steps.line(line, pause: InkMotion.reportLineNs)
            }
        }
        DoctorCursor.show()
    }

    /// Gives the cursor back (before a question, or when doctor ends
    /// without a reveal).
    func showCursor() {
        DoctorCursor.show()
    }

    /// Ends the spinner with nothing on screen (doctor could not run).
    mutating func abandon() {
        steps.abandon()
        DoctorCursor.show()
    }
}

/// Hides the terminal's cursor while doctor's motion plays and always gives
/// it back: on `show()`, and when SIGINT, SIGTERM or SIGHUP ends doctor
/// first (the signal then gets its default action, so the exit status is
/// the same as without rv's help).
enum DoctorCursor {
    private static let hideBytes = Data("\u{1B}[?25l".utf8)
    private static let showBytes = Data("\u{1B}[?25h".utf8)
    private static let signals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
    /// The signal sources while the cursor is hidden; nil while shown.
    private static let watching = Mutex<[any DispatchSourceSignal]?>(nil)

    static func hide() {
        watching.withLock { sources in
            guard sources == nil else { return }
            var made: [any DispatchSourceSignal] = []
            for number in signals {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler {
                    FileHandle.standardOutput.write(showBytes)
                    signal(number, SIG_DFL)
                    raise(number)
                }
                source.resume()
                made.append(source)
            }
            sources = made
            FileHandle.standardOutput.write(hideBytes)
        }
    }

    static func show() {
        watching.withLock { sources in
            guard let current = sources else { return }
            FileHandle.standardOutput.write(showBytes)
            for source in current { source.cancel() }
            for number in signals { signal(number, SIG_DFL) }
            sources = nil
        }
    }
}
