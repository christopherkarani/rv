#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// What a copy kept before a command rv could not read has to hold beyond
/// tracked and untracked files: the ignored files the command may change
/// (a local database, a data folder, `.env`), which git would never list.
/// Each is copied, or left out with a note, and then the command stops.
enum UndoUnread {
    /// The ignored files and folders `writes` may reach, relative to
    /// `root`. Reads names only: nothing is opened.
    static func ignored(by writes: UnreadWrites, runner: UndoGit, root: String) throws(UndoSkip) -> [String] {
        if writes == .nothing { return [] }
        // `--directory`: a folder ignored whole is one name, so an
        // installed tree of a hundred thousand files is not listed.
        let output = try runner.run(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"])
        guard output.status == 0 else { throw .gitFailed("ls-files") }
        let entries = output.stdout.split(separator: 0).map { raw in
            let name = String(decoding: raw, as: UTF8.self)
            return name.hasSuffix("/") ? String(name.dropLast()) : name
        }
        switch writes {
        case .nothing:
            return []
        case .paths(let patterns):
            return entries.flatMap { entry in patterns.compactMap { narrowed(entry, to: $0, root: root) } }
        case .anywhere(let named):
            return entries.filter { isRebuilt($0, root: root, named: named) == false }
        }
    }

    /// The part of the ignored `entry` that `pattern` may touch: the entry,
    /// or the file or folder below it the pattern starts with. Nil when
    /// they do not meet, or nothing is there yet.
    static func narrowed(_ entry: String, to pattern: String, root: String) -> String? {
        guard meets(entry, pattern) else { return nil }
        let depth = entry.split(separator: "/").count
        let plain = pattern.split(separator: "/").prefix { isGlob($0) == false }
        let path = plain.count > depth ? plain.joined(separator: "/") : entry
        var info = stat()
        return lstat(root + "/" + path, &info) == 0 ? path : nil
    }

    /// Whether one of `path` and `pattern` may lie at or below the other.
    /// A `*` also matches a leading dot: reading too much costs a copy.
    static func meets(_ path: String, _ pattern: String) -> Bool {
        for (name, glob) in zip(path.split(separator: "/"), pattern.split(separator: "/")) {
            if glob == "**" { return true }
            guard fnmatch(String(glob), String(name), 0) == 0 || (isGlob(glob) == false && glob == name) else { return false }
        }
        return true
    }

    /// Those of `paths` the program may change.
    static func reached(_ paths: [String], by writes: UnreadWrites) -> [String] {
        switch writes {
        case .nothing: []
        case .paths(let patterns): paths.filter { path in patterns.contains { meets(path, $0) } }
        case .anywhere: paths
        }
    }

    /// A folder a tool fills again by itself (`UnreadWrites.rebuilt`), or
    /// something in one. Not one the command names (`named`).
    static func isRebuilt(_ entry: String, root: String, named: [String] = []) -> Bool {
        var path = root
        for part in entry.split(separator: "/") {
            path += "/" + part
            let name = String(part)
            guard UnreadWrites.rebuilt.contains(name), named.contains(name) == false else { continue }
            guard name == "target" else { return true }
            var info = stat()
            if lstat(path + "/CACHEDIR.TAG", &info) == 0 { return true }
        }
        return false
    }

    /// The first file `writes` names that a link leads out of the
    /// repository: the copy would hold the link, not what is written.
    static func leadingOut(_ writes: UnreadWrites, root: String) -> String? {
        guard case .paths(let patterns) = writes, let real = UndoKeeper.realPath(root) else { return nil }
        return patterns.first { pattern in
            var path = pattern.split(separator: "/").prefix { isGlob($0) == false }.map(String.init)
            while path.isEmpty == false {
                let full = root + "/" + path.joined(separator: "/")
                if let landed = UndoKeeper.realPath(full) { return landed != real && landed.hasPrefix(real + "/") == false }
                // A link to a file that is not there yet still leads there.
                var info = stat()
                if lstat(full, &info) == 0 { return true }
                path.removeLast()
            }
            return false
        }
    }

    private static func isGlob(_ part: Substring) -> Bool { part.contains { "*?[".contains($0) } }
}

/// One word for what a file copy holds, from each entry's name and `lstat`
/// (FNV-1a). The change time is in it: no write leaves it as it was.
struct UndoFingerprint {
    private var hash: UInt64 = 0xCBF2_9CE4_8422_2325

    var text: String { String(hash, radix: 16) }

    mutating func add(_ path: String, _ info: stat) {
        let modified = UndoStat.mtime(info)
        let changed = UndoStat.ctime(info)
        let line = "\(path)\0\(info.st_ino) \(info.st_mode) \(info.st_size) \(modified.seconds).\(modified.nanoseconds) "
            + "\(changed.seconds).\(changed.nanoseconds)\0"
        for byte in line.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
    }
}
