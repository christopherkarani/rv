/// A command that puts keys in the environment and then runs a program:
/// `rv run npm test`, `op run -- npm test`, `varlock run -- npm test`. It
/// changes nothing else about the run, so the package scripts behind it are
/// read as if the program stood alone. rv itself tells agents to start
/// programs this way (`SecretStoreReadGuard`).
enum KeyRunner {
    private static let installFolders: Set<String> = [
        "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/", "~/.local/bin/",
    ]

    /// The program and its words; nil when `argv` is no such command, or is
    /// spelled in a way that leaves the program's place in doubt.
    static func program(in argv: [String]) -> [String]? {
        guard let written = argv.first, argv.count > 2, argv[1] == "run" else { return nil }
        let head = PackageScriptGate.basename(written)
        guard ["rv", "op", "varlock"].contains(head) else { return nil }
        // `./rv` or `/tmp/op` may be any program: only a name looked up in
        // PATH, or one where installers put it, is known to change nothing.
        guard written == head || installFolders.contains(String(written.dropLast(head.count))) else { return nil }
        let rest = argv[2...]
        // `rv run` takes the program with or without `--`.
        if head == "rv", let first = rest.first, first.hasPrefix("-") == false { return Array(rest) }
        guard let end = rest.firstIndex(of: "--"), end + 1 < rest.endIndex else { return nil }
        return Array(rest[(end + 1)...])
    }
}
