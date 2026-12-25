#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// What a command deletes or writes over (`CommandLosses`) that is on the
/// disk to lose. Only names and `lstat`s are read here, by path: the copy
/// opens each file again, link by link (`UndoTree`).
struct UndoLossFinder {
    /// The folder a file copy belongs to, resolved.
    let root: String
    let deadline: ContinuousClock.Instant
    var maxEntries = UndoLimits.maxEntries
    var temporary = UndoLimits.temporaryFolders

    /// From `root`: what a delete removes.
    private(set) var deleted: [[String]] = []
    /// From `root`: files and links a write, a move or a link replaces, and
    /// folders where it may replace any file.
    private(set) var replaced: [[String]] = []
    /// Any file of the project may be lost: the command names the project
    /// itself, or doesn't say which file.
    private(set) var needsWholeProject = false
    /// Files outside `root`, absolute.
    private(set) var outside: [UndoPath] = []
    private(set) var notes: [String] = []

    /// Names looked at so far, against `maxEntries`.
    private var looked = 0
    /// Folders already resolved: many files share one.
    private var resolved: [String: String?] = [:]

    init(root: String, deadline: ContinuousClock.Instant) {
        self.root = root
        self.deadline = deadline
    }

    mutating func find(_ losses: CommandLosses) throws(UndoSkip) {
        needsWholeProject = losses.unplaced
        do throws(UndoSkip) {
            try look(for: losses)
        } catch .tooManyFiles(let count) {
            // Too many names to go through one by one. git copies the
            // project's own files; nothing copies the ones outside it.
            needsWholeProject = true
            looked = 0
            if (losses.deleted + losses.landings.map(\.target)).contains(where: { reachesOutside($0.canonical) }) {
                notes.append(UndoSkip.tooManyFiles(count: count).note)
            }
            if ContinuousClock.now >= deadline { throw .tooManyFiles(count: count) }
        }
    }

    /// Every file of the project, for one git can make no copy of.
    mutating func addEverything() throws(UndoSkip) {
        for name in try names(in: root) { try add(root + "/" + name, isSecret: false, isReplaced: true) }
    }

    private mutating func look(for losses: CommandLosses) throws(UndoSkip) {
        for target in losses.deleted {
            for path in try paths(target.canonical) {
                try add(path, isSecret: target.protectedMatch != nil, isReplaced: false)
            }
        }
        for landing in losses.landings {
            let found = replaced.count + outside.count
            for path in try paths(landing.target.canonical) {
                try land(on: path, sources: landing.sources, isSecret: landing.target.protectedMatch != nil)
            }
            guard landing.isMove, replaced.count + outside.count > found else { continue }
            // Its new name holds the old file again after an undo, so what
            // was moved there needs its own back.
            for source in landing.sources where Self.isSmall(source) {
                try add(source, isSecret: false, isReplaced: false)
            }
        }
    }

    /// Not so large that the copy of what is really lost no longer fits.
    private static func isSmall(_ path: String) -> Bool {
        look(path).map { $0.st_mode & S_IFMT != S_IFDIR && $0.st_size <= UndoLimits.movedMaxBytes } ?? false
    }

    // MARK: What a write lands on

    /// A file with something in it is replaced, and a folder takes each
    /// source under its own name; with none named, any file in it may be
    /// replaced. A new or an empty file loses nothing.
    private mutating func land(on path: String, sources: [String], isSecret: Bool) throws(UndoSkip) {
        guard let info = Self.look(path) else { return }
        switch info.st_mode & S_IFMT {
        case S_IFREG where info.st_size > 0:
            try add(path, isSecret: isSecret, isReplaced: true)
        case S_IFLNK:
            // A move replaces the link; a write goes on to what it leads to.
            try add(path, isSecret: isSecret, isReplaced: true)
            if let real = UndoKeeper.realPath(path) { try land(on: real, sources: sources, isSecret: isSecret) }
        case S_IFDIR where sources.isEmpty:
            try add(path, isSecret: isSecret, isReplaced: true)
        case S_IFDIR:
            for source in sources { try lay(source, into: path) }
        default:
            return
        }
    }

    private mutating func lay(_ source: String, into folder: String) throws(UndoSkip) {
        let mayBeContents = source.hasSuffix("/")
        for path in try paths(mayBeContents ? String(source.dropLast()) : source) {
            let own = folder + "/" + (path as NSString).lastPathComponent
            let from = UndoKeeper.realPath(path) ?? path
            guard Self.isFolder(from) else {
                if Self.isFolder(own) == false { try land(on: own, sources: [], isSecret: false) }
                continue
            }
            try overlay(from, onto: own)
            if mayBeContents { try overlay(from, onto: folder) }
        }
    }

    /// Every file `folder` holds that `source` has another version of.
    private mutating func overlay(_ source: String, onto folder: String, depth: Int = 0) throws(UndoSkip) {
        guard depth < UndoLimits.maxDepth, Self.isFolder(folder) else { return }
        for name in try names(in: source) where name.lowercased() != ".git" {
            let new = source + "/" + name
            let old = folder + "/" + name
            guard let info = Self.look(old) else { continue }
            if info.st_mode & S_IFMT == S_IFDIR {
                if Self.isFolder(new), UndoUnread.isRebuilt(name, root: folder) == false {
                    try overlay(new, onto: old, depth: depth + 1)
                }
            } else if Self.isUnchanged(info, by: new) == false {
                try land(on: old, sources: [], isSecret: false)
            }
        }
    }

    /// The same size and time: what `rsync` takes for the same file.
    private static func isUnchanged(_ old: stat, by path: String) -> Bool {
        guard let new = look(path) else { return false }
        return new.st_mode & S_IFMT == old.st_mode & S_IFMT && new.st_size == old.st_size
            && UndoStat.mtime(new).seconds == UndoStat.mtime(old).seconds
    }

    // MARK: Where it is

    private mutating func add(_ path: String, isSecret: Bool, isReplaced: Bool) throws(UndoSkip) {
        try count(1)
        guard let info = Self.look(path), let full = whereItIs(path) else { return }
        if isSecret {
            notes.append(UndoSkip.secret(path).note)
        } else if (root + "/").hasPrefix(full == "/" ? full : full + "/") {
            needsWholeProject = true
        } else if full.hasPrefix(root == "/" ? root : root + "/") {
            let parts = full.dropFirst(root.count).split(separator: "/").map(String.init)
            guard UndoUnread.isRebuilt(parts.joined(separator: "/"), root: root) == false,
                parts.contains(where: { $0.lowercased() == ".git" }) == false
            else { return }
            if isReplaced { replaced.append(parts) } else { deleted.append(parts) }
        } else if temporary.contains(where: { full.hasPrefix($0 + "/") }) == false {
            switch info.st_mode & S_IFMT {
            case S_IFREG: outside.append(UndoPath(path: full))
            // One rv cannot list may hold anything.
            case S_IFDIR where try names(in: full).isEmpty == false || access(full, R_OK | X_OK) != 0:
                notes.append(UndoSkip.outsideRepository(full).note)
            default: return
            }
        }
    }

    /// `path` with its folder's links resolved, and its last name as it is.
    private mutating func whereItIs(_ path: String) -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let real: String?
        if let known = resolved[folder] {
            real = known
        } else {
            real = UndoKeeper.realPath(folder)
            resolved[folder] = real
        }
        guard let real, name.isEmpty == false, name != "/" else { return nil }
        return real == "/" ? "/" + name : real + "/" + name
    }

    /// Whether `written`, up to its first glob, is outside the project, in
    /// a place rv keeps copies of.
    private func reachesOutside(_ written: String) -> Bool {
        let fixed = "/" + written.split(separator: "/").prefix { Self.isGlob(String($0)) == false }.joined(separator: "/")
        let place = (UndoKeeper.realPath(fixed) ?? fixed) + "/"
        return place.hasPrefix(root == "/" ? root : root + "/") == false
            && temporary.contains { place.hasPrefix($0 + "/") } == false
    }

    // MARK: Globs

    /// The paths `written` names: itself when it is there or holds no glob,
    /// else what the shell makes of its `*`, `?` and `[…]`. `**` is any
    /// depth, as zsh has it and `find -name` looks, hidden files too.
    private mutating func paths(_ written: String) throws(UndoSkip) -> [String] {
        if ["/dev/", "/proc/"].contains(where: written.hasPrefix) { return [] }
        if Self.isGlob(written) == false || Self.look(written) != nil { return [written] }
        var places = [""]
        let parts = written.split(separator: "/").map(String.init)
        let flags = parts.contains("**") ? 0 : FNM_PERIOD
        for (index, part) in parts.enumerated() {
            var next: [String] = []
            for place in places {
                if Self.isGlob(part) == false {
                    next.append(place + "/" + part)
                } else if part == "**", index < parts.count - 1 {
                    try addFolders(below: place, to: &next)
                } else {
                    next += try names(in: place.isEmpty ? "/" : UndoKeeper.realPath(place) ?? place)
                        .filter { fnmatch(part, $0, flags) == 0 }.map { place + "/" + $0 }
                }
            }
            places = next
        }
        return places
    }

    private mutating func addFolders(below folder: String, to found: inout [String]) throws(UndoSkip) {
        found.append(folder)
        for name in try names(in: folder) where name.lowercased() != ".git" {
            let path = folder + "/" + name
            if Self.isFolder(path), UndoUnread.isRebuilt(name, root: folder) == false {
                try addFolders(below: path, to: &found)
            }
        }
    }

    private static func isGlob(_ text: String) -> Bool { text.contains { "*?[".contains($0) } }

    // MARK: Reading

    /// The names in `folder`, sorted; none when it can't be opened (gone, a
    /// link, no permission).
    private mutating func names(in folder: String) throws(UndoSkip) -> [String] {
        let directory: UndoFD
        do throws(UndoSkip) {
            directory = try UndoTree.openDirectory(folder)
        } catch {
            return []
        }
        let names = try UndoTree.names(
            in: directory, shown: folder, budget: UndoBudget(maxEntries: maxEntries, deadline: deadline), already: looked)
        try count(names.count)
        return names.sorted()
    }

    private mutating func count(_ more: Int) throws(UndoSkip) {
        looked += more
        if looked > maxEntries { throw .tooManyFiles(count: maxEntries) }
        if ContinuousClock.now >= deadline { throw .outOfTime }
    }

    private static func look(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func isFolder(_ path: String) -> Bool {
        look(path).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false
    }
}
