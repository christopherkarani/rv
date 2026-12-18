import Foundation
import RVDomain
import RVIsolation
import RVPolicy
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A shared box for parallel agents, as `rv claude` / `rv box --linux`
/// meets it: before the start, a second agent in a project that is not a
/// git repository is asked first; after the run, joining agents' work is
/// fetched into your repository as `rv/<agent>-<n>` branches. Pure words
/// and choices here; `BoxSeatFlow` reads the machine.
enum BoxSeatText {
    /// Asked before a second agent shares the files of the running one.
    static func sharedTreeQuestion(running: Int) -> String {
        "! Parallel agents need git: this project is not a git repository, so this agent would work in the same files as the \(running == 1 ? "agent" : "\(running) agents") already in its box.\n  Share them? [y/N] "
    }

    /// Said no, or no terminal to ask at.
    static let sharedTreeRefusal = BoxRefusal(
        why: "Parallel agents need git; this project is not a git repository, and another agent is working in its box.",
        fix: "finish the other agent first, or make the project a repository: git init")

    /// Whether the answer is a yes; anything else is no.
    static func isYes(_ answer: String?) -> Bool {
        guard let answer = answer?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return answer == "y" || answer == "yes"
    }

    /// Joining agents' work that could not come home now.
    static func keptLine(waiting: Bool) -> String? {
        waiting ? "! a joining agent's branch waits beside the box; it comes home after your next box run here" : nil
    }

    /// `rv box list` rows for the agents in one box.
    static func agentRows(_ seats: [BoxSeatRoster.Seat]) -> [String] {
        seats.map { seat in
            let place = seat.branch.map { "worktree \($0)" } ?? "project tree"
            return "    · \(seat.agent) · \(place)\(seat.detached ? " · detached" : "")"
        }
    }
}

#if os(macOS)
enum BoxSeatFlow {
    /// Before a VM launch: when agents already run in this project's box
    /// and the project has no `.git`, asks the owner; no answer, or no, is
    /// a refusal (fail closed).
    static func beforeLaunch(
        project: String, hasGit: Bool, configDirectory: URL, beforeAsking: () -> Void = {}
    ) throws {
        guard !hasGit, let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: project),
            !roster.seats.isEmpty
        else { return }
        beforeAsking()
        guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else { throw BoxSeatText.sharedTreeRefusal }
        FileHandle.standardError.write(Data(BoxSeatText.sharedTreeQuestion(running: roster.seats.count).utf8))
        guard BoxSeatText.isYes(readLine()) else { throw BoxSeatText.sharedTreeRefusal }
    }

    /// After a VM run: every joining agent's bundle goes into the real
    /// repository as its branch. While the box is open the real folder is
    /// the saved tree beside it; a box whose roots don't match the record,
    /// or that is in any state but open, leaves the bundles where they are.
    static func afterRun(project: String, home: HomeDirectory, configDirectory: URL) -> [String] {
        guard BoxSharedBox.hasWaitingSeats(configDirectory: configDirectory, project: project) else { return [] }
        guard let repository = realRepository(project: project, home: home), let git = gitExecutable() else {
            return [BoxSeatText.keptLine(waiting: true)].compactMap { $0 }
        }
        return BoxSharedBox.bringSeatsHome(
            configDirectory: configDirectory, project: project, repository: repository, git: git
        ).map(BoxSeatHomecoming.line)
    }

    /// Where your own repository is now: the saved tree while the box is
    /// open over the project, the project itself when no box is.
    static func realRepository(project: String, home: HomeDirectory) -> String? {
        let boxes = BoxRun.listings(home: home).filter { $0.project == project }
        guard let box = boxes.first else { return project }
        guard boxes.count == 1, box.state == .open,
            let source = BoxHomecomingSource.live(workspace: box.workspace), source.rootsMatch(boxRoot: project)
        else { return nil }
        return source.savedRoot
    }

    private static func gitExecutable() -> String? {
        ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }
}
#endif
