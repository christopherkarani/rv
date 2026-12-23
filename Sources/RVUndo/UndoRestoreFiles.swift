#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

extension UndoRestore {
    /// Puts a file copy back into its project. What is missing comes back;
    /// a file the command wrote over (`UndoManifest.replaced`) goes back in
    /// its place, and what is there now is renamed beside it
    /// (`notes.txt.from-agent`); anything else that is there stays. A
    /// command rv could not read may have written over any file of its
    /// copy, so there each one that differs goes back.
    static func restoreFiles(_ manifest: UndoManifest, from store: UndoStore)
        throws(UndoRestoreRefusal) -> UndoRestoreOutcome {
        do throws(UndoSkip) {
            return try putBack(
                manifest.paths, replaced: Set(manifest.unread == true ? manifest.paths : manifest.replaced ?? []),
                from: store.dataDirectory(of: manifest).path, into: manifest.repoRoot)
        } catch {
            throw .io(error.note)
        }
    }

    /// Puts back each tracked file that isn't as `commit`, a git copy's
    /// work, has it; what is there now is renamed beside it. The index and
    /// every file made since stay as they are. So does what a git copy
    /// never holds (`UndoGitCopy.keep`: a secret, a file with a second
    /// name), which would go back as last committed.
    static func restoreTracked(
        _ commit: String, copy: String, root: String, runner: UndoGit, secrets: SecretPathCatalog = .dayOne
    ) throws(UndoRestoreRefusal) -> UndoRestoreOutcome {
        do throws(UndoSkip) {
            let differing = try runner.run(
                ["diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", "--no-textconv",
                 "--ignore-submodules=all", "--diff-filter=a", commit, "--"],
                maxOutput: 64 * 1024 * 1024)
            guard differing.status == 0 else { throw .gitFailed("diff") }
            let paths = differing.stdout.split(separator: 0).compactMap { String(validating: $0, as: UTF8.self) }
                .filter { path in
                    let full = root + "/" + path
                    var info = stat()
                    let hasSecondName = lstat(full, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink > 1
                    return isPlainRelativePath(path) && hasSecondName == false && secrets.firstMatch(of: full) == nil
                }
            // git writes them out in the store first, with the person's
            // filters, from an index of its own.
            let copyFD = try UndoTree.openDirectory(copy)
            UndoRemove.tree(UndoGitCopy.stageName, in: copyFD.raw, deadline: runner.deadline)
            defer { UndoRemove.tree(UndoGitCopy.stageName, in: copyFD.raw, deadline: nil) }
            let stage = copy + "/" + UndoGitCopy.stageName
            let files = stage + "/" + UndoStore.dataName
            for folder in [stage, files] where mkdir(folder, 0o700) != 0 { throw .io(folder, errno: errno) }
            _ = try runner.text(["read-tree", commit], indexFile: stage + "/index")
            _ = try runner.text(
                ["checkout-index", "-q", "-z", "--stdin", "--prefix=" + files + "/"],
                input: Data(paths.map { $0 + "\0" }.joined().utf8), indexFile: stage + "/index")
            return try putBack(paths, replaced: Set(paths), from: files, into: root)
        } catch .gitFailed(let what) {
            throw .gitFailed(what)
        } catch {
            throw .io(error.note)
        }
    }

    /// Each of `paths` from `kept` to its place in `project`.
    private static func putBack(
        _ paths: [String], replaced: Set<String>, from kept: String, into project: String
    ) throws(UndoSkip) -> UndoRestoreOutcome {
        var back = FilesPutBack(replaced: replaced)
        let data = try UndoTree.openDirectory(kept)
        let root = try UndoTree.openDirectory(project)
        for shown in paths {
            let components = shown.split(separator: "/").map(String.init)
            guard isPlainRelativePath(shown), let name = components.last else { continue }
            let from = try openChain(components.dropLast(), under: data, create: false, shown: shown)
            guard let to = try openPlace(components.dropLast(), under: root, shown: shown) else {
                back.leftInPlace.append(shown)
                continue
            }
            try back.put(name, from: from, to: to, shown: shown)
        }
        return .files(restored: back.restored, leftInPlace: back.leftInPlace, swapped: back.swapped)
    }

    /// The folder a file goes back into. Nil when a file or a link has the
    /// name of one on the way.
    private static func openPlace(
        _ components: ArraySlice<String>, under root: borrowing UndoFD, shown: String
    ) throws(UndoSkip) -> UndoFD? {
        do throws(UndoSkip) {
            return try openChain(components, under: root, create: true, shown: shown)
        } catch .io(_, errno: ENOTDIR), .io(_, errno: ELOOP) {
            return nil
        }
    }

    /// Opens (or, in the repository, makes with the usual permissions)
    /// each directory in turn, never through a link.
    private static func openChain(
        _ components: ArraySlice<String>, under root: borrowing UndoFD, create: Bool, shown: String
    ) throws(UndoSkip) -> UndoFD {
        var current = dup(root.raw)
        guard current >= 0 else { throw .io(shown, errno: errno) }
        for component in components {
            if create, mkdirat(current, component, 0o777) != 0, errno != EEXIST {
                let code = errno
                close(current)
                throw .io(shown, errno: code)
            }
            let next = openat(current, component, UndoTree.directoryFlags)
            let code = errno
            close(current)
            guard next >= 0 else { throw .io(shown, errno: code) }
            current = next
        }
        return UndoFD(current)
    }
}

/// One file copy on its way back.
private struct FilesPutBack {
    /// What may go back over what is there now, and all that is below it.
    let replaced: Set<String>
    var restored = 0
    var leftInPlace: [String] = []
    var swapped: [UndoPutBack] = []

    /// Nothing inside a `.git` folder is ever put back, at any depth: the
    /// store is the person's to write, so anyone running as them could have
    /// planted a hook there.
    private let budget = UndoBudget(
        maxBytes: .max, maxEntries: .max, deadline: .now + .seconds(600),
        isSecret: { shown in UndoRestore.isPlainRelativePath(shown) == false }, clones: true)

    init(replaced: Set<String>) {
        self.replaced = replaced
    }

    mutating func put(
        _ name: String, from kept: borrowing UndoFD, to folder: borrowing UndoFD, shown: String
    ) throws(UndoSkip) {
        if budget.isSecret(shown) { return }
        guard let now = Self.look(name, in: folder) else { return try bring(name, from: kept, to: folder, shown: shown) }
        guard let old = Self.look(name, in: kept) else { throw .io(shown, errno: ENOENT) }
        if old.st_mode & S_IFMT == S_IFDIR, now.st_mode & S_IFMT == S_IFDIR {
            let from = try UndoTree.openChild(name, in: kept, shown: shown)
            let to = try UndoTree.openChild(name, in: folder, shown: shown)
            for child in try UndoTree.names(in: from, shown: shown, budget: budget).sorted() {
                try put(child, from: from, to: to, shown: shown + "/" + child)
            }
            return
        }
        if try holdSame(name, old, in: kept, now, in: folder, shown: shown) { return }
        guard isReplaced(shown), now.st_mode & S_IFMT != S_IFDIR else {
            leftInPlace.append(shown)
            return
        }
        let beside = try UndoOutside.moveAside(name, in: folder, shown: shown)
        do throws(UndoSkip) {
            try bring(name, from: kept, to: folder, shown: shown)
        } catch {
            if let beside { UndoOutside.moveBack(beside, to: name, in: folder) }
            throw error
        }
        swapped.append(UndoPutBack(path: shown, beside: beside))
    }

    private func isReplaced(_ shown: String) -> Bool {
        if replaced.isEmpty { return false }
        var path = shown[...]
        while replaced.contains(String(path)) == false {
            guard let slash = path.lastIndex(of: "/") else { return false }
            path = path[..<slash]
        }
        return true
    }

    private mutating func bring(
        _ name: String, from kept: borrowing UndoFD, to folder: borrowing UndoFD, shown: String
    ) throws(UndoSkip) {
        var leftOut: [String] = []
        restored += try UndoTree.copy(name, from: kept, to: folder, shown: shown, budget: budget, secrets: &leftOut).files
    }

    /// Two files of the same bytes, or two links to the same place.
    private func holdSame(
        _ name: String, _ old: stat, in kept: borrowing UndoFD, _ now: stat, in folder: borrowing UndoFD, shown: String
    ) throws(UndoSkip) -> Bool {
        guard old.st_mode & S_IFMT == now.st_mode & S_IFMT, old.st_size == now.st_size else { return false }
        switch old.st_mode & S_IFMT {
        case S_IFLNK:
            return try UndoTree.linkTarget(name, in: kept.raw, shown: shown)
                == UndoTree.linkTarget(name, in: folder.raw, shown: shown)
        case S_IFREG:
            return try UndoTree.sameBytes(name, in: kept, and: folder, shown: shown)
        default:
            return false
        }
    }

    private static func look(_ name: String, in folder: borrowing UndoFD) -> stat? {
        var info = stat()
        return fstatat(folder.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }
}
