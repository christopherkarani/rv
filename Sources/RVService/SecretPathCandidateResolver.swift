#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#else
#error("Unsupported platform for SecretPathCandidateResolver")
#endif

import Foundation
import RVEngine
import RVDomain
import RVPolicy

/// Filesystem-backed candidate resolution for the SecretPathGuard seam.
///
/// Expands one typed candidate operand to the path it actually targets
/// through POSIX `realpath`, normalizing home paths back to `~`-form so
/// suffix rules still match. A missing leaf (or missing tail) resolves
/// through its deepest existing ancestor, so a file about to be created
/// under a symlinked secret directory is still seen there. A link whose
/// target does not exist yet resolves to that target: a write through it
/// creates the file there. The typed spelling is always judged as well.
enum SecretPathCandidateResolver {
    /// Per-request resolution seam wired into `GatedEvaluate`'s engine calls.
    /// Stateless: the returned `SecretPathResolution` is `Sendable`.
    static func resolution(home: HomeDirectory?, cwd: WorkingDirectory?) -> SecretPathResolution {
        SecretPathResolution { candidate in
            expanded(candidate, home: home, cwd: cwd)
        }
    }

    /// Expands one guard candidate to its filesystem-resolved `~`-normalized
    /// form, or nil when it has no distinct on-disk target.
    static func expanded(_ candidate: String, home: HomeDirectory?, cwd: WorkingDirectory?) -> String? {
        let raw: String
        if candidate == "~" || candidate.hasPrefix("~/") {
            guard let home else { return nil }
            raw = candidate == "~"
                ? home.rawValue
                : home.rawValue + "/" + String(candidate.dropFirst(2))
        } else if candidate.hasPrefix("${HOME}/") {
            guard let home else { return nil }
            raw = home.rawValue + String(candidate.dropFirst(7))
        } else if candidate.hasPrefix("$HOME/") {
            guard let home else { return nil }
            raw = home.rawValue + String(candidate.dropFirst(5))
        } else if candidate.hasPrefix("/") {
            raw = candidate
        } else {
            // Relative operand: meaningless without a known cwd.
            guard let cwd else { return nil }
            raw = cwd.rawValue + "/" + candidate
        }
        guard let target = resolvedPath(raw) else { return nil }
        guard let home else { return target }
        // Judge against the home as typed and as resolved (a home under a
        // symlinked prefix, like `/var` -> `/private/var`, resolves away
        // from its own spelling).
        for homePath in [home.rawValue, posixRealpath(home.rawValue) ?? home.rawValue] {
            if target == homePath {
                return "~"
            }
            if target.hasPrefix(homePath + "/") {
                return "~/" + String(target.dropFirst(homePath.count + 1))
            }
        }
        return target
    }

    /// `raw` (absolute) as the filesystem resolves it, through its deepest
    /// existing ancestor when the leaf is missing.
    static func resolvedPath(_ raw: String) -> String? {
        var path = raw
        // As many links as the kernel follows at most (40 on Linux, 32 on
        // macOS); past that no write lands anywhere.
        for _ in 0..<40 {
            if let real = posixRealpath(path) { return real }
            guard let (ancestor, missing) = deepestAncestor(path) else { return nil }
            let first = ancestor + "/" + missing[0]
            guard let target = linkTarget(first) else { return ancestor + "/" + missing.joined(separator: "/") }
            path = ([target.hasPrefix("/") ? target : ancestor + "/" + target] + missing.dropFirst()).joined(separator: "/")
        }
        return path
    }

    /// A path whose leaf does not exist yet (a Write creating a file) has
    /// no realpath, but its directory does: the deepest existing ancestor,
    /// resolved (`""` for `/`), and the missing tail to re-append, so
    /// `~/link/authorized_keys` with `~/link -> ~/.ssh` resolves into
    /// `~/.ssh`. Nil when no ancestor below `/` resolves.
    private static func deepestAncestor(_ path: String) -> (ancestor: String, missing: [String])? {
        var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var missing: [String] = []
        while components.isEmpty == false {
            missing.insert(components.removeLast(), at: 0)
            guard components.isEmpty == false else { return nil }
            if let ancestor = posixRealpath("/" + components.joined(separator: "/")) {
                return (ancestor == "/" ? "" : ancestor, missing)
            }
        }
        return nil
    }

    /// Where the link at `path` points, or nil when it is no link.
    private static func linkTarget(_ path: String) -> String? {
        do {
            return try FileManager.default.destinationOfSymbolicLink(atPath: path)
        } catch {
            // swallow: nothing there, or not a link: the path names itself.
            return nil
        }
    }

    /// Nil when the path does not exist or is unreachable.
    static func posixRealpath(_ path: String) -> String? {
        path.withCString { raw in
            #if canImport(Darwin)
            // unsafe: realpath get String arguments as C strings that live for the call; C strings are copied
            // into a String at once; memory the C call malloc'd is freed once, after the copy.
            let target = unsafe Darwin.realpath(raw, nil)
            #else
            // unsafe: realpath gets String arguments as C strings that live for the call; C strings are copied
            // into a String at once; memory the C call malloc'd is freed once, after the copy.
            let target = unsafe Glibc.realpath(raw, nil)
            #endif
            guard let target = unsafe target else { return nil }
            defer { unsafe free(target) }
            return unsafe String(cString: target)
        }
    }
}
