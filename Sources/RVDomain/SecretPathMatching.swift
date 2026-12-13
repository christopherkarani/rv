/// Shared secret-path matching. Single matcher for `SecretPathCatalog` and `RulePinning`.
///
/// `SecretPathCatalog.firstMatch` is the declared single matcher; `RulePinning.secretPathHit`
/// must reuse the same predicate to avoid drift between the filesystem guard and the
/// allowlist hard-stop. This file owns the closed matching table.

import Foundation

/// A path component as the filesystem compares it: Unicode case-folded on
/// Darwin (default APFS is case-insensitive), as written elsewhere.
public func foldedPathComponent(_ component: String) -> String {
    #if canImport(Darwin)
    component.folding(options: .caseInsensitive, locale: nil)
    #else
    component
    #endif
}

// MARK: - Home alias

/// Whether `path` is exactly a home alias or has a trailing slash form.
/// Shared by `SecretPathCatalog`, `RulePinning`, and `RVEngine.analyzeFilesystem`.
public func isHomeAliasPath(_ path: String) -> Bool {
    path == "~" || path.hasPrefix("~/")
        || path == "$HOME" || path.hasPrefix("$HOME/")
        || path == "${HOME}" || path.hasPrefix("${HOME}/")
}

/// How a shell expands a `~name` / `~name/...` word.
public enum TildeUserExpansion: Sendable, Equatable {
    /// Not a `~name` word (`~`, `~/x` and `a/~b` are not).
    case notTildeUser
    /// `name`'s home directory joined with the rest.
    case expanded(String)
    /// No such user: the shell leaves the word literal, but the target is
    /// not one the guard can place, so callers treat it as outside.
    case unknownUser
}

/// Expand `~name/...` through the user database, as the shell does.
public func expandTildeUser(_ path: String) -> TildeUserExpansion {
    guard path.hasPrefix("~"), isHomeAliasPath(path) == false else { return .notTildeUser }
    let body = path.dropFirst()
    let name = String(body.prefix { $0 != "/" })
    let rest = body.dropFirst(name.count)
    guard let home = homeDirectory(ofUser: name) else { return .unknownUser }
    if rest.isEmpty || rest == "/" { return .expanded(home) }
    return .expanded((home.hasSuffix("/") ? String(home.dropLast()) : home) + rest)
}

/// `name`'s home directory from the user database, nil when there is no such
/// user or the lookup fails. getpwnam_r, not getpwnam: rvd expands paths on
/// concurrent requests, and getpwnam's one static record would let one lookup
/// read another's home.
private func homeDirectory(ofUser name: String) -> String? {
    var size = 4_096
    while size <= 1 << 20 {
        // unsafe: getpwnam_r fills the local `entry`, whose strings point into
        // `buffer`; pw_dir is copied into a String inside the closure, while
        // `buffer` is still alive, and nothing else escapes it.
        var entry = unsafe passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: size)
        let home: String?? = buffer.withUnsafeMutableBufferPointer { storage in
            guard let base = storage.baseAddress else { return .some(nil) }
            let code = unsafe getpwnam_r(name, &entry, base, storage.count, &found)
            if code == ERANGE { return .none }
            guard code == 0, unsafe found != nil, let dir = unsafe entry.pw_dir else { return .some(nil) }
            return .some(unsafe String(cString: dir))
        }
        if let home { return home }
        size *= 2
    }
    return nil
}

// MARK: - Kind matching (Sendable pure)

extension SecretPathKind {
    /// Returns whether `path` matches this catalog kind. Used by
    /// `SecretPathCatalog.firstMatch` and `RulePinning`. No I/O, no `Date()`.
    ///
    /// Case-insensitive on Darwin (`foldedPathComponent`): the default APFS
    /// volume opens `~/.SSH/authorized_keys` as `~/.ssh/authorized_keys`,
    /// and a Write to a not-yet-existing leaf has no realpath to fall back
    /// on. User allow-path exemptions are matched elsewhere and stay
    /// case-sensitive, so a variant spelling is never exempted by accident.
    public func matches(_ path: String) -> Bool {
        let path = foldedPathComponent(path)
        switch self {
        case .basename(let name):
            return lastPathComponent(path) == foldedPathComponent(name)
        case .envVariant:
            return isEnvVariant(lastPathComponent(path))
        case .homeSuffix(let parts), .hostAuth(let parts):
            return matchesHomeSuffix(path, parts: parts.map(foldedPathComponent))
        }
    }
}

// MARK: - Pre-folded matching

/// A `SecretPathKind` with its names folded and joined ahead of time.
/// `matches` answers exactly what `SecretPathKind.matches` answers.
struct FoldedSecretPathKind: Sendable {
    private enum Shape: Sendable {
        case basename(String)
        case envVariant
        case homeSuffix(parts: [String], prefixes: [String], isRVConfig: Bool)
    }

    private let shape: Shape

    init(_ kind: SecretPathKind) {
        switch kind {
        case .basename(let name):
            shape = .basename(foldedPathComponent(name))
        case .envVariant:
            shape = .envVariant
        case .homeSuffix(let parts), .hostAuth(let parts):
            let folded = parts.map(foldedPathComponent)
            let joined = folded.joined(separator: "/")
            let prefixes = ["~/" + joined] + ["$HOME/", "${HOME}/"].map(foldedPathComponent).map { $0 + joined }
            shape = .homeSuffix(parts: folded, prefixes: prefixes, isRVConfig: folded == rvConfigParts)
        }
    }

    func matches(_ path: inout FoldedSecretPath) -> Bool {
        switch shape {
        case .basename(let name):
            return path.last == name
        case .envVariant:
            return isEnvVariant(path.last)
        case .homeSuffix(let parts, let prefixes, let isRVConfig):
            if isRVConfig, isCageScratchPath(path.folded) { return false }
            if prefixes.contains(where: { hasPathPrefix(path.folded, prefix: $0) }) { return true }
            return containsContiguous(path.components, parts)
        }
    }
}

/// One candidate path, folded and split once for every catalog rule.
struct FoldedSecretPath {
    let folded: String
    let last: String
    private var split: [String]?

    init(_ path: String) {
        folded = foldedPathComponent(path)
        last = lastPathComponent(folded)
    }

    var components: [String] {
        mutating get {
            if let split { return split }
            let made = folded.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            split = made
            return made
        }
    }
}

// MARK: - Private helpers

private let envVariantExemptions: Set<String> = [
    ".env.example",
    ".env.sample",
    ".env.template",
    ".env.defaults",
]

private func lastPathComponent(_ path: String) -> String {
    path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
}

private func isEnvVariant(_ name: String) -> Bool {
    guard name.hasPrefix(".env.") else { return false }
    if envVariantExemptions.contains(name) { return false }
    if name.hasPrefix(".env.example.") { return false }
    if name.hasPrefix(".env.sample.") { return false }
    return true
}

private func hasPathPrefix(_ candidate: String, prefix: String) -> Bool {
    candidate == prefix || candidate.hasPrefix(prefix + "/")
}

private func containsContiguous(_ haystack: [String], _ needle: [String]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let lastStart = haystack.count - needle.count
    var start = 0
    while start <= lastStart {
        var matched = true
        var offset = 0
        while offset < needle.count {
            if haystack[start + offset] != needle[offset] {
                matched = false
                break
            }
            offset += 1
        }
        if matched { return true }
        start += 1
    }
    return false
}

/// Conservative suffix matcher: any contiguous occurrence of `parts` in the path
/// counts, regardless of repository boundary. Intentionally over-denies
/// (e.g. `/tmp/.password-store/foo` is treated as protected) per
/// "Conservative extra host-secret shapes". Anchoring to a home root would be
/// more precise but risks missing exfiltrated copies.
private func matchesHomeSuffix(_ candidate: String, parts: [String]) -> Bool {
    if parts == rvConfigParts, isCageScratchPath(candidate) { return false }
    let joined = parts.joined(separator: "/")
    if hasPathPrefix(candidate, prefix: "~/" + joined) { return true }
    for home in ["$HOME/", "${HOME}/"].map(foldedPathComponent)
    where hasPathPrefix(candidate, prefix: home + joined) {
        return true
    }
    let components = candidate.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    return containsContiguous(components, parts)
}

private let rvConfigParts = [".config", "rv"]

/// A caged agent's own `$HOME`, `$XDG_CACHE_HOME` and `$TMPDIR` live at
/// `~/.config/rv/workspaces/<id>/{home,cache,tmp}` (`WorkspaceDeveloperHome`),
/// and the cage still runs rv's file-tool hooks, so the rv-config rule must
/// not deny them. Only that exact shape is exempt: the first `.config/rv`
/// must be followed by `workspaces/<id>/{home|cache|tmp}/...`, and a path
/// with a `.`/`..` component is never exempt (it could climb back out).
/// `bin` (rv-owned shims), the workspace root, and everything else under
/// the rv config dir stay protected. Symlinks are handled by the caller's
/// resolved spelling.
private func isCageScratchPath(_ candidate: String) -> Bool {
    let components = candidate.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard components.contains(where: { $0 == "." || $0 == ".." }) == false,
        let start = firstContiguousIndex(components, rvConfigParts)
    else { return false }
    let rest = components.dropFirst(start + rvConfigParts.count)
    guard rest.count >= 3, rest[rest.startIndex] == "workspaces" else { return false }
    let area = rest[rest.startIndex + 2]
    return area == "home" || area == "cache" || area == "tmp"
}

private func firstContiguousIndex(_ haystack: [String], _ needle: [String]) -> Int? {
    guard haystack.count >= needle.count else { return nil }
    return (0...(haystack.count - needle.count)).first { start in
        Array(haystack[start..<(start + needle.count)]) == needle
    }
}
