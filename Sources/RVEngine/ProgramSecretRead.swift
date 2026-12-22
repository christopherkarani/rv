import Foundation
import RVDomain

/// A program rv cannot read that names a key or login stops, as `cat
/// ~/.ssh/id_rsa` does (Chris, 21 Dec 2026, from the PR 806 review: "A
/// python/node one-liner that names ~/.ssh, ~/.aws, ~/.gnupg, .netrc, git or
/// gh credentials, or rv's own files stops like `cat ~/.ssh/id_rsa` does").
/// Once the agent has read a key, no copy takes it back.
///
/// A stop-list rule of `core.secrets` (`HostStopList` consults it on the
/// lean route): the text of each program an interpreter runs (`python3 -c`,
/// `node -e`, `perl -e`, a heredoc or piped program), and the whole command
/// when rv could not read it, names a path in `SecretPathCatalog.dayOne`
/// (everything `cat` stops on) or calls `security find-…`/`dump-…`.
/// Environment reads (`process.env`, `os.environ`) are not the `.env` file,
/// and `.env.example`, `.env.sample` and `.env.template` stay quiet. In rv's
/// config folder a program may name only its logs: the decisions folder and
/// the `.jsonl`/`.log` files that hold no key (`isRVLogName`). Chris, 22 Dec
/// 2026 ("Run them"): a program that names rv's logs runs on the lean route,
/// though rv cannot prove it only reads them; one that names `config.json`,
/// `mcp.json` or a file holding a key, token or login stops, since a program
/// may write what it names.
///
/// The scan reads text, so it is broad on purpose: a path in a string
/// counts as much as a call. Text past `maxScanned`, or a pattern that does
/// not compile, is a hit: nothing runs on text nobody looked at.
public enum ProgramSecretRead {
    public static let pattern = "program-reads-secret"
    public static let ruleID = RuleID(pack: .coreSecrets, pattern: pattern)
    public static let reason = "This program reads your keys or logins; reading one can't be taken back."

    /// Bytes read at most; past this the text counts as a hit.
    public static let maxScanned = 256 * 1024

    /// Whether a program in `command` names a key or login. `unread`: rv
    /// could not read the command through (a can't-read verdict), so its
    /// whole text counts as program text.
    public static func reads(_ command: ShellCommand, unread: Bool) -> Bool {
        let raw = command.rawValue
        if unread, names(raw) { return true }
        let inline = launchedCommands(raw).contains { argv in
            guard case .script(_, let body)? = inlineProgram(argv) else { return false }
            return names(body)
        }
        return inline || stdinProgramMatches(raw, opaque: false) { text, _ in names(text) }
    }

    /// The stop, for a command `reads` holds.
    public static func verdict(matchingView: MatchingView) -> EvaluationResult {
        let matched = RuleMatch(
            ruleID: ruleID, severity: .high, reason: reason, regex: nil, matchedText: nil,
            searchText: matchingView.rawValue)
        return EvaluationResult(
            outcome: .deny(Deny(ruleID: ruleID, reason: reason), matched: matched), matchingView: matchingView)
    }

    /// Whether `text`, a program or a command, names a key or login, or a
    /// file in rv's config folder that is not one of its logs.
    public static func names(_ text: String) -> Bool {
        guard text.utf8.count <= maxScanned, let secrets = secretPaths, let rvConfig = rvConfigFolder else {
            return true
        }
        let range = NSRange(text.startIndex..., in: text)
        if secrets.firstMatch(in: text, range: range) != nil { return true }
        let climbs = text.contains("../") || text.contains("/..")
        for match in rvConfig.matches(in: text, range: range) {
            guard let found = Range(match.range, in: text) else { return true }
            if climbs || readableRVConfigNamed(after: found.upperBound, in: text) == false { return true }
        }
        return false
    }

    /// Whether what follows `.config/rv` at `start` names one of its logs:
    /// `/decisions/2026-12-21.jsonl` up to the string's end. The folder
    /// itself (`os.listdir(home + '/.config/rv')`) or a name built at run
    /// time (`'/.config/rv/' + name`) may reach any of its files.
    private static func readableRVConfigNamed(after start: String.Index, in text: String) -> Bool {
        guard start < text.endIndex, text[start] == "/" else { return false }
        let rest = text[text.index(after: start)...].prefix { pathEnds.contains($0) == false && $0.isWhitespace == false }
        return isRVLogName(String(rest))
    }

    /// Whether `rest`, a path inside rv's config folder as written, names
    /// one of its logs: a readable name (`SecretPathGuard
    /// .isReadableRVConfigName`, so no key, token or login, no `..`, no
    /// glob outside a log folder) that is the decisions folder, a path in
    /// it, or a `.jsonl` or `.log` file. `config.json` and the kernel images
    /// are readable to `cat` but are no log: a program could rewrite them.
    static func isRVLogName(_ rest: String) -> Bool {
        guard SecretPathGuard.isReadableRVConfigName(rest) else { return false }
        if rest == "decisions" || rest.hasPrefix("decisions/") { return true }
        let last = rest.split(separator: "/").last.map { $0.lowercased() } ?? ""
        return last.hasSuffix(".jsonl") || last.hasSuffix(".log")
    }

    private static let pathEnds: Set<Character> = ["'", "\"", "`", ")", "(", ",", ";", "+", "]", "[", "}", "{", "<", ">", "|", "&"]

    /// Every catalog path but rv's config folder, plus the Keychain tool.
    private static let secretPaths: NSRegularExpression? = {
        let names = SecretPathCatalog.dayOne.rules.compactMap { rule -> String? in
            switch rule.kind {
            case .basename(let name):
                // A name in a path or a string: `".npmrc"`, `/id_rsa`; a
                // dot name also after a blank (`cat .env`).
                let before = name.hasPrefix(".") ? #"(?<=[/'"\s])"# : #"(?<=[/'"])"#
                return before + NSRegularExpression.escapedPattern(for: name) + #"(?![\w.-])"#
            case .envVariant:
                return #"(?<=[/'"\s])\.env\.(?!(?:example|sample|template)\b)[\w-]"#
            case .homeSuffix(let parts), .hostAuth(let parts):
                guard parts != rvConfigParts else { return nil }
                return #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: parts.joined(separator: "/"))
                    + #"(?![\w-])"#
            }
        }
        let pattern = (names + [#"\bsecurity\s+(?:find|dump)-"#, #"['"]security['"]\s*,\s*['"](?:find|dump)-"#])
            .joined(separator: "|")
        // swallow: a nil pattern makes `names` report a hit.
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let rvConfigParts = [".config", "rv"]

    // swallow: a nil pattern makes `names` report a hit.
    private static let rvConfigFolder = try? NSRegularExpression(
        pattern: #"(?<![\w.-])\.config/rv(?![\w-])"#, options: [.caseInsensitive])
}
