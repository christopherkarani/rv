#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// Plan piece 5.3 at the box copy: keys in the project's own files (`.env`
/// and the rest `ProjectSecretMask` reads) become placeholders in the box's
/// copy, and the real values stay with rv so the gateway can swap them back.
///
/// One core, used at both ends of a box:
/// - ``mask(files:mint:)`` is pure: the micro-VM runner can call it on the
///   files it seeds into the box (the VM plan's `seedOnce`), before they
///   reach the project disk.
/// - ``maskTree(root:mint:)`` masks the cage's volume copy in place, when
///   the workspace opens and before any runtime starts.
/// - ``restore(boxText:savedText:kind:)`` is homecoming's half: a masked
///   file gets the real values back from the saved tree, so placeholders
///   never overwrite the user's keys. ``unmaskTree(boxRoot:savedRoot:)``
///   runs it on the cage volume before publish, and the review
///   (``differsOnlyByMask(_:savedPath:boxPath:)``) shows a file that
///   differs only by its masked keys as unchanged.
///
/// The manifest holds the real values in memory only; nothing here writes
/// one to disk. ``BoxMaskMint/standard`` mints placeholders that keep the
/// issuer prefix, and, for names rv knows a gateway for
/// (`KnownSecretDefaults`), the provider's placeholder prefix and upstream
/// so `SecretLaunchBroker.leaseMasked` can register the swap.
enum BoxCopySecretMask {
    /// One masked value.
    struct Swap: Sendable, Equatable {
        /// Project-relative file.
        var file: String
        /// The variable or field name (`OPENAI_API_KEY`, `url password`).
        var name: String
        var placeholder: SecretPlaceholder
        /// The real value. In memory only.
        var value: String
        /// Where the gateway may spend it, when rv knows the name.
        var gateway: KnownSecretDefaults.Gateway?

        static func == (lhs: Swap, rhs: Swap) -> Bool {
            lhs.file == rhs.file && lhs.name == rhs.name && lhs.placeholder == rhs.placeholder
                && lhs.value == rhs.value && lhs.gateway == rhs.gateway
        }
    }

    struct Manifest: Sendable, Equatable {
        var swaps: [Swap] = []

        /// The one line rv prints, or nil when nothing was masked.
        var summary: String? {
            let files = swaps.map(\.file).reduce(into: [String]()) { if $0.contains($1) == false { $0.append($1) } }
            return ProjectSecretMask.summary(
                count: swaps.count, files: files, urlPasswords: swaps.contains { $0.name == "url password" })
        }

        /// `text` with every placeholder of this manifest back to its real value.
        func unmask(_ text: String) -> String {
            swaps.reduce(text) { $0.replacingOccurrences(of: $1.placeholder.text, with: $1.value) }
        }
    }

    /// Mints one placeholder. Return nil to leave the value as it is.
    typealias Mint = (_ file: String, _ name: String, _ value: String, _ prefix: String) -> Swap?

    /// The files to read in a tree, as project-relative paths: kinds
    /// `ProjectSecretMask` reads, at most `depth` folders down, never inside
    /// dependency or build folders, and `.git/config` and
    /// `.git-credentials` only at the project root.
    static func candidates(_ relativePaths: [String], depth: Int = 4) -> [String] {
        relativePaths.filter { path in
            let parts = path.split(separator: "/").map(String.init)
            guard parts.isEmpty == false, parts.count <= depth + 1, ProjectSecretMask.kind(ofPath: path) != nil else {
                return false
            }
            if parts.first == ".git" { return path == ".git/config" }
            return parts.dropLast().contains { skippedFolders.contains($0) } == false
        }
    }

    static let skippedFolders: Set<String> = [
        ".git", "node_modules", ".venv", "venv", "target", ".build", "build", "dist", "vendor", "Pods", ".rv",
    ]

    /// Pure core: masks `files` (project-relative path and text). Returns
    /// the texts to write in the box and the manifest. Unread kinds pass
    /// through unchanged.
    static func mask(files: [(path: String, text: String)], mint: Mint) -> (files: [(path: String, text: String)], manifest: Manifest) {
        var manifest = Manifest()
        var out: [(path: String, text: String)] = []
        for file in files {
            guard let kind = ProjectSecretMask.kind(ofPath: file.path) else {
                out.append(file)
                continue
            }
            let masked = ProjectSecretMask.mask(file.text, kind: kind) { name, value, prefix in
                guard let swap = mint(file.path, name, value, prefix) else { return nil }
                manifest.swaps.append(swap)
                return swap.placeholder.text
            }
            out.append((file.path, masked.text))
        }
        return (out, manifest)
    }

    /// Masks the copy at `root` in place (the cage's box volume, right
    /// after rv copied the project in and before any runtime starts): each
    /// candidate is rewritten beside itself and renamed over, keeping its
    /// mode. A file that can't be read as UTF-8 text, or is larger than
    /// `maximumBytes`, is left alone.
    static func maskTree(root: URL, mint: Mint, maximumBytes: Int = maximumFileBytes) -> Manifest {
        var files: [(path: String, text: String)] = []
        for path in candidates(listTree(root.path)) {
            guard let data = read(path, in: root.path, limit: maximumBytes),
                let text = String(data: data, encoding: .utf8)
            else { continue }
            files.append((path, text))
        }
        let (masked, manifest) = mask(files: files, mint: mint)
        var kept = manifest
        for (original, rewritten) in zip(files, masked) where original.text != rewritten.text {
            // Not written: the box keeps the real value, so drop its swaps.
            if rewrite(original.path, in: root.path, text: rewritten.text) == false {
                kept.swaps.removeAll { $0.file == original.path }
            }
        }
        return kept
    }

    /// The largest file the mask reads, at seed and at homecoming alike.
    static let maximumFileBytes = 1 << 20

    /// Homecoming at the cage: before the box volume is published home,
    /// every candidate that still holds placeholders gets the saved file's
    /// real values back (``restore(boxText:savedText:kind:)``), so a
    /// placeholder never lands on the user's key. Needs no manifest (a
    /// recovered box has none): the saved tree is the source of truth.
    /// Runs when no box runtime is left, since the real values are written
    /// into the box. False when a file that needed it could not be
    /// rewritten; the caller then publishes nothing.
    static func unmaskTree(boxRoot: String, savedRoot: String, maximumBytes: Int = maximumFileBytes) -> Bool {
        for path in candidates(listTree(boxRoot)) {
            guard let kind = ProjectSecretMask.kind(ofPath: path),
                let boxData = read(path, in: boxRoot, limit: maximumBytes),
                SecretPlaceholder.occurrences(in: Array(boxData)).isEmpty == false,
                let boxText = String(data: boxData, encoding: .utf8),
                let savedData = read(path, in: savedRoot, limit: maximumBytes),
                let savedText = String(data: savedData, encoding: .utf8)
            else { continue }
            let restored = restore(boxText: boxText, savedText: savedText, kind: kind)
            if restored != boxText, rewrite(path, in: boxRoot, text: restored) == false { return false }
        }
        return true
    }

    /// Whether the box file at `boxPath` differs from the saved one only by
    /// the placeholders the box copy put in: the review shows it unchanged.
    static func differsOnlyByMask(_ relative: String, savedPath: String, boxPath: String) -> Bool {
        guard let kind = ProjectSecretMask.kind(ofPath: relative),
            let boxData = BoxFileRead.contents(boxPath, limit: maximumFileBytes),
            SecretPlaceholder.occurrences(in: Array(boxData)).isEmpty == false,
            let boxText = String(data: boxData, encoding: .utf8),
            let savedData = BoxFileRead.contents(savedPath, limit: maximumFileBytes),
            let savedText = String(data: savedData, encoding: .utf8)
        else { return false }
        return restore(boxText: boxText, savedText: savedText, kind: kind) == savedText
    }

    /// Regular files under `root` the mask may read, as relative paths:
    /// never through a link, never into a skipped folder, at most five
    /// names deep, plus `.git/config` at the top.
    static func listTree(_ root: String) -> [String] {
        var found: [String] = []
        var pending = [""]
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
            for name in names.sorted() {
                let child = relative.isEmpty ? name : relative + "/" + name
                switch BoxHomecomingScan.entry(at: root + "/" + child)?.kind {
                case .file?:
                    found.append(child)
                case .directory?:
                    if skippedFolders.contains(name) == false, child.split(separator: "/").count <= 4 {
                        pending.append(child)
                    }
                default:
                    continue
                }
            }
        }
        if BoxHomecomingScan.entry(at: root + "/.git")?.kind == .directory,
            BoxHomecomingScan.entry(at: root + "/.git/config")?.kind == .file
        {
            found.append(".git/config")
        }
        return found.sorted()
    }

    /// The bytes of the regular file `root/relative`, reached one folder at
    /// a time without following a link; nil past `limit`.
    static func read(_ relative: String, in root: String, limit: Int) -> Data? {
        var data: Data?
        _ = BoxFolder.with(BoxPath.parent(relative), in: root, making: .existing) { folder in
            let file = openat(folder, BoxPath.name(relative), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { return false }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
            data = BoxFileRead.contents(descriptor: file, limit: limit)
            return data != nil
        }
        return data
    }

    /// Replaces the regular file `root/relative` with `text`, keeping its
    /// mode: written beside it under the homecoming's unfinished-copy name
    /// (a leftover is dropped by the next review) and renamed over it.
    static func rewrite(_ relative: String, in root: String, text: String) -> Bool {
        let name = BoxPath.name(relative)
        return BoxFolder.with(BoxPath.parent(relative), in: root, making: .existing) { folder in
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else {
                return false
            }
            let temporary = BoxHomecomingApply.unfinishedPrefix + UUID().uuidString
            let output = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { return false }
            let bytes = Array(text.utf8)
            var written = 0
            var ok = true
            while written < bytes.count {
                let wrote = bytes.withUnsafeBytes { write(output, $0.baseAddress.map { $0 + written }, bytes.count - written) }
                if wrote < 0, errno == EINTR { continue }
                guard wrote > 0 else {
                    ok = false
                    break
                }
                written += wrote
            }
            if fchmod(output, info.st_mode & 0o7777) != 0 { ok = false }
            if close(output) != 0 { ok = false }
            guard ok, renameat(folder, temporary, folder, name) == 0 else {
                unlinkat(folder, temporary, 0)
                return false
            }
            return true
        }
    }

    /// Homecoming: the box's text with placeholders replaced by the values
    /// the saved file holds under the same names, in order. A value the
    /// agent changed (no placeholder left) is kept as the agent wrote it.
    static func restore(boxText: String, savedText: String, kind: ProjectSecretMask.FileKind) -> String {
        var saved: [String: [String]] = [:]
        _ = ProjectSecretMask.mask(savedText, kind: kind) { name, value, _ in
            saved[name, default: []].append(value)
            return nil
        }
        var used: [String: Int] = [:]
        let keyed = ProjectSecretMask.mask(boxText, kind: kind) { name, value, _ in
            let index = used[name, default: 0]
            used[name] = index + 1
            guard SecretPlaceholder.occurrences(in: Array(value.utf8)).isEmpty == false,
                let values = saved[name], index < values.count
            else { return nil }
            return values[index]
        }.text
        return restoreURLPasswords(keyed, savedText: savedText)
    }

    /// URL passwords (`scheme://user:PASSWORD@host`) the mask replaced: the
    /// mask itself skips a password that is already a placeholder, so they
    /// are matched here by the rest of the authority (`user@host`), in order.
    static func restoreURLPasswords(_ boxText: String, savedText: String) -> String {
        var saved: [String: [String]] = [:]
        _ = rewriteURLPasswords(savedText) { key, password in
            saved[key, default: []].append(password)
            return nil
        }
        var used: [String: Int] = [:]
        return rewriteURLPasswords(boxText) { key, password in
            guard SecretPlaceholder.occurrences(in: Array(password.utf8)).isEmpty == false else { return nil }
            let index = used[key, default: 0]
            used[key] = index + 1
            guard let values = saved[key], index < values.count else { return nil }
            return values[index]
        }
    }

    /// `text` with each URL password replaced by what `replace` returns for
    /// it (nil keeps it), `replace` getting the authority without the
    /// password as its key. Authorities end where `ProjectSecretMask` ends them.
    private static func rewriteURLPasswords(_ text: String, _ replace: (String, String) -> String?) -> String {
        var out = ""
        var rest = Substring(text)
        while let scheme = rest.range(of: "://") {
            out += rest[..<scheme.upperBound]
            rest = rest[scheme.upperBound...]
            let end = rest.firstIndex(where: { "/?# \t\"'\n".contains($0) }) ?? rest.endIndex
            let authority = rest[..<end]
            guard let at = authority.lastIndex(of: "@"), let colon = authority[..<at].firstIndex(of: ":") else { continue }
            let password = String(authority[authority.index(after: colon)..<at])
            let key = String(authority[..<colon]) + String(authority[at...])
            guard password.isEmpty == false, let replacement = replace(key, password) else { continue }
            out += String(authority[...colon]) + replacement
            rest = rest[at...]
        }
        return out + rest
    }
}

/// How the box copy mints its placeholders.
enum BoxMaskMint {
    /// Keeps the issuer prefix; for a name rv knows a gateway for, uses that
    /// provider's prefix (when it has one) and records the gateway.
    static func standard(_ file: String, _ name: String, _ value: String, _ prefix: String) -> BoxCopySecretMask.Swap? {
        // Already a placeholder (a second pass): leave it.
        guard SecretPlaceholder.occurrences(in: Array(value.utf8)).isEmpty, value.isEmpty == false else { return nil }
        let gateway = KnownSecretDefaults.gateway(for: name)
        let chosen = gateway.map { $0.placeholderPrefix.isEmpty ? prefix : $0.placeholderPrefix } ?? prefix
        return BoxCopySecretMask.Swap(
            file: file, name: name, placeholder: SecretPlaceholder.mint(prefix: chosen), value: value, gateway: gateway)
    }
}

extension SecretLaunchBroker {
    /// Registers the gateway swap for every masked value rv knows an
    /// upstream for, and returns them as a lease: the launch binds it like
    /// any other (runtime, process group, approver, edge rules) and its
    /// environment carries each base-URL variable pointing at the gateway.
    /// Values with no known upstream stay masked with no swap (the summary
    /// line says non-HTTPS secrets fail in the box).
    ///
    /// The box copy is one per project, so its placeholders are too, and a
    /// gateway entry answers to one runtime: a placeholder another live
    /// runtime already holds is skipped (that runtime keeps it; the swap
    /// moves to the next launch once it ends). A base-URL variable the
    /// launch already sets (`taken`, such as the agent's own login) is
    /// never overridden; its swap is skipped too, since nothing would reach it.
    func leaseMasked(_ manifest: BoxCopySecretMask.Manifest, taken: Set<String> = []) -> SecretLease {
        var placeholders: [SecretPlaceholder] = []
        var environment: [(name: String, value: String)] = []
        var realValues: [SecretValue] = []
        for swap in manifest.swaps {
            guard let gateway = swap.gateway, taken.contains(gateway.baseURLEnv) == false,
                isRegisteredWithGateway(swap.placeholder) == false,
                let upstream = URL(string: gateway.upstream),
                let value = SecretValue(swap.value), let baseURL = startedGatewayBaseURL(secret: swap.name)
            else { continue }
            registerWithGateway(swap.placeholder, entry: SecretGateway.Entry(
                secret: swap.name, prefix: swap.placeholder.prefix, value: value, upstream: upstream,
                fingerprint: nil, runtime: nil, rules: gateway.allow.flatMap(\.rules)))
            placeholders.append(swap.placeholder)
            realValues.append(value)
            if environment.contains(where: { $0.name == gateway.baseURLEnv }) == false {
                environment.append((gateway.baseURLEnv, baseURL))
            }
        }
        return SecretLease(placeholders: placeholders, environment: environment, realValues: realValues)
    }
}

extension SecretLease {
    /// This lease and `other` as one (a launch's secrets plus its box copy's masked keys).
    func merging(_ other: SecretLease) -> SecretLease {
        SecretLease(
            placeholders: placeholders + other.placeholders, environment: environment + other.environment,
            realValues: realValues + other.realValues, definitions: definitions + other.definitions)
    }
}
