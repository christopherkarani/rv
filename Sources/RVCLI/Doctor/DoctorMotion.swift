import Foundation
import RVTheme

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
        if let line = motion.versionLine { motion.steps.line(line, pause: InkMotion.reportLineNs) }
        motion.steps.begin(proving)
        return motion
    }

    /// A second pass after a fix: the same spinner, new words.
    mutating func again() {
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
        for (index, line) in lines.enumerated() {
            if index == 0, healthy {
                steps.verdict(line)
            } else {
                steps.line(line, pause: InkMotion.reportLineNs)
            }
        }
    }

    /// Ends the spinner with nothing on screen (doctor could not run).
    mutating func abandon() {
        steps.abandon()
    }
}
