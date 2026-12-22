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
    /// Each symlink in a credential chain is denied by a regex built from the
    /// path Seatbelt checks; `paths(_:denyTargets:writable:)` denies the target the
    /// chain resolves to at launch. Nothing else is denied: not the link's
    /// parent (for `~/.ssh` that is the whole home, the scratch with it) and
    /// not every read. A link an uncaged process retargets after launch
    /// leaves its new target readable until the server restarts.
    static func symlinkDenies(_ raw: [String]) -> String {
        var seen = Set<String>()
        var filters: [String] = []
        for path in raw {
            for link in symlinkChain(path) {
                var candidates = [link]
                candidates += seatbeltSpellings(link)
                for candidate in candidates {
                    let exact = "(regex \(seatbeltString("^\(regexEscape(candidate))(/.*)?$", raw: true)))"
                    let normalized = "(regex \(seatbeltString(seatbeltPathPattern(candidate), raw: true)))"
                    for filter in [exact, normalized] where seen.insert(filter).inserted {
                        filters.append(filter)
                    }
                }
            }
        }
        return filters.isEmpty ? "" : " " + filters.joined(separator: " ")
    }

    /// Whether a path is one of `writable`, or inside one, under any spelling
    /// Seatbelt checks (each root as given and resolved, `/tmp` and
    /// `/private/tmp`, the Data-volume firmlink). APFS is case-insensitive
    /// by default, so both sides are case-folded; folding can only add a
    /// path, so a miss can only drop an opening or an ancestor the cage
    /// could otherwise reach, never add a write reach.
    static func insideAny(_ writable: [String]) -> (String) -> Bool {
        let roots = Set(writable.flatMap { [$0, realPath($0)] }.flatMap(seatbeltSpellings)
            .map { caseFolded(directorySpelling($0)) })
        return { path in
            let folded = caseFolded(path)
            return roots.contains { folded == $0 || folded.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        }
    }

    /// Full Unicode case folding, as the macOS guest's path comparison folds
    /// (runtime-boundary.md's `/uſr`): `ß` folds to `ss` and `ſ` to `s`,
    /// which `lowercased()` leaves apart, so a write root named with one is
    /// still matched against the path spelled with the other.
    static func caseFolded(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: nil)
    }

    /// Every directory entry `open` passes through for `path`: each
    /// component as spelled, then each component of every link target it
    /// follows, and past a missing name the names after it, spelled on (a
    /// `..` there drops one). These are the entries the cage would have to
    /// create, rename or remove to change where `path` resolves. Nil past 32
    /// links.
    static func entriesOnPath(_ path: String) -> [String]? {
        var entries: [String] = []
        var current = "/"
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var followsLeft = 32
        while parts.isEmpty == false {
            let part = parts.removeFirst()
            if part == "." { continue }
            if part == ".." {
                current = parentDirectory(current)
                continue
            }
            let next = current == "/" ? "/" + part : current + "/" + part
            entries.append(next)
            if let link = readLink(next) {
                guard followsLeft > 0 else { return nil }
                followsLeft -= 1
                let target = link.hasPrefix("/") ? link : (current == "/" ? "/" + link : current + "/" + link)
                parts = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + parts
                current = "/"
                continue
            }
            current = next
        }
        return entries
    }

    /// Credential ancestors `profile` names one by one; more refuse the profile.
    static let maximumCredentialAncestors = 128

    /// Paths `credentialAncestors` walks up from; more refuse the profile.
    static let maximumCredentialAncestorWalks = 1024

    /// Every directory above a credential that lies inside a write root, up
    /// to the outermost one: renaming, unlinking or cloning any of them would
    /// move or copy the credential to a path its deny does not name. The
    /// walk starts at the credential's path, the target it resolves to, each
    /// link in its chain and that link's target, and the target of every
    /// symlinked directory it passes. Each directory is named twice: where it
    /// resolves, and as the link itself (its parent resolved, its own name
    /// not followed), which is the path an unlink or rename of a symlinked
    /// directory is checked against. Without repeats. Nil, never a shorter
    /// list, past `maximumCredentialAncestors` or
    /// `maximumCredentialAncestorWalks`.
    static func credentialAncestors(_ unreadable: [String], insideWriteRoots writable: [String]) -> [String]? {
        let insideWriteRoot = insideAny(writable)
        var seen = Set<String>()
        var ancestors: [String] = []
        func add(_ ancestor: String) -> Bool {
            guard seen.insert(ancestor).inserted else { return true }
            ancestors.append(ancestor)
            return ancestors.count <= maximumCredentialAncestors
        }
        // A start to walk up from, and whether the start directory itself is
        // named. A credential path is not (its leaf is covered by the
        // credential deny); a directory a link points at is (swapping it
        // moves the credential), so it is walked from itself.
        var pending: [(start: String, includeStart: Bool)] = []
        for path in unreadable {
            pending += [(path, false), (deniedRealPath(path), false)]
            for link in symlinkChain(path) {
                pending.append((link, false))
                if let target = absoluteLinkTarget(link) { pending.append((target, true)) }
            }
        }
        // `directory` and each one above it inside a write root. It has no
        // `.` or `..`, so each step drops one component and the walk ends at
        // `/`. (`URL` would append `..` to a `..`.) False past a cap. A
        // symlinked directory it passes is queued, to be walked from itself:
        // its target (a further link's parent) is otherwise never named.
        func walkUp(from directory: String) -> Bool {
            var parent = directory
            while parent != "/", insideWriteRoot(parent) {
                let above = parentDirectory(parent)
                let resolvedAbove = realPath(above)
                let name = parent.split(separator: "/").last.map(String.init) ?? ""
                let itself = resolvedAbove == "/" ? "/" + name : resolvedAbove + "/" + name
                guard add(realPath(parent)), add(itself) else { return false }
                var info = stat()
                if unsafe lstat(parent, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK, let target = absoluteLinkTarget(parent) {  // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
                    pending.append((target, true))
                }
                parent = above
            }
            return true
        }
        var walked = Set<String>()
        var next = 0
        while next < pending.count {
            let (start, includeStart) = pending[next]
            next += 1
            guard walked.insert("\(includeStart):\(start)").inserted else { continue }
            if walked.count > maximumCredentialAncestorWalks { return nil }
            let spelled = withoutDotComponents(start)
            // A directory-link target is named itself (walk from it); a
            // credential path is named from its parent up.
            guard walkUp(from: includeStart ? spelled.path : parentDirectory(spelled.path)) else { return nil }
            // A directory a `..` stepped out of decides where the rest
            // lands: replaced, it moves the credential. Named like the rest.
            for directory in spelled.steppedOutOf {
                guard walkUp(from: directory) else { return nil }
            }
        }
        return ancestors
    }

    /// `path` with its `.` and `..` taken as `open` takes them: a `..` goes
    /// to the parent of where the path so far resolves, not to the lexical
    /// parent, which a symlink would make a different directory. Also each
    /// directory a `..` stepped out of, as spelled so far (none of them
    /// holds a `.` or `..`).
    static func withoutDotComponents(_ path: String) -> (path: String, steppedOutOf: [String]) {
        var current = "/"
        var steppedOutOf: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if current != "/" { steppedOutOf.append(current) }
                current = parentDirectory(realPath(current))
                continue
            }
            current = current == "/" ? "/" + part : current + "/" + part
        }
        return (current, steppedOutOf)
    }

    /// Each ancestor exactly, as a literal in every spelling Seatbelt may
    /// check, so files can still be made and removed inside it. Seatbelt
    /// matches the canonical path, so a literal also holds against case
    /// variants, `./`, `//`, a trailing slash and a spelling through a
    /// symlinked parent (probed on macOS 27). It does not hold when the
    /// ancestor IS the link: an unlink or rename of a symlinked directory is
    /// checked at the link's own path, not where it resolves, which is why
    /// `credentialAncestors` names that path too. No case-folded regex:
    /// thirty of them on temp-directory paths kept libsandbox compiling for
    /// over 20 minutes.
    static func ancestorFilters(_ ancestors: [String]) -> String {
        var seen = Set<[UInt32]>()
        var filters: [String] = []
        for ancestor in ancestors {
            for spelling in seatbeltSpellings(ancestor) {
                for form in unicodeForms(spelling) {
                    let filter = "(literal \(seatbeltString(escape(form), raw: false)))"
                    if seen.insert(filter.unicodeScalars.map(\.value)).inserted { filters.append(filter) }
                }
            }
        }
        return filters.joined(separator: " ")
    }

    /// The path and every symlink it points through, without the final real
    /// directory. A second symlink at an intermediate path is its own deny.
    static func symlinkChain(_ path: String) -> [String] {
        var links: [String] = []
        var current = path
        var seen = Set<String>()
        while seen.insert(current).inserted, links.count < 32 {
            var info = stat()
            guard unsafe lstat(current, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK else { break }  // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
            links.append(current)
            guard let target = readLink(current) else { break }
            if target.hasPrefix("/") {
                current = target
            } else {
                let parent = URL(fileURLWithPath: current).deletingLastPathComponent().path
                current = URL(fileURLWithPath: parent).appendingPathComponent(target).path
            }
        }
        return links
    }

    static func readLink(_ path: String) -> String? {
        let capacity = 4096
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: capacity)
        defer { unsafe buffer.deallocate() }  // unsafe: the buffer holds `capacity` bytes and readlink writes at most capacity - 1, so the NUL at `count` is in bounds; it is copied into a String before the defer frees it.
        let count = unsafe readlink(path, buffer, capacity - 1)
        guard count > 0 else { return nil }
        unsafe buffer[count] = 0
        return unsafe String(cString: buffer)
    }
}
