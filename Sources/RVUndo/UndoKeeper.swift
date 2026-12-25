#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// Keeps one copy before a destructive command runs. Called on the hook
/// path only for the destructive classes (`UndoPlan`), and bounded by the
/// request's budget: whatever cannot be kept in time, in size or safely
/// is skipped with a note, and the command goes on either way.
public enum UndoKeeper {
    /// Most notes one copy records; the rest are counted.
    static let maxNotes = 5
    /// The longest a keep spends pruning after its copy.
    static let pruneSlice: Duration = .milliseconds(100)

    /// Keeps the copy `request` asks for and returns its manifest (kind
    /// `skipped` with notes when nothing could be kept). Never throws:
    /// a copy is a courtesy, never a reason to block. Outside a
    /// repository nothing is written at all.
    @discardableResult
    public static func keep(
        _ request: UndoRequest, in store: UndoStore, now: Date = Date(),
        git: URL? = UndoGit.locate(), clones: Bool = true, maxBytes: UInt64 = UndoLimits.maxBytes,
        maxEntries: Int = UndoLimits.maxEntries, secrets: SecretPathCatalog = .dayOne,
        temporary: [String] = UndoLimits.temporaryFolders
    ) -> UndoManifest {
        // The request's own deadline when it has one: time spent before
        // this keep started counts.
        let deadline = request.deadline ?? ContinuousClock.now + request.budget
        let id = UndoStore.makeID(now: now)
        var manifest = UndoManifest(
            schema: UndoManifest.schema, id: id, call: request.call ?? id, createdAt: now, host: request.host,
            command: request.command, reason: request.reason, repoRoot: "", kind: .skipped, git: nil, paths: [],
            tally: UndoTally(), notes: [])
        if case .outsidePaths(let paths) = request.target {
            manifest = UndoOutside.keep(
                paths, manifest: manifest, store: store, deadline: deadline, maxBytes: maxBytes,
                maxEntries: maxEntries, clones: clones, secrets: secrets,
                repository: project(from: request.cwd), cwd: request.cwd)
            if manifest.notes != [UndoOutside.nothingReplacedNote] {
                prune(store, now: now, deadline: min(deadline, ContinuousClock.now + pruneSlice))
            }
            return manifest
        }
        if case .losses(let losses) = request.target {
            // A test's home below a temporary folder still is a home.
            let own = (realPath(store.root.deletingLastPathComponent().path) ?? store.root.path) + "/"
            let temporary = temporary.filter { own.hasPrefix($0 + "/") == false }
            let keeper = UndoLossKeeper(
                store: store,
                budget: UndoBudget(maxBytes: maxBytes, maxEntries: maxEntries, deadline: deadline, clones: clones),
                secrets: secrets, temporary: temporary,
                keepUnsaved: { repository in
                    // As before a command rv can't read: any file may go.
                    let copies = [UndoTarget.gitWorkingTree, .gitUntracked].map { target in
                        keep(
                            UndoRequest(
                                target: target, cwd: repository, command: request.command, host: request.host,
                                reason: request.reason, budget: request.budget, deadline: deadline,
                                unread: .anywhere(named: []), call: request.call ?? id),
                            in: store, now: now, git: git, clones: clones, maxBytes: maxBytes, maxEntries: maxEntries,
                            secrets: secrets)
                    }
                    return copies.first { keptWholly($0) == false } ?? copies.first { $0.kind != .skipped } ?? copies[0]
                })
            manifest = keeper.keep(losses, manifest: manifest, cwd: request.cwd)
            if store.needsPruning(after: manifest, now: now) {
                prune(store, now: now, deadline: min(deadline, ContinuousClock.now + pruneSlice))
            }
            return manifest
        }
        guard let root = repositoryRoot(from: request.cwd) else {
            // git never runs in a worktree (its `.git` is a file that names
            // another folder): every file is copied instead.
            if request.target == .gitWorkingTree || request.target == .gitUntracked, request.unread == nil,
                project(from: request.cwd) != nil {
                var files = request
                files.target = .losses(CommandLosses(unplaced: true))
                return keep(
                    files, in: store, now: now, git: git, clones: clones, maxBytes: maxBytes, maxEntries: maxEntries,
                    secrets: secrets, temporary: temporary)
            }
            manifest.notes = [UndoSkip.notInRepository.note]
            return manifest
        }
        manifest.repoRoot = root
        guard ContinuousClock.now < deadline else {
            manifest.notes = [UndoSkip.outOfTime.note]
            return manifest
        }
        let copy: UndoFD
        do throws(UndoSkip) {
            copy = try store.makeCopy(id: id)
        } catch {
            manifest.notes = [error.note]
            return manifest
        }
        let budget = UndoBudget(
            maxBytes: maxBytes, maxEntries: maxEntries, deadline: deadline,
            isSecret: { relative in secrets.firstMatch(of: root + "/" + relative) != nil }, clones: clones)
        var notes: [String] = []
        var nothingUnsaved = false
        switch request.target {
        case .gitWorkingTree:
            nothingUnsaved = keepGit(
                into: &manifest, copy: copy, store: store, root: root, git: git, budget: budget, unread: request.unread,
                clearsFolders: request.unread == nil, notes: &notes)
        case .gitPathspecs(let pathspecs, let source):
            if let skip = UndoPathspecs.problem(
                pathspecs, source: source, cwd: request.cwd, root: root, git: git, deadline: deadline)
            {
                notes.append(skip.note)
            } else {
                nothingUnsaved = keepGit(
                    into: &manifest, copy: copy, store: store, root: root, git: git, budget: budget, isChecked: true,
                    notes: &notes)
            }
        case .gitUntracked:
            nothingUnsaved = keepUntracked(
                into: &manifest, copy: copy, store: store, root: root, git: git, budget: budget, unread: request.unread,
                notes: &notes)
        case .paths(let paths):
            keepPaths(paths, into: &manifest, copy: copy, store: store, root: root, budget: budget, notes: &notes)
        case .gitBranch(let name):
            keepBranch(name, into: &manifest, root: root, git: git, budget: budget, notes: &notes)
        case .outsidePaths, .losses:
            break
        }
        manifest.notes = capped(notes)
        if request.unread != nil { manifest.unread = true }
        if nothingUnsaved {
            // A reset of a clean tree throws nothing away: nothing is
            // recorded, so such resets can never crowd real copies out.
            store.remove(id: id, deadline: deadline)
            manifest.notes = [nothingUnsavedNote]
        } else {
            do {
                try store.writeManifest(manifest, in: copy)
                store.removeSame(as: manifest, deadline: deadline)
            } catch {
                // With no manifest `rv undo` never finds it: nothing is kept.
                store.remove(id: id, deadline: deadline)
                manifest.kind = .skipped
                manifest.notes = capped(notes + [UndoSkip.io(UndoStore.manifestName, errno: EIO).note])
            }
        }
        // Pruning on the hook path is a short slice: what does not fit is
        // left for the next keep or for `rv undo`. A copy, git or files,
        // is only its folder in the store, so pruning touches no repository.
        let pruneDeadline = min(deadline, ContinuousClock.now + pruneSlice)
        prune(store, now: now, deadline: pruneDeadline)
        return manifest
    }

    static let nothingUnsavedNote = "Nothing unsaved here, so there was nothing to keep."

    /// Prunes the store. `rv undo` calls it with no deadline.
    public static func prune(_ store: UndoStore, now: Date = Date(), deadline: ContinuousClock.Instant? = nil) {
        store.prune(now: now, deadline: deadline)
    }

    /// The first `maxNotes` notes, then how many more there were.
    static func capped(_ notes: [String]) -> [String] {
        guard notes.count > maxNotes else { return notes }
        return Array(notes.prefix(maxNotes)) + ["And \(notes.count - maxNotes) more like these."]
    }

    // MARK: Git copies

    /// Returns true when nothing was unsaved (nothing to record). With
    /// `clearsFolders` the command puts every tracked file back, so what
    /// lies in a file's place is lost; no other copy is made of it.
    /// `isChecked`: `UndoRepository.problem` passed a moment ago for this
    /// same command, so only its checks that run no git are made again.
    private static func keepGit(
        into manifest: inout UndoManifest, copy: borrowing UndoFD, store: UndoStore, root: String, git: URL?,
        budget: UndoBudget, unread: UnreadWrites? = nil, clearsFolders: Bool = false, isChecked: Bool = false,
        notes: inout [String]
    ) -> Bool {
        guard let git else { notes.append(UndoSkip.gitUnavailable.note); return false }
        // Every object git writes lands in this copy's own folder; the
        // repository's are only read. No ref is made: the manifest holds
        // the ids, and pruning the copy is removing its folder.
        guard mkdirat(copy.raw, UndoStore.objectsName, 0o700) == 0 else {
            notes.append(UndoSkip.io(UndoStore.objectsName, errno: errno).note)
            return false
        }
        let runner = UndoGit(
            executable: git, repository: root, deadline: budget.deadline,
            objectDirectory: store.objectsDirectory(of: manifest.id).path)
        let problem = isChecked
            ? UndoRepository.foldersProblem(root: root, deadline: budget.deadline)
            : UndoRepository.problem(root: root, runner: runner)
        if let problem {
            notes.append(UndoSkip.unsafeRepository(problem).note)
            return false
        }
        do throws(UndoSkip) {
            let kept = try UndoGitCopy.keep(
                runner: runner, root: root, copy: copy, copyPath: store.root.appendingPathComponent(manifest.id).path,
                budget: budget, notes: &notes)
            if let unread {
                notes += UndoUnread.reached(kept.leftAlone, by: unread).map { UndoSkip.notCovered($0).note }
                manifest.content = kept.head + " " + kept.trees
            }
            if clearsFolders { notes += kept.inTheWay.map { UndoSkip.untrackedOverwrite($0).note } }
            // Nothing unsaved, and nothing left out: nothing to record.
            guard let stash = kept.stash else { return notes.isEmpty }
            manifest.kind = .git
            manifest.git = UndoManifest.Git(head: kept.head, stash: stash)
            manifest.tally = kept.tally
        } catch UndoSkip.unmergedFiles, UndoGitCopy.noCommits {
            return keepUncommitted(
                into: &manifest, copy: copy, store: store, runner: runner, budget: budget, clearsFolders: clearsFolders,
                notes: &notes)
        } catch {
            notes.append(error.note)
        }
        return false
    }

    /// The same work as file copies, where git can make no commit of it: in
    /// the middle of a merge or a rebase, or before the first commit.
    private static func keepUncommitted(
        into manifest: inout UndoManifest, copy: borrowing UndoFD, store: UndoStore, runner: UndoGit,
        budget: UndoBudget, clearsFolders: Bool, notes: inout [String]
    ) -> Bool {
        do throws(UndoSkip) {
            let (paths, inTheWay) = try UndoGitCopy.uncommittedPaths(runner: runner, root: manifest.repoRoot, budget: budget)
            if clearsFolders { notes += inTheWay.map { UndoSkip.untrackedOverwrite($0).note } }
            guard paths.isEmpty == false else { return notes.isEmpty }
            var fingerprint = UndoFingerprint()
            var watched = budget
            watched.onCopy = { fingerprint.add($0, $1) }
            copyPlan(
                paths.map { $0.split(separator: "/").map(String.init) }, into: &manifest, copy: copy, store: store,
                root: manifest.repoRoot, budget: watched, notes: &notes)
            guard manifest.kind == .files else { return false }
            // The command writes a committed version over them.
            manifest.replaced = manifest.paths
            manifest.content = fingerprint.text
        } catch {
            notes.append(error.note)
        }
        return false
    }

    /// Records the commit `refs/heads/<name>` points at. Nothing is
    /// copied: the commit stays in the repository's objects after the
    /// branch is gone (git prunes unreachable objects only after weeks,
    /// longer than rv keeps a copy), and `rv undo` puts a branch on it.
    private static func keepBranch(
        _ name: String, into manifest: inout UndoManifest, root: String, git: URL?, budget: UndoBudget,
        notes: inout [String]
    ) {
        guard let git else { notes.append(UndoSkip.gitUnavailable.note); return }
        let runner = UndoGit(executable: git, repository: root, deadline: budget.deadline)
        if let problem = UndoRepository.problem(root: root, runner: runner) {
            notes.append(UndoSkip.unsafeRepository(problem).note)
            return
        }
        guard UndoPlan.isPlainBranchName(name),
              let head = try? runner.text(["rev-parse", "--verify", "-q", "refs/heads/" + name + "^{commit}"]),
              UndoGit.isObjectID(head)
        else {
            notes.append(UndoSkip.missing("branch " + name).note)
            return
        }
        manifest.kind = .git
        manifest.git = UndoManifest.Git(head: head, stash: nil)
    }

    // MARK: File copies

    /// Untracked files, and for a command rv could not read the ignored
    /// ones it may change (`UndoUnread`). Returns true when there are none
    /// (nothing to record).
    private static func keepUntracked(
        into manifest: inout UndoManifest, copy: borrowing UndoFD, store: UndoStore, root: String, git: URL?,
        budget: UndoBudget, unread: UnreadWrites?, notes: inout [String]
    ) -> Bool {
        guard let git else { notes.append(UndoSkip.gitUnavailable.note); return false }
        let runner = UndoGit(executable: git, repository: root, deadline: budget.deadline)
        if let problem = UndoRepository.problem(root: root, runner: runner) {
            notes.append(UndoSkip.unsafeRepository(problem).note)
            return false
        }
        var listed: Data
        do throws(UndoSkip) {
            let output = try runner.run(["ls-files", "--others", "--exclude-standard", "-z"])
            guard output.status == 0 else { throw UndoSkip.gitFailed("ls-files") }
            listed = output.stdout
            if let unread {
                for path in try UndoUnread.ignored(by: unread, runner: runner, root: root) { listed += Data(path.utf8) + [0] }
                if let link = UndoUnread.leadingOut(unread, root: root) { throw .outsideRepository(link) }
            }
        } catch {
            notes.append(error.note)
            return false
        }
        // Count first: a listing past the entry limit is refused before
        // anything is split, placed or opened.
        let count = listed.reduce(0) { $1 == 0 ? $0 + 1 : $0 }
        guard count <= budget.maxEntries else {
            notes.append(UndoSkip.tooManyFiles(count: budget.maxEntries).note)
            return false
        }
        // git names them relative to the root; every directory on the way
        // is opened with O_NOFOLLOW later, so no realpath is needed here.
        var plan: [[String]] = []
        for raw in listed.split(separator: 0) {
            let components = String(decoding: raw, as: UTF8.self).split(separator: "/").map(String.init)
            guard components.isEmpty == false, components.allSatisfy({ $0 != "." && $0 != ".." }) else { continue }
            guard components.count <= budget.maxDepth else {
                notes.append(UndoSkip.tooDeep(levels: budget.maxDepth).note)
                continue
            }
            plan.append(components)
        }
        guard plan.isEmpty == false else { return notes.isEmpty }
        guard unread != nil else {
            copyPlan(plan, into: &manifest, copy: copy, store: store, root: root, budget: budget, notes: &notes)
            return false
        }
        var fingerprint = UndoFingerprint()
        var watched = budget
        watched.onCopy = { fingerprint.add($0, $1) }
        copyPlan(plan, into: &manifest, copy: copy, store: store, root: root, budget: watched, notes: &notes)
        if manifest.kind == .files { manifest.content = fingerprint.text }
        return false
    }

    private static func keepPaths(
        _ paths: [UndoPath], into manifest: inout UndoManifest, copy: borrowing UndoFD, store: UndoStore,
        root: String, budget: UndoBudget, notes: inout [String]
    ) {
        guard paths.count <= budget.maxEntries else {
            notes.append(UndoSkip.tooManyFiles(count: budget.maxEntries).note)
            return
        }
        var plan: [[String]] = []
        for (number, path) in paths.enumerated() {
            if number & 0x3F == 0, ContinuousClock.now >= budget.deadline {
                notes.append(UndoSkip.outOfTime.note)
                return
            }
            switch place(path, in: root) {
            case .success(let relative): plan.append(relative)
            case .failure(let skip): notes.append(skip.note)
            }
        }
        copyPlan(plan, into: &manifest, copy: copy, store: store, root: root, budget: budget, notes: &notes)
    }

    /// Sorted, with every path inside another one in the set dropped (it
    /// is in that one's copy). Sorting puts a folder right before what is
    /// inside it, so one pass is enough.
    static func outermost(_ plan: [[String]]) -> [[String]] {
        let sorted = plan.sorted { $0.lexicographicallyPrecedes($1) }
        var kept: [[String]] = []
        for candidate in sorted {
            if let last = kept.last, candidate.count >= last.count, Array(candidate.prefix(last.count)) == last {
                continue
            }
            kept.append(candidate)
        }
        return kept
    }

    /// Every path is checked before anything is copied, then the whole set
    /// is measured against the limits, then copied.
    static func copyPlan(
        _ plan: [[String]], into manifest: inout UndoManifest, copy: borrowing UndoFD, store: UndoStore,
        root: String, budget: UndoBudget, notes: inout [String]
    ) {
        let plan = outermost(plan)
        guard plan.isEmpty == false else { return }
        do throws(UndoSkip) {
            let rootFD = try UndoTree.openDirectory(root)
            var measured = UndoTally()
            var present: [[String]] = []
            var secrets: [String] = []
            var tooMuch: [(note: String, skip: UndoSkip)] = []
            var cursor = try UndoDirCursor(root: rootFD)
            for relative in plan {
                let shown = relative.joined(separator: "/")
                let name = relative[relative.count - 1]
                if budget.isSecret(shown) {
                    secrets.append(UndoSkip.secret(shown).note)
                    continue
                }
                let parent: Int32
                do throws(UndoSkip) {
                    parent = try cursor.directory(relative.dropLast(), shown: shown)
                } catch {
                    notes.append(error.note)
                    continue
                }
                var info = stat()
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    notes.append(UndoSkip.missing(shown).note)
                    continue
                }
                let parentFD = UndoFD(dup(parent))
                var left = budget
                left.maxEntries = budget.maxEntries - min(budget.maxEntries, measured.entries)
                left.maxBytes = budget.maxBytes - min(budget.maxBytes, measured.bytes)
                // The folders above count: one open descriptor per level.
                left.maxDepth = budget.maxDepth - min(budget.maxDepth, relative.count)
                var leftOut: [String] = []
                do throws(UndoSkip) {
                    measured.add(try UndoTree.scan(name, in: parentFD, shown: shown, budget: left, secrets: &leftOut))
                    try budget.check(measured)
                } catch {
                    guard budget.keepsWhatFits, let note = error.leavingOut(shown) else { throw error }
                    tooMuch.append((note, error))
                    continue
                }
                secrets += leftOut
                present.append(relative)
            }
            if measured.entries == 0, let first = tooMuch.first { throw first.skip }
            notes += tooMuch.map(\.note) + secrets
            guard measured.entries > 0 else { return }
            if let free = UndoTree.freeBytes(at: store.root.path), free < measured.bytes + UndoLimits.freeSpaceFloor {
                throw UndoSkip.lowDisk(free: free)
            }
            guard mkdirat(copy.raw, UndoStore.dataName, 0o700) == 0 else {
                throw UndoSkip.io(UndoStore.dataName, errno: errno)
            }
            let dataFD = openat(copy.raw, UndoStore.dataName, UndoTree.directoryFlags)
            guard dataFD >= 0 else { throw UndoSkip.io(UndoStore.dataName, errno: errno) }
            let data = UndoFD(dataFD)
            var tally = UndoTally()
            var kept: [String] = []
            var again: [String] = []
            for relative in present {
                let shown = relative.joined(separator: "/")
                let name = relative[relative.count - 1]
                let parentFD = UndoFD(dup(try cursor.directory(relative.dropLast(), shown: shown)))
                guard UndoTree.exists(name, in: parentFD) else { continue }
                let target = try UndoTree.makeDirectories(Array(relative.dropLast()), under: data, shown: shown)
                var left = budget
                left.maxEntries = budget.maxEntries - min(budget.maxEntries, tally.entries)
                left.maxBytes = budget.maxBytes - min(budget.maxBytes, tally.bytes)
                left.maxDepth = budget.maxDepth - min(budget.maxDepth, relative.count)
                tally.add(try UndoTree.copy(name, from: parentFD, to: target, shown: shown, budget: left, secrets: &again))
                try budget.check(tally)
                kept.append(shown)
            }
            manifest.kind = .files
            manifest.paths = kept
            manifest.tally = tally
        } catch let skip {
            // Half a copy is no copy: drop the data, keep the note.
            // Bounded: what is left is swept by the next prune.
            if let copyFD = try? UndoTree.openDirectory(store.root.appendingPathComponent(manifest.id).path) {
                UndoRemove.tree(UndoStore.dataName, in: copyFD.raw, deadline: budget.deadline)
            }
            manifest.kind = .skipped
            manifest.paths = []
            manifest.tally = UndoTally()
            notes.append(skip.note)
        }
    }

    /// `path` as components under the repository root, or why not. The
    /// parent directories must resolve inside the repository (a link in
    /// them that leads out is refused), the last component is taken as is.
    static func place(_ path: UndoPath, in root: String) -> Result<[String], UndoSkip> {
        if path.isSecret { return .failure(.secret(path.path)) }
        let normalized = UndoPlan.lexicallyNormalized(path.path)
        guard let realRoot = realPath(root) else { return .failure(.notInRepository) }
        let parentPath = (normalized as NSString).deletingLastPathComponent
        let name = (normalized as NSString).lastPathComponent
        guard name.isEmpty == false, name != "/", let realParent = realPath(parentPath) else {
            return .failure(.missing(path.path))
        }
        let full = realParent == "/" ? "/" + name : realParent + "/" + name
        if full == realRoot { return .failure(.wholeRepository) }
        guard full.hasPrefix(realRoot + "/") else { return .failure(.outsideRepository(path.path)) }
        let relative = String(full.dropFirst(realRoot.count + 1))
        let components = relative.split(separator: "/").map(String.init)
        guard components.isEmpty == false, components.allSatisfy({ $0 != "." && $0 != ".." }) else {
            return .failure(.outsideRepository(path.path))
        }
        guard components.count <= UndoLimits.maxDepth else { return .failure(.tooDeep(levels: UndoLimits.maxDepth)) }
        return .success(components)
    }

    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The repository `cwd` is in, when rv may keep copies there
    /// (`UndoRepository.root`).
    public static func repositoryRoot(from cwd: String) -> String? {
        UndoRepository.root(from: cwd)
    }

    /// The project whose copies `rv undo` offers in `cwd`
    /// (`UndoRepository.project`).
    public static func project(from cwd: String) -> String? {
        UndoRepository.project(from: cwd)
    }
}
