import Foundation
import RVDomain

/// An agent reads a secret straight out of a store its user is signed in to
/// (Chris, 22 Dec 2026): the Mac's Keychain (`security`), 1Password (`op`)
/// or Varlock. `readsStore` is true only for a command that prints or
/// writes out the value itself:
/// - `security find-generic-password` and `find-internet-password` with
///   `-w` or `-g`, `dump-keychain -d`, and `export` of anything but
///   certificates and public keys;
/// - `op read`, `op inject`, `op document get <name>`, and `op item get` with
///   `--reveal`, `--otp` or `--format json` (which conceals nothing);
/// - `varlock printenv`, `varlock reveal`, and `varlock load` in a format
///   that holds the values, unless `--agent` redacts them.
///
/// A command that hands the value to a program and hides it from the
/// output (`op run`, `varlock run`) runs, and so does looking up what is
/// there without its value (`security find-identity`, `op item list`).
///
/// Like `SecretServiceGuard`, its Linux twin, it is a `core.secrets` deny
/// that no allow-once unlocks. It does not see a program that calls the
/// store itself, nor a script file that runs one of these.
public enum SecretStoreReadGuard {
    static let patternName = "secret-store-read"
    public static let ruleID = RuleID(pack: .coreSecrets, pattern: patternName)
    static let reason =
        "Reading a key straight out of the Keychain or a password manager is not allowed. "
        + "Run the program that needs it with rv run <command>."

    public static func readsStore(_ command: ShellCommand) -> Bool {
        let folded = foldHiddenMentions(command.rawValue)
        guard mayNameStore(folded) else { return false }
        return launchedCommandHeads(command.rawValue).contains { launched in
            // Too deep to follow: what the text says decides.
            if launched.truncated { return plainReads.contains { folded.contains($0) } }
            guard let head = launched.guardArgv.first else { return false }
            let words = launched.guardArgv.dropFirst().map(unescapeBackslashPairs)
            switch commandName(head) {
            case "security": return keychain(words)
            case "op": return onePassword(words)
            case "varlock": return varlock(words)
            case let runner where packageRunners.contains(runner): return packageRun(words)
            default: return launched.headIsDynamic && keychain(words)
            }
        }
    }

    static func match(searchText: String) -> RuleMatch {
        RuleMatch(ruleID: ruleID, severity: .high, reason: reason, regex: nil, matchedText: nil, searchText: searchText)
    }

    private static let plainReads = [
        "find-generic-password", "find-internet-password", "op read ", "op inject", "varlock printenv", "varlock reveal",
    ]

    /// Cheap screen before every launched command is parsed: false only
    /// when no word could be one of the three tools.
    static func mayNameStore(_ folded: String) -> Bool {
        let plain = folded.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\\", with: "")
        if plain.contains("security") || plain.contains("varlock") || plain.contains("$'") || plain.contains("-password") {
            return true
        }
        return plain.split(whereSeparator: { $0.isLetter == false && $0.isNumber == false && $0 != "-" && $0 != "_" })
            .contains("op")
    }

    // MARK: The Keychain

    private static func keychain(_ words: [String]) -> Bool {
        // `security [-hilqv] [-p prompt] <command>`.
        var index = 0
        while index < words.count, words[index].hasPrefix("-") { index += words[index] == "-p" ? 2 : 1 }
        guard index < words.count else { return false }
        let rest = Array(words[(index + 1)...])
        switch words[index] {
        case "find-generic-password", "find-internet-password":
            return flags(rest, valued: "acCdDGjlpPrst").contains { $0 == "w" || $0 == "g" }
        case "dump-keychain":
            return flags(rest, valued: "").contains("d")
        case "export":
            guard let at = rest.firstIndex(of: "-t"), at + 1 < rest.count else { return true }
            return ["certs", "pubkeys"].contains(rest[at + 1].lowercased()) == false
        default:
            return false
        }
    }

    /// The single-letter options in `words`, read as `getopt` does: a
    /// letter in `valued` takes the rest of its word, or the next one.
    private static func flags(_ words: [String], valued: String) -> Set<Character> {
        var found: Set<Character> = []
        var index = 0
        while index < words.count {
            let word = words[index]
            index += 1
            guard word.hasPrefix("-"), word.count > 1 else { continue }
            if word == "--" { break }
            let letters = Array(word.dropFirst())
            for (offset, letter) in letters.enumerated() {
                found.insert(letter)
                guard valued.contains(letter) else { continue }
                if offset == letters.count - 1 { index += 1 }
                break
            }
        }
        return found
    }

    // MARK: 1Password

    private static func onePassword(_ words: [String]) -> Bool {
        let (verbs, options) = split(words, valued: ["--account", "--config", "--encoding", "--format", "--session", "--vault", "--fields"])
        guard options["--help"] == nil, options["-h"] == nil else { return false }
        switch verbs.prefix(2) {
        case let verb where verb.first == "read" || verb.first == "inject": return true
        case ["document", "get"], ["documents", "get"]: return verbs.count > 2
        case ["item", "get"], ["items", "get"]:
            return options["--reveal"].map { $0 != "false" } ?? false || options["--otp"] != nil
                || options["--format"]?.lowercased() == "json"
        default: return false
        }
    }

    // MARK: Varlock

    private static func varlock(_ words: [String]) -> Bool {
        let (verbs, options) = split(words, valued: ["--format", "-f", "--env", "--path", "-p", "--filter", "--template", "-t"])
        guard options["--help"] == nil, options["-h"] == nil else { return false }
        switch verbs.first {
        case "printenv", "reveal": return true
        case "load":
            guard options["--agent"] == nil, let format = options["--format"] ?? options["-f"] else { return false }
            return format != "pretty"
        default: return false
        }
    }

    private static let packageRunners: Set<String> = ["npx", "bunx", "pnpx", "npm", "pnpm", "yarn", "bun"]

    /// `npx varlock printenv KEY`, `pnpm exec varlock …`, `npx -y varlock@latest …`.
    private static func packageRun(_ words: [String]) -> Bool {
        guard let at = words.firstIndex(where: { $0.hasPrefix("-") == false && ["exec", "dlx", "x", "run"].contains($0) == false }),
            words[at] == "varlock" || words[at].hasPrefix("varlock@")
        else { return false }
        return varlock(Array(words[(at + 1)...]))
    }

    /// The words that are not options, up to `--`, and the options with
    /// their values (`--format json`, `--format=json`); "" for a bare one.
    private static func split(_ words: [String], valued: Set<String>) -> (verbs: [String], options: [String: String]) {
        var verbs: [String] = []
        var options: [String: String] = [:]
        var index = 0
        while index < words.count, words[index] != "--" {
            let word = words[index]
            index += 1
            guard word.hasPrefix("-"), word.count > 1 else {
                verbs.append(word)
                continue
            }
            if let equals = word.firstIndex(of: "=") {
                options[String(word[..<equals])] = String(word[word.index(after: equals)...])
            } else if valued.contains(word), index < words.count {
                options[word] = words[index]
                index += 1
            } else {
                options[word] = ""
            }
        }
        return (verbs, options)
    }
}
