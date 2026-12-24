#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// One leaked key the commit check can keep instead.
struct LeakOffer: Sendable, Equatable {
    var path: String
    var line: Int
    var key: RecognisedKey
    /// The name rv keeps it under, which the rewritten line reads.
    var name: String
    var value: FoundKeyValue
}

/// What "Keep it instead?" would do: keep each key and write each file's
/// new text. Pure. Offered only when every finding is a key rv recognises,
/// alone on a line it knows how to rewrite, in a file whose staged copy is
/// the file on disk (so restaging adds nothing else). Anything less is nil,
/// and the commit check keeps today's stop.
struct LeakPlan: Sendable, Equatable {
    var offers: [LeakOffer]
    /// Path → the file's new bytes.
    var files: [String: Data]
    /// Path → the bytes the plan was made from (staged, and on disk).
    var originals: [String: Data] = [:]

    static func make(
        findings: [SecretLeakFinding], defined: Set<String>, staged: (String) -> [UInt8]?,
        worktree: (String) -> [UInt8]?
    ) -> LeakPlan? {
        guard findings.isEmpty == false else { return nil }
        var offers: [LeakOffer] = []
        var lines: [String: [String]] = [:]
        var texts: [String: String] = [:]
        var names: [String: FoundKeyValue] = [:]
        var originals: [String: Data] = [:]
        for finding in findings {
            // A value rv already keeps: today's "use it" line, never a second copy.
            guard defined.contains(finding.secret) == false, let language = LeakLanguage(path: finding.path) else {
                return nil
            }
            if lines[finding.path] == nil {
                guard let bytes = staged(finding.path), worktree(finding.path) == bytes,
                    let text = String(bytes: bytes, encoding: .utf8)
                else { return nil }
                texts[finding.path] = text
                originals[finding.path] = Data(bytes)
                lines[finding.path] = text.components(separatedBy: "\n")
            }
            guard var fileLines = lines[finding.path], let text = texts[finding.path],
                finding.line >= 1, finding.line <= fileLines.count
            else { return nil }
            var line = fileLines[finding.line - 1]
            let carriage = line.hasSuffix("\r")
            if carriage { line.removeLast() }
            let keys = KeyFingerprint.keys(in: line)
            guard keys.count == 1, let found = keys.first, defined.contains(found.key.provider.secretName) == false,
                let rewritten = LeakRewrite.rewrite(
                    line: line, token: found.value, name: found.key.provider.secretName, language: language, file: text)
            else { return nil }
            let value = FoundKeyValue(found.value)
            // One name, one value: two different keys never share a name.
            if let earlier = names[rewritten.name], earlier != value { return nil }
            guard defined.contains(rewritten.name) == false else { return nil }
            // `OPENAI_API_KEY=sk-ant-…`: a well-known name that sends elsewhere is never kept for another provider.
            if rewritten.name != found.key.provider.secretName,
                let own = KnownSecretDefaults.gateway(for: rewritten.name),
                let theirs = KnownSecretDefaults.gateway(for: found.key.provider.secretName),
                URL(string: own.upstream)?.host != URL(string: theirs.upstream)?.host
            {
                return nil
            }
            names[rewritten.name] = value
            fileLines[finding.line - 1] = rewritten.line + (carriage ? "\r" : "")
            lines[finding.path] = fileLines
            offers.append(LeakOffer(
                path: finding.path, line: finding.line, key: found.key, name: rewritten.name, value: value))
        }
        return LeakPlan(
            offers: offers, files: lines.mapValues { Data($0.joined(separator: "\n").utf8) }, originals: originals)
    }
}

/// The words of "A leak becomes a keep" (v6c). No value ever.
enum LeakScreen {
    /// `◆ rv config.ts:3 holds a real Anthropic key. Keep it instead? ⏎ `,
    /// one line per key, the question on the last.
    static func question(_ offers: [LeakOffer]) -> String {
        offers.enumerated().map { index, offer in
            let place = "\(DisplayedText.field(offer.path)):\(offer.line)"
            let head = "◆ rv \(place) holds a real \(offer.key.provider.displayName) \(offer.key.kind)."
            guard index == offers.count - 1 else { return head + "\n" }
            return head + (offers.count == 1 ? " Keep it instead? ⏎ " : " Keep them instead? ⏎ ")
        }.joined()
    }

    static let done = "✓ Kept, line rewritten, committed.\n"
    static let doneMany = "✓ Kept, lines rewritten, committed.\n"

    static func changed(_ path: String) -> String {
        "✕ \(DisplayedText.field(path)) changed while rv asked · nothing rewritten; the key is kept\n"
    }
}

/// The commit check with the offer. Today's scan runs first, unchanged;
/// only when it stops the commit, at the owner's own terminal (no agent
/// markers, not CI), and every finding is a key rv can keep, does it ask.
/// Enter keeps the keys, rewrites the lines, restages the files and scans
/// again: the commit goes on only when that second scan is clean.
enum LeakKeep {
    /// Everything the offer touches outside the plan.
    struct Seams: Sendable {
        var gate: @Sendable () -> KeysGate
        var ask: @Sendable (String) -> String?
        var checker: KeyChecker
        var staged: @Sendable (String) -> [UInt8]?
        var worktree: @Sendable (String) -> [UInt8]?
        var write: @Sendable (String, Data) -> Bool
        /// Stages exactly these bytes at each path (never a pathspec, never the worktree).
        var restage: @Sendable ([String: Data]) -> Bool
        /// Touch ID or the login password; the terminal gate alone is not proof.
        var owner: KeepOwnerCheck
        /// False for `git commit -- <paths>`: git hands the hook a temporary
        /// index, and restaging it would leave the key in `.git/index`.
        var commitsTheIndex: @Sendable () -> Bool
        /// The scan the hook runs: text, and whether it stops the commit.
        var scan: @Sendable () -> Result<(text: String, failed: Bool), CommandFailure>
        var findings: @Sendable () -> [SecretLeakFinding]?

        static func live(workTree: URL, secrets: SecretsEnvironment, palette: Palette) -> Seams {
            let environment = ProcessInfo.processInfo.environment
            let terminal = KeysTerminal.current()
            return Seams(
                gate: {
                    KeysGate.decide(
                        interactive: terminal.isInteractive(), agents: AgentHostMarkers.callingHosts(in: environment),
                        ci: (environment["CI"] ?? "").isEmpty == false)
                },
                ask: { question in
                    CommandContext.writeStdout(question)
                    return terminal.readAnswer()
                },
                checker: .live,
                staged: { SecretGitHook.stagedContents(workTree: workTree, path: $0) },
                worktree: { path in
                    readRegularFile(path, in: workTree, limit: SecretLeakScanner.maximumFileBytes).map { Array($0) }
                },
                write: { path, data in overwrite(path, in: workTree, with: data) },
                restage: { SecretGitHook.restage(workTree: workTree, contents: $0) },
                owner: .live,
                commitsTheIndex: { SecretGitHook.commitsTheRealIndex(workTree: workTree) },
                scan: { SecretsRun.hookRun(workTree: workTree, environment: secrets, palette: palette) },
                findings: { LeakKeep.findings(workTree: workTree, secrets: secrets) })
        }
    }

    static func hookRun(
        secrets: SecretsEnvironment, seams: Seams
    ) async -> Result<(text: String, failed: Bool), CommandFailure> {
        let first = seams.scan()
        guard case .success(let stopped) = first, stopped.failed, seams.gate() == .open, seams.commitsTheIndex(),
            case .success(let configuration) = SecretsRun.configuration(secrets),
            let findings = seams.findings(),
            let plan = LeakPlan.make(
                findings: findings, defined: Set(configuration.secrets.map(\.name)), staged: seams.staged,
                worktree: seams.worktree)
        else { return first }

        // No answer (Ctrl-D, the time limit) is a no.
        let answer = seams.ask(LeakScreen.question(plan.offers))?.trimmingCharacters(in: .whitespaces).lowercased()
        guard let answer, answer.isEmpty || answer == "y" || answer == "yes" else {
            return .success((stopped.text, true))
        }
        let names = plan.offers.map(\.name).reduce(into: [String]()) { if $0.contains($1) == false { $0.append($1) } }
        // Repo paths are untrusted text: escaped, as on the question line.
        let places = plan.offers.map { "\($0.key.phrase) at \(DisplayedText.field($0.path)):\($0.line)" }
            .joined(separator: ", ")
        let authority: ChangeAuthority
        switch await seams.owner.confirm(KeepOwnerCheck.summary(names, origin: places)) {
        case .approved(let approval): authority = .owner(approval)
        case .refused(let why): return .success((KeepScreen.ownerRefused(why) + stopped.text, true))
        }
        var kept: Set<String> = []
        for offer in plan.offers where kept.contains(offer.name) == false {
            let keep = KeepPlan(
                name: offer.name, recognised: offer.key,
                definition: KnownSecretDefaults.gateway(for: offer.key.provider.secretName).map(KeepPlan.definition))
            guard keep.definition != nil else { return .success((stopped.text, true)) }
            switch KeepCore.keep(
                keep, value: offer.value, secrets: secrets, checker: seams.checker,
                description: "kept by rv from \(offer.path):\(offer.line)", by: authority)
            {
            case .kept: kept.insert(offer.name)
            case .rejected(let check):
                return .success((KeepScreen.rejected(offer.key, check: check)
                    .replacingOccurrences(of: KeepScreen.rejectedNext, with: "\n") + stopped.text, true))
            case .failed(let reason):
                return .success((KeepScreen.notStored(offer.name, reason: reason) + stopped.text, true))
            }
        }
        let paths = plan.files.keys.sorted()
        // The question waited on a person and a provider: the files must
        // still be what the plan was made from, staged and on disk.
        for path in paths {
            let original = plan.originals[path].map { Array($0) }
            guard original != nil, seams.staged(path) == original, seams.worktree(path) == original else {
                return .success((LeakScreen.changed(path) + stopped.text, true))
            }
        }
        for path in paths {
            guard let data = plan.files[path], seams.write(path, data) else {
                return .success(("✕ \(DisplayedText.field(path)) could not be rewritten; the key is kept\n" + stopped.text, true))
            }
        }
        guard seams.restage(plan.files) else {
            return .success(("✕ could not stage the rewritten files; the key is kept\n" + stopped.text, true))
        }
        // Never weaker: the commit goes on only if the same scan is clean now.
        let second = seams.scan()
        guard case .success(let again) = second, again.failed == false else { return second }
        return .success((plan.files.count == 1 && plan.offers.count == 1 ? LeakScreen.done : LeakScreen.doneMany, false))
    }

    /// The same findings the hook's scan stops on.
    static func findings(workTree: URL, secrets: SecretsEnvironment) -> [SecretLeakFinding]? {
        guard case .success(let configuration) = SecretsRun.configuration(secrets),
            case .success(let resolved) = SecretsRun.scannableValues(
                configuration, environment: secrets, skippedPrefix: ""),
            case .success(let report) = SecretGitHook.scan(workTree: workTree, secrets: resolved.values)
        else { return nil }
        return report.findings
    }

    /// `root/path`, only when no directory on the way is a symlink: the
    /// real path of its parent is the real root plus the path's own
    /// directories. The file itself is then opened with `O_NOFOLLOW`.
    static func contained(_ path: String, in root: URL) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/") == false, parts.isEmpty == false,
            parts.allSatisfy({ $0.isEmpty == false && $0 != "." && $0 != ".." })
        else { return nil }
        func real(_ url: URL) -> String? {
            guard let resolved = realpath(url.path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        guard let top = real(root) else { return nil }
        let directories = parts.dropLast().joined(separator: "/")
        let parent = directories.isEmpty ? root : root.appendingPathComponent(directories, isDirectory: true)
        let expected = directories.isEmpty ? top : (top == "/" ? "/" : top + "/") + directories
        guard real(parent) == expected else { return nil }
        return root.appendingPathComponent(path)
    }

    /// `path` under `root`, opened one directory at a time with
    /// `openat(O_DIRECTORY | O_NOFOLLOW)` and the file with `O_NOFOLLOW`, so
    /// no symlink anywhere on the way is followed even if one appears after
    /// `contained` looked. -1 when anything on the way is not plain.
    static func openBeneath(_ path: String, in root: URL, flags: Int32) -> Int32 {
        guard contained(path, in: root) != nil else { return -1 }
        let parts = path.split(separator: "/").map(String.init)
        guard let last = parts.last else { return -1 }
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return -1 }
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(directory)
            guard next >= 0 else { return -1 }
            directory = next
        }
        let fd = openat(directory, last, flags | O_NOFOLLOW | O_CLOEXEC)
        close(directory)
        return fd
    }

    /// A plain file: regular, one link (a hard link could point outside the repository).
    static func isPlainFile(_ fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { return nil }
        return info
    }

    /// A plain file's bytes under `root`, or nil past `limit`.
    static func readRegularFile(_ path: String, in root: URL, limit: Int) -> Data? {
        let fd = openBeneath(path, in: root, flags: O_RDONLY)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let info = isPlainFile(fd), Int(info.st_size) <= limit else { return nil }
        guard let data = try? handle.readToEnd() ?? Data(), data.count <= limit else { return nil }
        return data
    }

    /// The file's bytes replaced in place, so its mode and owner stay.
    static func overwrite(_ path: String, in root: URL, with data: Data) -> Bool {
        let fd = openBeneath(path, in: root, flags: O_WRONLY)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard isPlainFile(fd) != nil else { return false }
        do {
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            return true
        } catch {
            return false
        }
    }
}
