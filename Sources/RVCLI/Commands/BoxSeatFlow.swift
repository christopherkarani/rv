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
/// meets it: a second agent in a project that is not a git repository
/// shares the first one's files; after the run, joining agents' work is
/// fetched into your repository as `rv/<agent>-<n>` branches. Pure words
/// and choices here; `BoxSeatFlow` reads the machine.
enum BoxSeatText {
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

enum BoxSeatFlow {
    /// Before a VM launch. A second agent in a project without git shares
    /// the first one's files, with no question (19 Dec 2026, box ending
    /// choice 11): the Ready row says `with claude, same files`, and the
    /// box ends when the last of them exits.
    static func beforeLaunch(
        project: String, hasGit: Bool, configDirectory: URL, beforeAsking: () -> Void = {}
    ) throws {}

    /// The agents already in this project's box, by name, for the Ready row.
    static func alreadyIn(project: String, configDirectory: URL) -> [String] {
        let seats = BoxSharedBox.roster(configDirectory: configDirectory, project: project)?.seats ?? []
        var names: [String] = []
        for seat in seats where names.contains(seat.agent) == false { names.append(seat.agent) }
        return names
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

    /// Where your own repository is now: the saved tree while a box is
    /// mounted over the project (on the Mac), else the project itself.
    static func realRepository(project: String, home: HomeDirectory) -> String? {
        #if os(Linux)
        return project
        #else
        let boxes = BoxRun.listings(home: home).filter { $0.project == project }
        guard let box = boxes.first else { return project }
        guard boxes.count == 1, box.state == .open,
            let source = BoxHomecomingSource.live(workspace: box.workspace), source.rootsMatch(boxRoot: source.boxRoot)
        else { return nil }
        return source.savedRoot
        #endif
    }

    private static func gitExecutable() -> String? {
        ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }
}
