import RVDomain

/// "never run vercel remove": a command spelled out, for any tool rv has no
/// words of its own for (approved 22 Dec 2026). The rule stops that program
/// with those subcommands, whatever flags and arguments go with them.
extension PlainEnglishRuleCompiler {
    /// Pack of the rules this drafts.
    public static let commandPack = PackID(unchecked: "typed.command")

    /// Words that say "run", so the next word is a program.
    private static let runWords: Set<String> = ["run", "use", "execute", "call", "launch"]

    /// Programs a sentence may name with no "run" before them.
    private static let programs: Set<String> = [
        "npm", "npx", "yarn", "pnpm", "bun", "pip", "pip3", "uv", "cargo", "docker", "podman", "kubectl", "helm",
        "terraform", "tofu", "pulumi", "psql", "mysql", "sqlite3", "mongosh", "curl", "wget", "ssh", "scp", "rsync",
        "brew", "aws", "gcloud", "az", "gh", "glab", "vercel", "netlify", "fly", "flyctl", "railway", "wrangler",
        "firebase", "supabase", "heroku", "stripe", "make", "diskutil", "launchctl", "xcodebuild", "xcrun",
        "fastlane", "dropdb", "redis-cli",
    ]

    /// Programs the grammar reads itself, and launchers that only run
    /// another program (a rule on one would never match).
    private static let notHere: Set<String> = [
        "git", "rm", "rmdir", "unlink", "mv", "sudo", "doas", "env", "command", "exec", "nohup", "time", "nice", "timeout",
        "builtin", "xargs", "sh", "bash", "zsh", "eval", "rv",
    ]

    /// Words of a sentence, not of a command: with one of these the rest is
    /// more than a command, and guessing would save the wrong rule.
    private static let prose: Set<String> = [
        "to", "on", "onto", "into", "in", "at", "for", "of", "by", "with", "without", "from", "before", "after",
        "when", "while", "until", "if", "the", "a", "an", "my", "your", "our", "any", "every", "all", "and", "or", "nor",
        "outside", "inside", "anything", "everything", "that", "this", "it", "them", "again", "ever", "against",
        "except", "unless", "but", "besides", "excluding",
    ]

    private static let longest = 6

    /// The rule for a spelled-out command, a refusal when the sentence asks
    /// for more than stopping it, or nil when it isn't one.
    static func command(_ words: [Word], verdict: TypedRuleVerdict, english: String) -> Draft? {
        var rest = words[...]
        while let first = rest.first, ["agents", "agent", "claude", "codex", "cursor", "anyone", "let", "ever"].contains(first.key) {
            rest = rest.dropFirst()
        }
        var saysRun = false
        if let first = rest.first, runWords.contains(first.key) || first.key == "execut" {
            saysRun = true
            rest = rest.dropFirst()
        }
        let said = rest.map(\.text)
        guard let program = said.first, isPlain(program), program.hasPrefix("-") == false,
              notHere.contains(program.lowercased()) == false,
              saysRun || programs.contains(program.lowercased()),
              said.count <= longest, said.allSatisfy(isPlain),
              said.contains(where: { prose.contains($0.lowercased()) }) == false
        else { return nil }
        guard verdict == .deny else {
            return .refused(
                .unsupported,
                reason: "a rule for \(DisplayedText.field(program)) can only stop it; say it like \"never run "
                    + "\(DisplayedText.field(said.joined(separator: " ")))\"")
        }
        let predicate = PolicyPredicate.command(words: said)
        let name = said.joined(separator: "-").lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return .rule(TypedRulePreview(
            sentence: sentence(verdict, describe(predicate)),
            rule: PolicyDocumentRule(
                id: RuleID(pack: commandPack, pattern: "\(String(name))-\(verdict.rawValue)"),
                verdict: verdict, predicate: predicate, english: english),
            allowedToSave: true))
    }

    /// A word a command can be made of, with nothing a shell reads.
    private static func isPlain(_ word: String) -> Bool {
        word.isEmpty == false && word.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".", "/", ":", "@", "=", "+": true
            default: false
            }
        }
    }
}
