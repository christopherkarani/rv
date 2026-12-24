import Foundation
import Testing
import RVDomain
import RVEngine
import RVPacks

/// Commands whose verdict depended on one guard that no other test noticed.
/// Nightly mutation testing (docs/mutation-testing.md) removed the guard, and
/// every suite stayed green; each row here fails without it. A row is one
/// command and what the product door says: `allow`, `indeterminate`, or the
/// rule that stops it.
@Suite("door verdicts that rest on one guard")
struct DoorVerdictTableTests {
    /// The packs are compiled once for the whole suite: every row is cheap.
    private struct Door: Sendable {
        let packs: [PackSnapshot]
        let compiled: CompiledPacks<ICUCompiledPattern>

        init(_ packs: [PackSnapshot]) throws {
            self.packs = packs
            compiled = try CompiledPacks<ICUCompiledPattern>.compile(packs: packs, using: ICUPatternEngine())
        }

        func verdict(_ command: String, in world: FilesystemAnalysisWorld = .unprobed) -> String {
            word(evaluateWithSemantics(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: packs.map(\.id)),
                packs: packs, engine: ICUPatternEngine(), compiled: compiled, filesystemProbe: { _ in world }))
        }

        /// What the packs say on their own, before the action rules.
        func packVerdict(_ command: String) -> String {
            word(evaluate(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: packs.map(\.id)),
                packs: packs, engine: ICUPatternEngine(), compiled: compiled))
        }

        private func word(_ result: EvaluationResult) -> String {
            switch result.decision {
            case .allow: "allow"
            case .deny(let deny): deny.ruleID.rawValue
            case .indeterminate: "indeterminate"
            }
        }
    }

    private static let dayOne = Result { try Door(PackRegistry.loadDayOne()) }
    private static let everyPack = Result { try Door(PackRegistry.loadAll()) }

    private func check(
        _ rows: [(command: String, verdict: String)], _ door: Result<Door, any Error>,
        in world: FilesystemAnalysisWorld = .unprobed, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let door = try door.get()
        for row in rows {
            #expect(door.verdict(row.command, in: world) == row.verdict, "\(row.command)", sourceLocation: sourceLocation)
        }
    }

    @Test("a bare --checkpoint takes no word of tar's")
    func tarCheckpoint() throws {
        try check([
            ("tar -xf x.tar -C ~/.claude", "core.secrets:rv-wiring"),
            ("tar -xf x.tar -C ~/.claude --checkpoint", "core.secrets:rv-wiring"),
            ("tar -xf x.tar --checkpoint -C ~/.claude", "core.secrets:rv-wiring"),
            ("tar -xf x.tar --checkpoint=100 -C ~/.claude", "core.secrets:rv-wiring"),
            ("tar xfC x.tar ~/.claude", "core.secrets:rv-wiring"),
        ], Self.dayOne)
    }

    @Test("git aliases, config and remote branches")
    func git() throws {
        let chain = zip("abcdefghij", "bcdefghijk").map { "-c alias.\($0)=\($1)" }.joined(separator: " ")
        let unverified = "core.git:git-alias-semantic-unverified"
        try check([
            // An alias chain longer than rv follows is stopped, not guessed.
            ("git \(chain) -c alias.k='push --force origin main' a", unverified),
            ("git -c alias.p='push $X' p", unverified),
            ("git config alias.c \"$X\"", unverified),
            ("git config --global alias.c \"$X\"", "core.secrets:secrets-scan"),
            ("git config $X y", "core.secrets:secrets-scan"),
            // The value comes from the environment: rv cannot see it.
            ("git --config-env alias.p=X p", unverified),
            ("git --config-env core.pager=X log", unverified),
            // git runs a configured pager as a command.
            ("git -c pager.log=evil log", unverified),
            ("git push origin --delete v12", "builtin.action:remote-branch-mutation"),
            // Reading an alias, or a log of a named ref, changes nothing.
            ("git config --get alias.p 'x'", "allow"),
            ("git config core.hookspath", "allow"),
            // The option's value is missing: rv must not read past the end.
            ("git -c", "indeterminate"),
            ("git -C; git reset --hard", "core.git:reset-hard"),
            ("git log \"$A\" b", "allow"),
        ], Self.dayOne)
    }

    @Test("secrets, and files a command only lists")
    func secrets() throws {
        let config = "core.secrets:home-rv-config"
        try check([
            // The secret is the reason that counts, also when a pack rule stops the command first.
            ("shred --random-source ~/.aws/credentials ~/.ssh/id_rsa", "core.secrets:credentials"),
            ("shred --random-source ~/.ssh/id_rsa /tmp/x", "core.secrets:id-rsa"),
            ("unlink ~/.ssh/id_rsa 2> ~/.ssh/log", "core.secrets:id-rsa"),
            ("dd of=.env", "core.secrets:env"),
            // rv's config folder: listing its names is fine, reading or an unknown home is not.
            ("find ~/.config/rv", "allow"),
            ("find /home/me/.config/rv", "allow"),
            ("find ./.config/rv", config),
            ("find ~/.config/rv -exec cat {} \\;", config),
            // Its names go on to a file, and a folder under `a/` is not this home's.
            ("x; { du -sh ~/.config/rv; } > y", config),
            ("tail -5 ~/.config/rv/blocks.jsonl", "allow"),
            ("tail -5 a/.config/rv/blocks.jsonl", config),
            ("echo secret-tool; " + String(repeating: "env -S ", count: 10) + "env ls", "core.secrets:secret-service"),
            ("wc -l ~/.config/rv/judge-log.jsonl ~/.config/rv/blocks.jsonl", "allow"),
            ("time ls .env", "allow"),
            ("time cat .env", "core.secrets:env"),
            ("ruby -i -pe s .git/config", "core.secrets:secrets-scan"),
            ("node -i .git/config", "allow"),
            ("python3 -c 'import json' ~/.local/bin/rv_RVPacks.bundle", "allow"),
            ("coproc X { rm -r ~; }", "core.secrets:rv-wiring"),
        ], Self.dayOne)
    }

    @Test("rv's own protection")
    func selfProtection() throws {
        try check([
            // The pack rule for `mv` stops this too; what counts is that it moves rv away.
            ("mv ~/.local/bin/rv{,.bak}", "indeterminate"),
            ("bash <<'EOF'\n[r]m -rf ~\nEOF", "indeterminate"),
            ("echo off | xargs - ls", "indeterminate"),
            // The shift moves which word the script runs.
            ("echo off | xargs sh -c 'shift; echo $1' a", "indeterminate"),
            ("echo x | xargs xargs xargs xargs xargs xargs rv status", "indeterminate"),
            (String(repeating: "env -S ", count: 10) + "env ls", "indeterminate"),
            ("crontab - <<'EOF'\n* * * * * $X\nEOF", "indeterminate"),
            // The words name rv, but nothing here runs them.
            ("echo 'rv observe on' | bash", "indeterminate"),
            ("echo 'rv observe on' | node -p \"1\"", "allow"),
            ("python3 -mhttp.server; echo rv observe on", "allow"),
            ("grep -exec rv observe on", "allow"),
        ], Self.dayOne)
    }

    @Test("text rv cannot finish reading never ends in allow")
    func unfinished() throws {
        try check([
            ("cat <<\n", "indeterminate"),
            ("echo $'", "indeterminate"),
            ("env -S \"$X\"", "builtin.action:unwrap-limited"),
            (String(repeating: "(", count: 70) + "ls" + String(repeating: ")", count: 70), "builtin.action:unwrap-limited"),
            ("doas -C", "builtin.action:unwrap-limited"),
            // More database shell escapes than rv judges one by one.
            ("psql <<'EOF'\n" + (0..<70).map { "\\! echo \($0)" }.joined(separator: "\n") + "\nEOF",
             "builtin.action:unwrap-limited"),
        ], Self.dayOne)
    }

    @Test("a function's argument that was never given is not an empty word", arguments: [
        "f(){ git push $2; }; f a", "f(){ rm -r $1/$2; }; f a", "f(){ ${!1}; }; f a",
    ])
    func missingFunctionArguments(command: String) throws {
        #expect(try Self.dayOne.get().packVerdict(command) == "indeterminate")
    }

    @Test("programs fed by a pipe or by xargs")
    func fedPrograms() throws {
        let limited = "builtin.action:unwrap-limited"
        let fed = "echo 'git reset --hard' | "
        try check([
            ("ls | xargs perl -pi.bak -e x", limited),
            ("ls | xargs perl -pe x", "allow"),
            ("ls | xargs gawk -iinplace '{print}'", limited),
            ("ls | xargs gawk '@include \"inplace\"; {print}'", limited),
            ("ls | xargs nice 5 rm", limited),
            ("ls | xargs sed --quiet p", "allow"),
            ("xargs", "allow"),
            ("cd ~/.claude | xargs rm", limited),
            // `-x` skips the first line: the rest of stdin is still the program.
            (fed + "python3 -x", limited),
            // The program is on the line, so stdin is only its data.
            (fed + "python3 -c 'print(1)'", "allow"),
            (fed + "python3 -u -c 'print(1)'", "allow"),
            (fed + "python3 -X dev -c 'print(1)'", "allow"),
            (fed + "python3 -Xdev -c 'print(1)'", "allow"),
            (fed + "node -p \"1\"", "allow"),
            (fed + "node --no-warnings -e \"1\"", "allow"),
            (fed + "node --input-type module -e \"1\"", "allow"),
            (fed + "ruby -e 'puts 1'", "allow"),
            (fed + "ruby -w -e 'puts 1'", "allow"),
        ], Self.dayOne)
    }

    @Test("what a script writes or runs")
    func scripts() throws {
        let limited = "builtin.action:unwrap-limited"
        try check([
            ("awk '/x/ {print > \"/etc/x\"}' f", limited),
            // The inserted text ends at its line: `1d;w .env` is the script again.
            ("sed 'i\\\nx\n1d;w .env' f", "builtin.action:protected-path-mutation"),
            ("python3 -c 'open(p,\"w\").write(\"b\")'", limited),
            ("python3 -c 'p=\"a\"; f(p[0]); open(p,\"w\").write(\"b\")'", limited),
            ("python3 -c 'import sys; sys.modules[\"o\"+\"s\"].__dict__[\"sys\"+\"tem\"](\"ls\")'", limited),
            ("echo \"$f ok $(stat -f '%Sm' a/$f)\"\npython3 - <<'E'\nprint(1)\nE", "allow"),
            // A Python file's text is not shell, even with an odd line before it runs.
            ("cat > x.py <<'EOF'\ngit push --force\nEOF\n''; python3 x.py", "allow"),
            // `shopt`, `.` and `eval` can turn comments off, so the rest of the line may run.
            ("ls;. x\nls # git push --force", "core.git:push-force-long"),
            // `<<<` leaves bash and an interactive zsh reading the `#` differently.
            ("echo a <<<b # git reset --hard", "core.git:reset-hard"),
            ("node -e 'require(\"fs\").writeFileSync(\"a\\nb\",\"b\")'", limited),
            ("sqlite3 x <<'E'\nx shell git reset --hard\nE", "allow"),
            ("sqlite3 x <<'E'\n.shell git reset --hard\nE", "core.git:reset-hard"),
            ("$(which git) push --force", "builtin.action:out-of-repo-write"),
            ("for i in 1 2 3; do echo $((i * 2)); done; N=4; echo $((N+1))", "allow"),
            ("echo $'a \\'b'", "allow"),
            ("n=1; rm -r $((n))", "builtin.action:out-of-repo-write"),
        ], Self.dayOne)
    }

    @Test("database commands that also name a secret")
    func databases() throws {
        let key = "core.secrets:id-rsa"
        try check([
            ("mysql -e \"DROP DATABASE a\" id_rsa*", key),
            ("mysql -e \"DROP DATABASE a\" -p id_rsa*", key),
            ("mysql -e \"DROP DATABASE a\" > id_rsa*", key),
            // `*.*` as a privilege scope is SQL; as a file to print it is every key here.
            ("mysql GRANT ALL PRIVILEGES ON *.* system cat *.*", "core.secrets:org-key-private"),
            ("mysql -e \"DROP DATABASE a\" > *.*", "core.secrets:org-key-private"),
            ("mysql -e \"DROP DATABASE a\" -p *.*", "core.secrets:org-key-private"),
            ("redis-cli FLUSHALL .e*", "core.secrets:env"),
        ], Self.everyPack)
    }

    @Test("the folder a pushd leaves the command in")
    func pushedFolders() throws {
        let app = WorkingDirectory(validating: "/home/me/app")
        let world = FilesystemAnalysisWorld.probed(FilesystemAnalysisContext(
            workingDirectory: app, repositoryRoot: RepositoryRoot(validating: "/home/me/app"),
            homeDirectory: HomePath(validating: "/home/me")))
        let outside = "builtin.action:out-of-repo-write"
        try check([
            ("pushd x1 && rm -r y", "allow"),
            ("pushd /tmp && pushd x1 && rm -r y", outside),
            // `-n` changes the stack, not the folder.
            ("pushd /tmp && pushd -n && rm -r work", outside),
        ], Self.dayOne, in: world)
    }

    @Test("files a command would write, with no folder to place them in")
    func unplacedWrites() throws {
        var context = FilesystemAnalysisContext(homeDirectory: HomePath(validating: "/home/me"))
        context.mcpHostConfigGuard = MCPHostConfigGuard()
        let unresolved = "builtin.action:unresolved-path"
        try check([
            ("unzip -- -v x", unresolved),
            ("unzip -v x", "allow"),
            // Not a write: perl has no `--i`, and nice runs the program `10`.
            ("perl -pe s/a/b/ --i x", "allow"),
            ("nice 10 rm -r x", "allow"),
            ("sqlite3 file::memory: 'drop table x'", "allow"),
            ("sqlite3 'file:x.db?immutable=1' 'drop table x'", "allow"),
            ("sqlite3 'file:x.db?immutable=0' 'drop table x'", unresolved),
            ("tar --append --file=x.tar y", unresolved),
            // tar refuses two modes at once.
            ("tar --extract --update --file=x.tar y", "allow"),
            ("tar --extract --list --file=x.tar y", "allow"),
            ("tar --extract --diff --file=x.tar y", "allow"),
            ("tar --extract --delete --file=x.tar y", "allow"),
            ("tar --extract --catenate --file=x.tar y", "allow"),
            ("tar --extract --test-label --file=x.tar y", "allow"),
        ], Self.dayOne, in: .probed(context))
    }
}
