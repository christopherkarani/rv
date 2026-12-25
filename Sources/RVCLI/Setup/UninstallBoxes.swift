import Foundation
import RVDomain
import RVPolicy
import RVIsolation
import RVTheme

/// A box still open when rv is about to be removed: its agent may still be
/// working, and its changes have not been brought home. Uninstall asks once
/// before touching anything; the default (and every non-terminal run) is
/// to stop and remove nothing.
enum UninstallBoxes {
    struct Open: Equatable, Sendable {
        var project: String
    }

    /// Boxes a live workspace host holds now.
    static func open(home: HomeDirectory) -> [Open] {
        BoxRun.listings(home: home).filter { $0.state == .open }.map { Open(project: $0.project) }
    }

    /// `◐ Your box in ~/rv is still open` and how to bring it home.
    static func warning(_ boxes: [Open], home: String, ink: Ink) -> [String] {
        boxes.flatMap { box -> [String] in
            [
                "\(ink.watched) Your box in \(SetupScreenWords.tilde(box.project, home: home)) is still open",
                "  \(ink.detail("Bring its changes home first:")) \(ink.command("rv box done"))",
            ]
        }
    }

    static func refusal(ink: Ink) -> String {
        "\(ink.stopped) rv is still here: a box is open, so nothing was removed\n"
    }

    /// Closes each box as `rv box close` does: its agents end, its work
    /// lands, its VM stops. False when any could not be closed: rv is then
    /// not removed.
    static func close(_ boxes: [Open], home: HomeDirectory) -> Bool {
        boxes.allSatisfy { close($0.project, home: home) == nil }
    }

    /// Why `project`'s box can't close. Nil when it did, or was closed.
    static func close(_ project: String, home: HomeDirectory) -> String? {
        guard let box = BoxRun.listings(home: home).first(where: { $0.project == project }),
            case .failed(let why) = BoxCloseRun.close(
                box, now: Date(), configDirectory: RVPolicyPaths.configDirectory(home: home))
        else { return nil }
        return "its box didn't close (\(why))"
    }
}

/// Linux: a box works on a copy, so there is no folder to bring home. What
/// is said is that the box is closed, and where work it did still is.
extension UninstallScreen {
    mutating func boxesStarting(_ count: Int) {
        steps.begin(count == 1 ? "Closing a box" : "Closing \(count) boxes")
    }

    /// `✓ 1 box  ~/code/app's is closed`.
    mutating func boxesClosed(_ projects: [String], home: String) {
        let words = projects.count == 1 ? "1 box" : "\(projects.count) boxes"
        let detail = projects.count == 1 ? "\(Self.shown(projects[0], home: home))'s is closed" : "closed"
        steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: detail) }
        took(.parked)
    }

    /// A box's work that rv will not delete, by where it is.
    mutating func boxWorkLeft(_ copies: [ProjectCopyLeft], home: String) {
        for copy in copies {
            let project = copy.project.map { Self.shown($0, home: home) } ?? "its project"
            steps.detail("\(Self.shown(copy.path, home: home)) stays: a box's work that may not be in \(project)")
        }
    }

    /// A box that can't be closed: nothing else is touched.
    mutating func boxStuck(_ project: String, why: String, home: String) {
        steps.finish(minimum: 0) { _ in .stopped("Couldn't close \(Self.shown(project, home: home))'s box") }
        steps.detail(why)
        steps.line()
        steps.line(steps.margin + ink.name("rv is still on \(SetupScreenWords.machine). Nothing was removed."))
        steps.line(ink.hint("See what is wrong, then try again:", command: "rv doctor"))
    }

    private static func shown(_ path: String, home: String) -> String {
        DisplayedText.field(SetupScreenWords.tilde(path, home: home))
    }
}
