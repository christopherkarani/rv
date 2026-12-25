#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVEngine
import Synchronization

/// Looks through the folders a command prints from, nearest files first,
/// for a known secret file it would print.
struct SecretFolderLook {
    enum Found: Equatable {
        case nothing
        case secret(path: String, rule: SecretPathRule)
        /// Time ran out, or rvd may not open the folder.
        case unfinished(folder: String)
    }

    /// Folders with other people's code or a tool's own files. A secret of
    /// this project is not there, and they hold most of a project's files.
    private static let skipped: Set<String> = [
        ".git", ".hg", ".svn", ".jj", "node_modules", "bower_components", "jspm_packages", ".yarn", ".pnpm-store",
        "site-packages", "dist-packages", "__pycache__", ".tox", ".nox", ".mypy_cache", ".build", "DerivedData", "Pods",
        "Carthage", ".gradle", ".m2", ".cargo", ".rustup", ".npm",
    ]
    /// The system's own.
    private static let systemFolders: Set<String> = [
        "/usr", "/bin", "/sbin", "/lib", "/lib64", "/System", "/proc", "/sys", "/dev", "/nix", "/boot",
    ]
    /// Names secret files have. A list that takes none of them (`find .
    /// -name '*.py'`) needs no look.
    private static let names = [
        ".env", ".env.local", ".env.production", ".env.development", ".env.staging", ".env.test", ".env.prod", ".env.dev",
        ".env.bak", ".env.backup", ".env.old", ".env.json", ".env.js", ".env.sh", ".env.yml", ".env.yaml", ".npmrc", ".pypirc",
        ".netrc", ".git-credentials", "id_rsa", "id_ed25519", "id_ecdsa", "credentials", "org-key.private", "config",
        "config.json", "auth.json", ".credentials.json", "hosts.yml",
    ]
    private static let largestFile = 1 << 20
    /// CPU time for one command's look. Only tests set it, so that a busy
    /// machine and what is in its `/tmp` do not decide what they check.
    @TaskLocal static var allowance: Duration = .seconds(3)

    private let secretPaths: SecretPathDecider
    private let budget: CheckBudget
    private var patterns: PatternBudget
    /// The last names of the catalog's rules: only these are worth asking
    /// the catalog about.
    private let lastNames: Set<String>

    /// A look that began on one thread ends there: its budget counts that
    /// thread's time.
    init(secretPaths: SecretPathDecider, cpu: Duration = allowance, deadline: ContinuousClock.Instant = SecretFolderLook.deadline()) {
        self.secretPaths = secretPaths
        budget = CheckBudget(cpu: cpu, wallDeadline: deadline)
        patterns = PatternBudget(hardDeadline: deadline)
        lastNames = Set(secretPaths.catalog.rules.compactMap { rule in
            switch rule.kind {
            case .basename(let name): name.lowercased()
            case .homeSuffix(let parts), .hostAuth(let parts): parts.last?.lowercased()
            case .envVariant: nil
            }
        })
    }

    /// When a look must be over.
    static func deadline() -> ContinuousClock.Instant {
        CheckBudget.wallBackstop(fallback: allowance + .seconds(2)).advanced(by: .seconds(-1))
    }

    /// Looks running now, those that nobody waits for any more included.
    /// Past this many the disk is not answering, and no more are begun.
    private static let mostRunning = 16
    private static let running = Mutex(0)

    /// `find`, on a thread of its own. The budget is read between folders,
    /// and one call to the disk can wait for minutes (a disk that is gone,
    /// a macOS privacy question nobody has answered); the agent's command
    /// must not wait with it.
    static func find(
        in prints: [FolderPrint], secretPaths: SecretPathDecider, cpu: Duration = allowance,
        deadline: ContinuousClock.Instant = SecretFolderLook.deadline(),
        looking: @escaping @Sendable (inout SecretFolderLook, [FolderPrint]) -> Found = { look, prints in look.find(in: prints) }
    ) -> Found {
        let prints = prints.filter(isWorthALook)
        guard let first = prints.first else { return .nothing }
        // An earlier look of this command used up its time.
        guard deadline > .now else { return .unfinished(folder: first.files.folder) }
        let begins = running.withLock { count in
            guard count < mostRunning else { return false }
            count += 1
            return true
        }
        guard begins else { return .unfinished(folder: first.files.folder) }
        let answer = OneShot<Found>()
        let thread = Thread {
            var look = SecretFolderLook(secretPaths: secretPaths, cpu: cpu, deadline: deadline)
            answer.fill(looking(&look, prints))
            running.withLock { $0 -= 1 }
        }
        thread.name = "rv secret folder look"
        thread.qualityOfService = .userInitiated
        thread.start()
        // A little more than the deadline, so that a look that notices it
        // itself is the one that says so.
        let left = max(.zero, deadline - .now) + .milliseconds(100)
        return answer.wait(until: .now() + left / .seconds(1)) ?? .unfinished(folder: first.files.folder)
    }

    private static func isWorthALook(_ print: FolderPrint) -> Bool {
        print.files.isOneFolder || names.contains(where: print.files.mayTake)
    }

    mutating func find(in prints: [FolderPrint]) -> Found {
        for print in prints where Self.isWorthALook(print) {
            let found = find(in: print)
            guard found == .nothing else { return found }
        }
        return .nothing
    }

    // MARK: The walk

    private struct Folder {
        var path: String
        /// From the folder the walk began in, with a `/` at its end.
        var below: String
        /// 1: the folder the walk began in.
        var level: Int
        /// The rule that covers all of it: `~/.ssh`.
        var rule: SecretPathRule?
    }

    private mutating func find(in print: FolderPrint) -> Found {
        let files = print.files
        if Self.systemFolders.contains(where: { files.folder == $0 || files.folder.hasPrefix($0 + "/") }) { return .nothing }
        let records: GitRecords? = switch files.git {
        case .all: nil
        case .notIgnoredBelow: GitRecords(from: files.folder)
        case .notIgnored, .onlyIgnored, .tracked: GitRecords(of: files.folder, home: secretPaths.home?.rawValue)
        }
        var folders = [Folder(path: files.folder == "/" ? "" : files.folder, below: "", level: 1, rule: nil)]
        var entered: Set<String> = [files.folder]
        var next = 0
        while next < folders.count {
            guard budget.inTime else { return .unfinished(folder: files.folder) }
            let folder = folders[next]
            next += 1
            let entries: [FolderEntry]
            do {
                entries = try FolderEntry.all(in: folder.path.isEmpty ? "/" : folder.path)
            } catch {
                // The agent can't read what is closed to it either. Only a
                // folder closed to rvd alone (macOS privacy) is not known.
                if next == 1, error.code == EPERM { return .unfinished(folder: files.folder) }
                continue
            }
            if entries.contains(where: { $0.name == "CACHEDIR.TAG" }) { continue }
            for entry in entries {
                let path = folder.path + "/" + entry.name
                var target = path
                var kind = entry.kind
                if kind == .link {
                    guard files.links != .leftOut, let real = realPath(path) else { continue }
                    (target, kind) = (real.path, real.kind)
                    if kind == .folder, files.links != .followed || entered.insert(target).inserted == false { continue }
                }
                let isNamed = lastNames.contains(entry.name.lowercased()) || entry.name.lowercased().hasPrefix(".env.")
                if kind == .folder {
                    guard Self.skipped.contains(entry.name) == false, Self.systemFolders.contains(path) == false,
                          files.enters(folder.below + entry.name, level: folder.level)
                    else { continue }
                    let rule = isNamed || target != path ? secretPaths.catalog.firstMatch(of: target).flatMap { $0.coversFolder ? $0 : nil } : nil
                    folders.append(Folder(
                        path: target, below: folder.below + entry.name + "/", level: folder.level + 1, rule: rule ?? folder.rule))
                } else if isNamed || folder.rule != nil || target != path {
                    guard let rule = rule(for: path, target: target),
                          files.takes(folder.below + entry.name, isLink: entry.kind == .link),
                          records?.allows(path, files.git) ?? true,
                          printsSecret(print, path: target, below: folder.below + entry.name, isRegular: kind == .file)
                    else { continue }
                    return .secret(path: path, rule: rule)
                }
            }
        }
        return .nothing
    }

    /// The rule for a file, unless the owner said agents may read it, or it
    /// is one of rv's logs, which `cat` may print too.
    private func rule(for path: String, target: String) -> SecretPathRule? {
        if isReadableLog(path), target == path { return nil }
        return secretPaths.filePathHit(path)?.rule ?? (target == path ? nil : secretPaths.filePathHit(target)?.rule)
    }

    private func isReadableLog(_ path: String) -> Bool {
        guard let folder = secretPaths.home.map({ $0.rawValue + "/.config/rv/" }), path.hasPrefix(folder) else { return false }
        return SecretPathGuard.isReadableRVConfigName(String(path.dropFirst(folder.count)))
    }

    // MARK: What it prints

    private mutating func printsSecret(_ print: FolderPrint, path: String, below: String, isRegular: Bool) -> Bool {
        // A pipe (1Password's `.env`) hands out its secrets once and asks
        // first, so rv leaves it closed: only all of it is known to print.
        guard isRegular, let text = Self.text(of: path) else { return isRegular == false && print.printsWholeFiles }
        guard print.holds(text, at: below, budget: &patterns) else { return false }
        return print.printed(of: text, at: below, budget: &patterns).contains { line in
            SecretFileLine.shows(SecretFileLine.values(in: line.from), in: line.text)
        }
    }

    /// The first part of the file. Nil when there is nothing to read there,
    /// for the agent as for rv.
    static func text(of path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        do {
            return String(decoding: try handle.read(upToCount: largestFile) ?? Data(), as: UTF8.self)
        } catch {
            // swallow: a file rv opened and can't read gives the agent nothing either.
            return nil
        }
    }

    /// Where a link leads and what is there: a pipe behind a link hangs a
    /// reader like any other.
    private func realPath(_ path: String) -> (path: String, kind: FolderEntry.Kind)? {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var info = stat()
        // unsafe: stat gets a String argument as a C string and a pointer to a local (`info`), both alive for the call.
        guard unsafe stat(real, &info) == 0 else { return nil }
        return (real, FolderEntry.Kind(info))
    }
}

extension SecretPathRule {
    /// A rule about a place in the home folder covers what is in it; a
    /// folder that is only called `credentials` or `.env` is no secret.
    fileprivate var coversFolder: Bool {
        switch kind {
        case .homeSuffix, .hostAuth: true
        case .basename, .envVariant: false
        }
    }
}

/// One name in a folder, as `readdir` gives it.
struct FolderEntry {
    enum Kind { case file, folder, link, other }
    var name: String
    var kind: Kind

    struct Failure: Error { var code: Int32 }

    static func all(in folder: String) throws(Failure) -> [FolderEntry] {
        // unsafe: opendir gets a String argument as a C string that lives for the call; the stream is closed on
        // every way out; readdir's record is read before the next call, and its name ends in a zero byte.
        guard let stream = unsafe opendir(folder) else { throw Failure(code: errno) }
        defer { unsafe closedir(stream) }
        var entries: [FolderEntry] = []
        while let record = unsafe readdir(stream) {
            let name = unsafe withUnsafePointer(to: &record.pointee.d_name) { field in
                unsafe field.withMemoryRebound(to: CChar.self, capacity: 1) { unsafe String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let kind = unsafe Kind(record.pointee.d_type) ?? Kind(at: folder + "/" + name)
            if let kind { entries.append(FolderEntry(name: name, kind: kind)) }
        }
        return entries
    }
}

extension FolderEntry.Kind {
    /// Nil: this file system leaves the kind out of its records.
    fileprivate init?(_ type: UInt8) {
        switch Int(type) {
        case Int(DT_DIR): self = .folder
        case Int(DT_REG): self = .file
        case Int(DT_LNK): self = .link
        case Int(DT_UNKNOWN): return nil
        default: self = .other
        }
    }

    fileprivate init?(at path: String) {
        var info = stat()
        // unsafe: lstat gets a String argument as a C string and a pointer to a local (`info`), both alive for the call.
        guard unsafe lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    fileprivate init(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: self = .folder
        case S_IFREG: self = .file
        case S_IFLNK: self = .link
        default: self = .other
        }
    }
}
