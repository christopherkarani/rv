import Foundation
import RVTheme

/// Switches between the version in the bin dir and one on the shelf
/// (bold pass B8, B11): the leaving version goes onto the shelf, the kept
/// one is put in place, its own setup restarts rvd, and a test stop proves
/// it. A failed setup or test stop puts the leaving version back: never
/// switch on a fail.
struct UpgradeSwitch {
    var shelf: VersionShelf
    var current: String
    /// The version's own `rv setup` after the swap, quiet (`RV_FROM_INSTALL=rollback`).
    var setup: () -> Int32
    /// The test stop through the rvd that now answers.
    var proof: () -> SetupProofOutcome

    enum Outcome: Equatable, Sendable {
        /// `target` guards now; `proof` stopped the test command.
        case switched(proof: SetupProofOutcome)
        /// It didn't prove itself, and `current` is back.
        case putBack(why: String)
        /// It didn't prove itself, and `current` couldn't come back either.
        case broken(why: String)
    }

    struct Moved: Equatable, Sendable {
        var seconds: Double
        var setupStatus: Int32
    }

    /// `current` couldn't go on the shelf, so nothing was replaced.
    struct NotStarted: Error {}

    /// Shelves `current`, places `target`, runs its setup. Throws
    /// `NotStarted` while the bin dir is still untouched.
    func move(to target: String) throws -> Moved {
        let started = ContinuousClock.now
        do { try shelf.shelve(current: current) } catch { throw NotStarted() }
        try shelf.place(target)
        let took = started.duration(to: .now)
        let status = setup()
        return Moved(seconds: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18, setupStatus: status)
    }

    /// The test stop after a move, and the way back when it fails.
    func prove(_ moved: Moved, target: String) -> (Outcome, proof: SetupProofOutcome?) {
        let why: String
        var answer: SetupProofOutcome?
        if moved.setupStatus != 0 {
            why = "\(target)'s rvd didn't answer"
        } else {
            let outcome = proof()
            answer = outcome
            switch outcome {
            case .stopped:
                shelf.prune(current: target)
                return (.switched(proof: outcome), outcome)
            case .letThrough: why = "\(target) let the test stop through"
            case .noAnswer: why = "\(target)'s rvd didn't answer the test stop"
            }
        }
        do {
            try shelf.place(current)
            guard setup() == 0 else { return (.broken(why: why), answer) }
            shelf.drop(current)
            return (.putBack(why: why), answer)
        } catch {
            return (.broken(why: why), answer)
        }
    }
}

/// `rv upgrade --undo`, `rv upgrade` (forward to a kept version) and
/// `rv upgrade --list`, as the bold pass draws them.
struct UpgradeScreen {
    var ink: Ink
    var width = 66

    func header(from: String, to: String, pill: Verdict? = nil) -> String {
        ink.header("upgrade", pill: pill, note: "\(from) → \(to)", right: "nothing to download", width: width)
    }

    /// `On this Mac`, the version on first among the kept ones by version.
    func list(current: String, kept: [VersionShelf.Kept], now: Date, calendar: Calendar = .current) -> [String] {
        var rows: [(version: String, line: String)] = []
        rows.append((current, "  " + ink.name(Self.pad(current, 9)) + ink.good("●") + " " + Self.pad("on", 7)
            + ink.detail("the version guarding this Mac")))
        let others = kept.filter { $0.version != current }
        for (index, version) in others.enumerated() {
            let full = others.count >= VersionShelf.keep && index == others.count - 1
            let note = full ? "goes when the next version arrives" : "kept " + Self.since(version.since, now: now, calendar: calendar)
            rows.append((version.version, "  " + Self.pad(version.version, 9) + Self.pad("kept", 9) + ink.detail(note)))
        }
        let ordered = rows.sorted { VersionShelf.isNewer($0.version, than: $1.version) }
        return ["  " + ink.detail("On this Mac")] + ordered.map(\.line)
    }

    static func since(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "since today" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        return days == 1 ? "since yesterday" : "for \(days) days"
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text.padding(toLength: width, withPad: " ", startingAt: 0)
    }
}
