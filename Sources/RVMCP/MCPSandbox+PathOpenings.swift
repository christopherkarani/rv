#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import Synchronization

extension MCPSandbox {
    /// The path Seatbelt will check. A dangling symlink uses `readlink` so the
    /// target is denied even when that directory does not exist yet.
    static func deniedRealPath(_ path: String) -> String {
        if let resolved = resolveExisting(path) { return resolved }
        if let target = absoluteLinkTarget(path) {
            if let resolved = resolveExisting(target) { return resolved }
            return resolvingMissingSuffix(target)
        }
        return resolvingMissingSuffix(path)
    }

    static func absoluteLinkTarget(_ path: String) -> String? {
        guard let raw = readLink(path) else { return nil }
        if raw.hasPrefix("/") { return raw }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        return URL(fileURLWithPath: parent).appendingPathComponent(raw).path
    }

    /// Spellings Seatbelt may check for one path: `/tmp` and `/private/tmp`,
    /// `/var` and `/private/var`, and the Data-volume firmlink of an absolute
    /// path (`/opt`, `/private`, `/Users`, and the rest).
    static func seatbeltSpellings(_ path: String) -> [String] {
        var spellings: [String] = []
        func add(_ value: String) {
            if spellings.contains(value) == false { spellings.append(value) }
        }
        add(path)
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            add("/private" + path)
        } else if path == "/private/tmp" || path.hasPrefix("/private/tmp/") {
            add("/tmp" + path.dropFirst("/private/tmp".count))
        }
        if path == "/var" || path.hasPrefix("/var/") {
            add("/private" + path)
        } else if path == "/private/var" || path.hasPrefix("/private/var/") {
            add(String(path.dropFirst("/private".count)))
        }
        let firm = "/System/Volumes/Data"
        for spelling in Array(spellings) {
            if spelling == firm || spelling.hasPrefix(firm + "/") {
                add(String(spelling.dropFirst(firm.count)))
            } else if spelling.hasPrefix("/") {
                add(firm + spelling)
            }
        }
        return spellings
    }

    /// The leaf does not exist yet. Walk the path the kernel walks: follow a
    /// symlink, then let `..` mean that directory's parent. Popping `..` in
    /// the string first turns `jump/../private/tmp/...` into a home path and
    /// leaves the `/private/tmp` allow in front of the real target.
    /// A component that does not exist yet is collapsed only in the suffix,
    /// so `no-such/../future-keys` is still `future-keys`. `URL` is not used:
    /// a last component of `..` must not grow the path.
    static func resolvingMissingSuffix(_ path: String) -> String {
        guard path.hasPrefix("/") else { return lexicalAbsolute(path) }
        return resolvingWalk(path, followsLeft: 32)
    }

    private static func resolvingWalk(_ path: String, followsLeft: Int) -> String {
        var current = "/"
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var index = 0
        while index < parts.count {
            let part = parts[index]
            index += 1
            if part == "." { continue }
            if part == ".." {
                current = parentDirectory(current)
                continue
            }
            let next = current == "/" ? "/" + part : current + "/" + part
            if let link = readLink(next) {
                guard followsLeft > 0 else {
                    return lexicalJoin(current, [part] + Array(parts[index...]))
                }
                let absolute = link.hasPrefix("/") ? link : (current == "/" ? "/" + link : current + "/" + link)
                let rest = parts[index...].joined(separator: "/")
                let continued = rest.isEmpty ? absolute : absolute + "/" + rest
                return resolvingWalk(continued, followsLeft: followsLeft - 1)
            }
            if isRealDirectory(next) {
                current = next
                continue
            }
            return lexicalJoin(current, [part] + Array(parts[index...]))
        }
        return current
    }

    /// Paths `open` can read after the profile is built. A missing component
    /// under a write allow can be created as a symlink. `part` → `/part`
    /// makes `jump/../private/tmp/future-keys` and `jump/foo/../../...` read
    /// `/private/tmp/future-keys`, which the lexical doubled path does not
    /// name. The doubled path stays denied too: without that symlink, `open`
    /// still names it.
    static func missingSymlinkOpenings(_ path: String) -> [String] {
        guard path.hasPrefix("/") else { return [] }
        return symlinkOpenings(path, followsLeft: 32)
    }

    private static func symlinkOpenings(_ path: String, followsLeft: Int, afterSymlink: Bool = false) -> [String] {
        var current = "/"
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var index = 0
        while index < parts.count {
            let part = parts[index]
            index += 1
            if part == "." { continue }
            if part == ".." {
                current = parentDirectory(current)
                continue
            }
            let next = current == "/" ? "/" + part : current + "/" + part
            if let link = readLink(next) {
                guard followsLeft > 0 else { return [] }
                var absolute = link.hasPrefix("/") ? link : (current == "/" ? "/" + link : current + "/" + link)
                var rest = Array(parts[index...])
                while let first = rest.first, first == "." || first == ".." {
                    rest.removeFirst()
                    if first == ".." { absolute = parentDirectory(absolute) }
                }
                if let name = rest.first {
                    let child = absolute == "/" ? "/" + name : absolute + "/" + name
                    if readLink(child) == nil, isRealDirectory(child) == false {
                        return openingsFromMissing(parent: absolute, parts: rest, origin: path)
                    }
                }
                let continuedRest = rest.joined(separator: "/")
                let continued = continuedRest.isEmpty ? absolute : absolute + "/" + continuedRest
                return symlinkOpenings(continued, followsLeft: followsLeft - 1, afterSymlink: true)
            }
            if isRealDirectory(next) {
                current = next
                continue
            }
            // A directory that already exists is not the opening. A later
            // missing name under it can still be created as a symlink, and
            // that link can point at an ancestor, not only at `/<name>`.
            guard afterSymlink else { return [] }
            return openingsFromMissing(parent: current, parts: [part] + Array(parts[index...]), origin: path)
        }
        return []
    }

    /// The first missing name can be created as a directory, and a later
    /// name is then the symlink. Each missing name is an opening.
    /// When `/<name>` and the ancestors already collapse to one path
    /// (`../private/tmp/future-keys`), that path is the whole set.
    /// `link/../../../future-keys` collapses to `/future-keys`, and
    /// `link/../../../foo/future-keys` collapses to `/foo/future-keys`.
    /// Neither is the file `open` reads after a deep relative symlink.
    private static func openingsFromMissing(parent: String, parts: [String], origin: String) -> [String] {
        guard let name = parts.first else { return [] }
        let tail = Array(parts.dropFirst())
        let primary = syntheticOpenings(parent: parent, name: name, tail: tail, origin: origin, includeCreationDirectory: false)
        if tail.isEmpty || collapsedOpeningCoversTheParent(primary, parent: parent, tail: tail) {
            return openingsIncludingKeySibling(primary, parent: parent)
        }
        var results = syntheticOpenings(parent: parent, name: name, tail: tail, origin: origin, includeCreationDirectory: true)
        if let dot = finalNameDotOpening(primary, parent: parent) {
            if results.contains(dot) == false { results.append(dot) }
            // `ln -s ../future-keys` from inside `dot` (`anchor/x`).
            for sibling in keyDirectories(under: parentDirectory(dot)) where results.contains(sibling) == false {
                results.append(sibling)
            }
        }
        let nextParent = parent == "/" ? "/" + name : parent + "/" + name
        for opening in openingsFromMissing(parent: nextParent, parts: tail, origin: origin)
            where results.contains(opening) == false {
            results.append(opening)
        }
        return results
    }

    /// One collapsed opening is the whole set when it is the creation
    /// directory or one missing component directly under it
    /// (`../private/tmp/future-keys` → `/private/tmp/future-keys`), or when
    /// a `..` run cannot leave that directory and the collapsed path
    /// continues along it with only that one component left. A collapsed
    /// path that is not under the creation directory
    /// (`foo/../../private/tmp/future-keys` while `foo` is missing under
    /// the anchor) is that one opening too. A final name on that path
    /// (`x/../../private/tmp/future-keys/x`) can still be `ln -s .` inside
    /// the real directory, and so can a missing name in front of it
    /// (`y` in `x/../../private/tmp/y/future-keys`). A final name after a real
    /// directory (`link/../private/tmp/future-keys/x`, `anchor/future-keys`)
    /// does not: `ln -s .` or `ln -s ../future-keys` still reads the
    /// credential directory. A later missing name
    /// (`../private/tmp/x/future-keys`) does not either.
    /// A missing name that repeats an ancestor (`private` →
    /// `/private/future-keys`) does not. `../private` after `link` collapses
    /// to `/private/...` and is not that file. `/foo/future-keys` is as deep
    /// as `/private/tmp` and is a different tree: `link/../../../foo/future-keys`
    /// then `ln -s .` reads `/private/tmp/future-keys`.
    /// `foo/../../private/tmp/future-keys` stays on `/private/tmp/future-keys`
    /// and is the whole set.
    private static func collapsedOpeningCoversTheParent(
        _ primary: [String], parent: String, tail: [String]
    ) -> Bool {
        guard primary.count <= 1 else { return false }
        guard let opened = primary.first else { return true }
        if tail.contains("..") == false {
            return collapsedOpeningLiesOnTheParent(opened, parent: parent)
        }
        let parentParts = parent.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let openedParts = opened.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if openedParts.count < parentParts.count { return false }
        var dots = 0
        for part in tail {
            if part == ".." {
                dots += 1
            } else {
                break
            }
        }
        // Enough `..` to leave the creation directory. Later names can be
        // `ln -s .` and still name a file under that directory.
        if dots >= parentParts.count { return false }
        var shared = 0
        for (parentPart, openedPart) in zip(parentParts, openedParts) {
            if parentPart != openedPart { break }
            shared += 1
        }
        // Matching only the ancestor `..` landed on is the tail repeating
        // that name (`../private` collapses to `/private/...`). A longer
        // shared prefix is either the collapsed path staying on the parent
        // (`link/../private/tmp/future-keys/x`) or a path that left it
        // (`foo/../../private/tmp/future-keys` → `/private/tmp/future-keys`
        // while the missing name sits under `/private/tmp/anchor`). A final
        // name on the path that left (`x/../../private/tmp/future-keys/x`),
        // and a missing name in front of a real directory
        // (`x/../../private/tmp/y/future-keys`), are kept beside that
        // opening. A missing name with no suffix (`.../y`) can be
        // `ln -s future-keys`. Only a longer suffix that is still on the
        // parent can be `ln -s .` through the later-name walk.
        guard shared > parentParts.count - dots else { return false }
        let prefix = parent == "/" ? "/" : parent + "/"
        guard opened == parent || opened.hasPrefix(prefix) else { return true }
        return collapsedOpeningLiesOnTheParent(opened, parent: parent)
    }

    /// A single collapsed path covers the creation directory when it is that
    /// directory, or one missing component directly under it. A name after a
    /// real directory (`x` in `/private/tmp/future-keys/x`, or `future-keys`
    /// in `/private/tmp/anchor/future-keys`) can still be a symlink. A single
    /// missing name can also be `ln -s` to a sibling that already holds
    /// an SSH key; that sibling is added beside the lexical path.
    private static func collapsedOpeningLiesOnTheParent(_ opened: String, parent: String) -> Bool {
        if opened == parent { return true }
        let prefix = parent == "/" ? "/" : parent + "/"
        guard opened.hasPrefix(prefix) else { return false }
        let parts = opened.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: true
        )
        return parts.count <= 1
    }

    /// `ln -s future-keys` on one missing name under the creation directory
    /// (`../private/tmp/x`). The sibling is a real directory that already
    /// contains an SSH key. The lexical path stays the only opening when that
    /// path is already the directory (`../private/tmp/future-keys`), and when
    /// the directory is absent. A directory with no key file is not an opening.
    private static func openingsIncludingKeySibling(_ primary: [String], parent: String) -> [String] {
        guard primary.count == 1, let opened = primary.first, opened != parent else { return primary }
        let prefix = parent == "/" ? "/" : parent + "/"
        guard opened.hasPrefix(prefix) else {
            return openingsIncludingFinalDirectory(primary, opened: opened, parent: parent)
        }
        let parts = opened.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: true
        )
        guard parts.count == 1, isRealDirectory(opened) == false else { return primary }
        var results = primary
        for child in keyDirectories(under: parent) where child != opened && results.contains(child) == false {
            results.append(child)
        }
        return results
    }

    /// `ln -s .` on a final name whose collapsed path left the creation
    /// directory (`x/../../private/tmp/future-keys/x`). The real directory
    /// around that name is an opening. The same link on an earlier missing
    /// name (`y` in `x/../../private/tmp/y/future-keys`) reads the real
    /// directory named by the suffix. A missing name with nothing after it
    /// (`x/../../private/tmp/y`) can be `ln -s future-keys`. Consecutive
    /// missing names (`y/z/future-keys`) are each `ln -s .`. An ancestor of
    /// the creation directory (`/private/tmp` for
    /// `foo/../../private/tmp/future-keys`) stays off the list: that shape
    /// is already the one lexical path.
    private static func openingsIncludingFinalDirectory(
        _ primary: [String], opened: String, parent: String
    ) -> [String] {
        var results = primary
        func add(_ directory: String?) {
            guard let directory, keepsFinalDirectory(directory, parent: parent) else { return }
            if results.contains(directory) == false { results.append(directory) }
        }
        add(realDirectoryOfFinalName(opened))
        for directory in directoriesAfterMissingName(opened) {
            add(directory)
        }
        return results
    }

    /// A final-name directory is an opening unless it is the creation
    /// directory or an ancestor of it. `/private/tmp` is that ancestor for
    /// `foo/../../private/tmp/future-keys`.
    private static func keepsFinalDirectory(_ directory: String, parent: String) -> Bool {
        if directory == "/" || directory == parent { return false }
        return parent.hasPrefix(directory + "/") == false
    }

    /// Openings reached from the first missing component.
    /// `/private/tmp/y` is `ln -s future-keys` onto a sibling that already
    /// contains an SSH key. `/private/tmp/y/future-keys` is `ln -s .` and the
    /// suffix names that directory. `/private/tmp/y/future-keys/x` is
    /// `ln -s .` on `y` and again on `x`. `/private/tmp/y/z/future-keys` is
    /// `ln -s .` on each missing name, then the real directory.
    /// `/private/tmp/y/w` is `ln -s .` on `y` and `ln -s future-keys` on
    /// `w`, or the key link on `y` and `ln -s .` on `w`.
    /// `/private/tmp/y/anchor` is the same key link when `anchor` already
    /// exists: `ln -s .` on that name inside the key directory reads
    /// `id_rsa`. `ln -s .` on `y` alone still names the real `anchor`.
    private static func directoriesAfterMissingName(_ opened: String) -> [String] {
        let parts = opened.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 1 else { return [] }
        var current = "/"
        for index in parts.indices {
            let next = current == "/" ? "/" + parts[index] : current + "/" + parts[index]
            if isRealDirectory(next) {
                current = next
                continue
            }
            guard current != "/" else { return [] }
            let rest = Array(parts[(index + 1)...])
            if rest.isEmpty { return keyDirectories(under: current) }
            var found: [String] = []
            let joined = current + "/" + rest.joined(separator: "/")
            if isRealDirectory(joined) {
                found.append(joined)
            } else if let directory = realDirectoryOfFinalName(joined) {
                found.append(directory)
            }
            var skipped = 0
            while skipped < rest.count {
                let candidate = current + "/" + rest[skipped]
                if isRealDirectory(candidate) { break }
                skipped += 1
            }
            if skipped > 0, skipped < rest.count {
                let tail = current + "/" + rest[skipped...].joined(separator: "/")
                if isRealDirectory(tail) {
                    if found.contains(tail) == false { found.append(tail) }
                } else if let directory = realDirectoryOfFinalName(tail), found.contains(directory) == false {
                    found.append(directory)
                }
            }
            // A missing name can be `ln -s future-keys` even when a later
            // name is already a real directory (`anchor`). `ln -s .` on
            // that later name, inside the key directory, reads `id_rsa`.
            // `ln -s .` on the missing name alone still names the real
            // directory and does not read the key.
            for child in keyDirectories(under: current) where found.contains(child) == false {
                found.append(child)
            }
            return found
        }
        return []
    }

    /// The real directory that contains the final component, when every
    /// component before it already exists. A missing component before that
    /// name is a different opening.
    private static func realDirectoryOfFinalName(_ opened: String) -> String? {
        let parts = opened.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 1 else { return nil }
        var current = "/"
        for part in parts.dropLast() {
            let next = current == "/" ? "/" + part : current + "/" + part
            guard isRealDirectory(next) else { return nil }
            current = next
        }
        guard current != "/" else { return nil }
        return current
    }

    /// File names that make a directory a key directory: the SSH key names of
    /// `SecretPathCatalog`, and ssh's other default identity files.
    private static let keyFileNames: [String] = SecretPathCatalog.dayOne.rules.compactMap { rule in
        guard rule.category == .ssh, case .basename(let name) = rule.kind else { return nil }
        return name
    } + ["id_dsa", "id_ecdsa_sk", "id_ed25519_sk"]

    /// Real directories under `parent` that already contain an SSH key.
    private static func keyDirectories(under parent: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return [] }
        return names.compactMap { name in
            let child = parent == "/" ? "/" + name : parent + "/" + name
            guard isRealDirectory(child),
                keyFileNames.contains(where: { FileManager.default.fileExists(atPath: child + "/" + $0) })
            else { return nil }
            return child
        }
    }

    /// `ln -s .` on a final name that already sits in a real directory.
    /// `/private/tmp/future-keys/x` reads `/private/tmp/future-keys`.
    /// A missing component before that name is a different opening.
    private static func finalNameDotOpening(_ primary: [String], parent: String) -> String? {
        guard primary.count == 1, let opened = primary.first else { return nil }
        let prefix = parent == "/" ? "/" : parent + "/"
        guard opened.hasPrefix(prefix) else { return nil }
        let parts = opened.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: true
        ).map(String.init)
        guard parts.count > 1 else { return nil }
        var current = parent
        for part in parts.dropLast() {
            let next = current == "/" ? "/" + part : current + "/" + part
            guard isRealDirectory(next) else { return nil }
            current = next
        }
        guard current != "/" else { return nil }
        return current
    }

    /// Openings for a component that does not exist yet. `name` → `/name`
    /// keeps `../private/tmp/...` and `foo/../../...` on `/private/tmp/...`.
    /// The same component can instead point at an ancestor of the directory
    /// it is created in (`x` → `/private`, `tmp` → `/private/tmp`). A final
    /// missing name can point at that directory itself.
    private static func syntheticOpenings(
        parent: String, name: String, tail: [String], origin: String, includeCreationDirectory: Bool = false
    ) -> [String] {
        var results: [String] = []
        func add(_ base: String) {
            let combined: String
            if tail.isEmpty {
                combined = base
            } else if base == "/" {
                combined = "/" + tail.joined(separator: "/")
            } else {
                combined = base + "/" + tail.joined(separator: "/")
            }
            let opened = resolvingMissingSuffix(combined)
            if opened != origin, results.contains(opened) == false {
                results.append(opened)
            }
        }
        add("/" + name)
        var ancestor = parentDirectory(parent)
        while ancestor != "/" {
            add(ancestor)
            ancestor = parentDirectory(ancestor)
        }
        // `.` is this directory even when the tail is not empty
        // (`ln -s .` then `future-keys`). A final name already includes it.
        if includeCreationDirectory || tail.isEmpty {
            add(parent)
        }
        return results
    }
}
