#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The host half of a joining agent's way home (``BoxSeatExport`` is the
/// guest half): each `<seat>.bundle` the holder left beside the VM's disks
/// is fetched into your repository as the seat's branch, `rv/<seat>`.
///
/// The bundle comes from the VM and is untrusted. rv writes exactly one
/// ref per bundle, `refs/heads/rv/<seat>`, and nothing else: no
/// `FETCH_HEAD`, no tags, no hooks, no automatic gc, every object checked
/// (`fsckObjects`). The branch only moves forward; when yours went
/// elsewhere, or is checked out, the work lands on the next free name,
/// `rv/<seat>-2` and on. git refuses to fetch into the branch that is
/// checked out, so your HEAD, index and working tree are never touched.
/// A bundle that does not come home stays where it is and says so.
package enum BoxSeatHomecoming {
    package enum Outcome: Equatable, Sendable {
        /// The seat's work is the branch `branch` in the repository.
        case brought(seat: String, branch: String)
        /// It stayed beside the VM's disks at `bundle`; `why` is shown.
        case kept(seat: String, bundle: String, why: String)
    }

    /// Names past `rv/<seat>` tried before the bundle is kept.
    static let maxAlternateNames = 9

    /// The branches to try, in order.
    package static func candidateBranches(seat: String) -> [String] {
        guard BoxAgentSeat.isSeatName(seat) else { return [] }
        return ["rv/\(seat)"] + (2...(maxAlternateNames + 1)).map { "rv/\(seat)-\($0)" }
    }

    /// git argv (after the executable) that fetches `bundle`'s seat ref
    /// into `branch` of the repository at `repository`, fast-forward only.
    package static func fetchArguments(repository: String, bundle: String, seat: String, branch: String) -> [String]? {
        guard BoxAgentSeat.isSeatName(seat), branch == "rv/\(seat)" || branch.hasPrefix("rv/\(seat)-"),
            repository.hasPrefix("/"), bundle.hasPrefix("/")
        else { return nil }
        // `url.<base>.insteadOf` in your git settings can rewrite any path,
        // the bundle's too. git takes the longest match: this one, the whole
        // path, rewrites it to itself. `-c` ends a name at its first "=", so
        // a path holding one goes without.
        let itself = bundle.contains("=") ? [] : ["-c", "url.\(bundle).insteadOf=\(bundle)"]
        return safeConfig(repository) + itself + [
            "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules",
            "--no-auto-gc", "--", bundle, "\(BoxSeatExport.homeRef(seat: seat)):refs/heads/\(branch)",
        ]
    }

    /// git argv (after the executable) that names what `branch` points at,
    /// failing when it does not exist.
    static func revParseArguments(repository: String, branch: String) -> [String] {
        safeConfig(repository) + ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]
    }

    private static func safeConfig(_ repository: String) -> [String] {
        [
            "-C", repository, "-c", "core.hooksPath=/dev/null", "-c", "transfer.fsckObjects=true",
            "-c", "fetch.fsckObjects=true", "-c", "gc.auto=0", "-c", "maintenance.auto=false",
            "-c", "core.fsmonitor=false",
        ]
    }

    /// Seat names of the bundles waiting in `layout`, sorted. Anything else
    /// in the folder is left alone.
    package static func waiting(layout: BoxProjectVMLayout) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.seatBundles)) ?? []
        return names.compactMap { name -> String? in
            guard name.hasSuffix(".bundle") else { return nil }
            let seat = String(name.dropLast(".bundle".count))
            return BoxAgentSeat.isSeatName(seat) ? seat : nil
        }.sorted()
    }

    /// Brings every waiting bundle into the repository at `repository` (the
    /// real project, never the box copy). `git` is the git executable.
    package static func bringHome(layout: BoxProjectVMLayout, repository: String, git: String) -> [Outcome] {
        waiting(layout: layout).compactMap { seat in
            guard let bundle = layout.seatBundle(seat) else { return nil }
            return bringHome(seat: seat, bundle: bundle, repository: repository, git: git)
        }
    }

    static func bringHome(seat: String, bundle: String, repository: String, git: String) -> Outcome {
        var info = stat()
        guard lstat(bundle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            return .kept(seat: seat, bundle: bundle, why: "the bundle is not a plain file of yours")
        }
        guard FileManager.default.fileExists(atPath: repository + "/.git") else {
            return .kept(seat: seat, bundle: bundle, why: "\(repository) is not a git repository")
        }
        for branch in candidateBranches(seat: seat) {
            guard let arguments = fetchArguments(repository: repository, bundle: bundle, seat: seat, branch: branch)
            else { continue }
            if run(git, arguments) == 0 {
                unlink(bundle)
                return .brought(seat: seat, branch: branch)
            }
            // A branch that does not exist could not be made: no other name
            // fares better (the bundle or the repository is the problem).
            if run(git, revParseArguments(repository: repository, branch: branch)) != 0 { break }
        }
        return .kept(seat: seat, bundle: bundle, why: "git did not take it as a new rv/ branch")
    }

    /// Exit status of `executable arguments`, output discarded; -1 when it
    /// could not run.
    static func run(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        // No prompt and no system config. Your global one is read (it may name
        // the repository as a `safe.directory`); see `fetchArguments`.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment.removeValue(forKey: "GIT_DIR")
        environment.removeValue(forKey: "GIT_WORK_TREE")
        environment.removeValue(forKey: "GIT_INDEX_FILE")
        process.environment = environment
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// The line for one outcome.
    package static func line(_ outcome: Outcome) -> String {
        switch outcome {
        case .brought(let seat, let branch):
            "✓ \(seat)'s work is the branch \(branch) in your repo · git log \(branch)"
        case .kept(let seat, let bundle, let why):
            "! \(seat)'s work stayed in its bundle (\(why)) · \(bundle)"
        }
    }
}

/// The project's shared box as rv's commands see it from the Mac: who is
/// in it (``BoxSeatRoster``) and its joining agents' work waiting to come
/// home.
package enum BoxSharedBox {
    /// The live roster of `project`'s box under rv's config directory; nil
    /// when no holder holds it now (no file, another schema, or a holder
    /// process that is gone).
    package static func roster(configDirectory: URL, project: String) -> BoxSeatRoster? {
        guard let layout = BoxVMHomecoming.layout(configDirectory: configDirectory, workspace: project),
            let data = BoxFileRead.contents(layout.seatRoster, limit: 1 << 20),
            let roster = try? JSONDecoder().decode(BoxSeatRoster.self, from: data).checked(),
            kill(roster.holderPID, 0) == 0
        else { return nil }
        return roster
    }

    /// Fetches every joining agent's bundle of `project`'s box into the
    /// repository at `repository` (the real project, wherever it is while
    /// the box is open). Nothing when no bundle waits.
    package static func bringSeatsHome(
        configDirectory: URL, project: String, repository: String, git: String
    ) -> [BoxSeatHomecoming.Outcome] {
        guard let layout = BoxVMHomecoming.layout(configDirectory: configDirectory, workspace: project) else { return [] }
        return BoxSeatHomecoming.bringHome(layout: layout, repository: repository, git: git)
    }

    /// Whether any joining agent's bundle waits for `project`.
    package static func hasWaitingSeats(configDirectory: URL, project: String) -> Bool {
        guard let layout = BoxVMHomecoming.layout(configDirectory: configDirectory, workspace: project) else { return false }
        return !BoxSeatHomecoming.waiting(layout: layout).isEmpty
    }
}
