import Testing
import RVDomain
@testable import RVEngine

@Suite("Unwrap utility peels")
struct UnwrapUtilityPeelTests {
    @Test func findExecSubstitutesStartPaths() {
        expectComplete("find ~ -exec rm -r {} +", inner: "rm -r ~", layers: [.find])
        expectComplete("find ~ -execdir rm -r {} \\;", inner: "rm -r ~", layers: [.find])
        expectComplete("find ~ -ok rm -r {} \\;", inner: "rm -r ~", layers: [.find])
        expectComplete("find ~ -okdir rm -r {} +", inner: "rm -r ~", layers: [.find])
        expectComplete("find /a /b -exec rm -r {} +", inner: "rm -r /a /b", layers: [.find])
        expectComplete("find . -exec grep foo {} +", inner: "grep foo .", layers: [.find])
        expectComplete("find -L ~ -name x -exec rm {} +", inner: "rm ~", layers: [.find])
    }

    @Test func findExecFailsClosedWhenUnterminatedOrRepeated() {
        expectLimited("find ~ -exec rm -r {}", .find)
        expectLimited("find ~ -exec rm {} \\; -exec rm -r {} \\;", .find)
    }

    @Test func findWithoutExecIsNotWrapper() {
        expectNotWrapper("find . -name '*.swift'")
    }

    @Test func xargsLimitsMutatingPrograms() {
        expectLimited("xargs rm -r", .xargs)
        expectLimited("xargs -0 -n 1 rm", .xargs)
        expectLimited("xargs -I {} rm -r {}", .xargs)
        expectLimited("xargs git reset", .xargs)
        expectLimited("xargs git checkout", .xargs)
        expectLimited("xargs sudo rm -r", .xargs)
        expectLimited("xargs chmod 777", .xargs)
        expectLimited("xargs -I% sh -c 'rm -r %'", .xargs)
    }

    @Test func xargsPeelsReadOnlyPrograms() {
        expectComplete("xargs grep foo", inner: "grep foo", layers: [.xargs])
        expectComplete("xargs wc -l", inner: "wc -l", layers: [.xargs])
        expectComplete("xargs cat", inner: "cat", layers: [.xargs])
        expectComplete("xargs -0 -n 2 -P 4 grep -l x", inner: "grep -l x", layers: [.xargs])
        expectComplete("xargs git log", inner: "git log", layers: [.xargs])
    }

    @Test func nohupAndDoasPeelLikePrefixWrappers() {
        expectComplete("nohup rm -r ~", inner: "rm -r ~", layers: [.nohup])
        expectComplete("doas rm -r ~", inner: "rm -r ~", layers: [.doas])
        expectComplete("doas -u root rm -r ~", inner: "rm -r ~", layers: [.doas])
    }

    @Test func rvRunPeelsToTheCommandItStarts() {
        expectComplete("rv run -- git push origin main", inner: "git push origin main", layers: [.rvRun])
        expectComplete("rv run git push origin main", inner: "git push origin main", layers: [.rvRun])
        expectComplete("rv run --secret A --secret=B -- git push", inner: "git push", layers: [.rvRun])
        expectComplete("~/.local/bin/rv --plain run --all -- git push", inner: "git push", layers: [.rvRun])
        expectComplete("rv run -- sudo git push", inner: "git push", layers: [.rvRun, .sudo])
        expectComplete("ls && rv run -- rm -r ~", inner: "ls ; rm -r ~", layers: [.rvRun])
        expectLimited("rv run --secret $NAME -- git push", .rvRun)
    }

    /// rv's own commands, and `rv run` with nothing to start, are rv's.
    @Test func otherRVCommandsAreNotWrappers() {
        for command in ["rv run", "rv run --help", "rv test 'git push'", "rv status", "rv box -- git push"] {
            expectNotWrapper(command)
        }
    }

    @Test(
        arguments: [
            ("setsid -f CMD", "CMD"), ("stdbuf -oL --error=0 CMD", "CMD"), ("flock -n /tmp/l CMD", "CMD"),
            ("chrt 5 CMD", "CMD"), ("busybox CMD", "CMD"), ("arch -arch x86_64 CMD", "CMD"),
            ("xcrun --sdk macosx CMD", "CMD"), ("strace -fo /tmp/t CMD", "CMD"), ("valgrind --a=b CMD", "CMD"),
            ("faketime '1 day ago' CMD", "CMD"), ("unshare -rn --kill-child=KILL CMD", "CMD"),
            ("uv --quiet run --with a -- CMD", "CMD"), ("poetry run CMD", "CMD"), ("bundle exec CMD", "CMD"),
            ("direnv exec . CMD", "CMD"), ("dotenv -e a run", "run"), ("dotenv run -- CMD", "CMD"),
            ("op run --env-file=a -- CMD", "CMD"), ("doppler run --command='CMD'", "CMD"),
            ("nix develop .#x -c CMD", "CMD"), ("nix-shell -p git --run 'CMD'", "CMD"),
            ("hyperfine -w 3 --prepare='CMD' 'ls -l'", "CMD ; ls -l"),
            ("hyperfine -L n 1,2 -P t 1 8 -N 'CMD' -n 'a b'", "CMD"), ("hyperfine -ip'CMD' -- '-x'", "git push origin main ; -x"),
            ("script -q /dev/null -c 'CMD'", "CMD"), ("script -c ls --comm 'CMD'", "CMD"), ("script -t 0 f CMD", "CMD"),
            ("CI=1 A='b c' uv run CMD", "CMD"), ("setsid 2>/dev/null CMD", "CMD 2>/dev/null"),
            ("uv run --with 'a b' CMD \"$X\"", "CMD \"$X\""), ("uv run bash <<'EOF'\nCMD\nEOF", "CMD"),
            ("watch -n 5 'ls; CMD'", "ls; CMD"), ("watch -x sh -c 'CMD'", "CMD"),
            ("watch --exec sh -c 'CMD'", "CMD"), ("entr -rs 'ls; CMD'", "ls; CMD"),
            ("script -q /dev/null CMD", "CMD"), ("script -qc 'CMD' /dev/null", "CMD"), ("script -c'CMD' f", "CMD"),
        ])
    func aLauncherPeelsToTheCommandItStarts(line: String, inner: String) {
        func git(_ text: String) -> String { text.replacing("CMD", with: "git push origin main") }
        guard case .complete(let unwrapped) = unwrapCommand(ShellCommand(rawValue: git(line))) else {
            Issue.record("\(line) is not read")
            return
        }
        #expect(unwrapped.command.rawValue == git(inner), "\(line)")
    }

    @Test(arguments: ["setsid --other CMD", "uv run --other A CMD", "timeout $T CMD", "firejail CMD", "stdbuf -o $A CMD",
                      "hyperfine \"it's\" 'CMD'", "hyperfine --other 'CMD'", "unshare --wd=/ CMD", "nsenter -t 1 -r CMD"])
    func anOptionNoGrammarHasIsNotGuessed(line: String) {
        guard case .limited = unwrapCommand(ShellCommand(rawValue: line)) else {
            Issue.record("\(line) is read")
            return
        }
    }

    @Test(
        arguments: [
            "setsid --help", "flock 9", "uv sync", "uv pip install x", "uv run", "bundle install",
            "arch", "script", "watch --version", "nix build", "conda install numpy", "doppler setup",
        ])
    func aLauncherThatStartsNothingIsItself(line: String) { expectNotWrapper(line) }

    /// Its redirect cannot be moved behind a heredoc's last line.
    @Test func aRedirectBeforeALaunchedHeredocIsNotGuessed() {
        expectLimited("ls; setsid >f cat <<'EOF'\nx\nEOF", .launcher)
        expectComplete("setsid >f git commit -m 'a\nb'", inner: "git commit -m 'a\nb' >f", layers: [.launcher])
    }

    @Test func aFolderNamedFromHomeStaysAsWritten() {
        guard case .complete(let unwrapped) = unwrapCommand(
            ShellCommand(rawValue: "uv run --directory ~/api ls"), workingDirectory: WorkingDirectory(validating: "/w"))
        else {
            Issue.record("not read")
            return
        }
        #expect(unwrapped.workingDirectory?.rawValue == "~/api")
    }

    @Test func noWordsAreNoLauncher() {
        #expect(verbLauncherCommand([]) == nil)
        #expect(verbLauncherCommand(["uv"], head: 1) == nil)
    }

    /// Only a folder named from home is placed; any other stays as written,
    /// because a link in it may lead elsewhere (`/a/link/..`).
    @Test func onlyAFolderNamedFromHomeIsPlacedOnIt() throws {
        let home = HomePath(validating: "/Users/me")
        func placed(_ folder: String) throws -> String {
            placingHome(try #require(WorkingDirectory(validating: folder)), home: home).rawValue
        }
        #expect(try placed("~/api") == "/Users/me/api")
        #expect(try placed("/a/link/../b") == "/a/link/../b")
    }

    @Test func laterChainSegmentsPeel() {
        expectComplete("ls && sudo rm -r ~", inner: "ls ; rm -r ~", layers: [.sudo])
        expectLimited("echo x | xargs rm", .xargs)
        expectNotWrapper("ls && git status")
    }

    @Test func inlineInterpreterSpawnMarkersLimit() {
        expectLimited(#"perl -e 'system("rm -rf ~")'"#, .perl)
        expectLimited(#"perl -le 'print `id`'"#, .perl)
        expectLimited(#"perl -e 'unlink glob("*")'"#, .perl)
        expectLimited(#"awk 'BEGIN{system("rm -rf ~")}'"#, .awk)
        expectLimited(#"gawk '{print $1 | "sh"}' f"#, .awk)
        expectLimited(#"awk '{print > "out"}' f"#, .awk)
        expectLimited(#"php -r 'shell_exec("id");'"#, .php)
        expectLimited(#"lua -e 'io.popen("id")'"#, .lua)
    }

    @Test func inlineInterpreterDataProgramsPass() {
        expectNotWrapper(#"awk '{print $1}' file"#)
        expectNotWrapper(#"awk '/a|b/ {print}' file"#)
        expectNotWrapper(#"awk -F: '$1 > 5 {print $2}' file"#)
        expectNotWrapper(#"perl -ne 'print if /x/' f"#)
        expectNotWrapper(#"php -r 'echo 1;'"#)
        expectNotWrapper(#"lua -e 'print(1)'"#)
    }

    /// The program may share its word with the flag, or the flag's cluster.
    @Test func attachedProgramsLimitLikeSpacedOnes() {
        expectLimited(#"perl -e'system("rm -r /w")'"#, .perl)
        expectLimited(#"perl -e'system "rm","-rf","/w"'"#, .perl)
        expectLimited(#"perl -0777ne'unlink "/w/a"'"#, .perl)
        expectLimited(#"perl -we 'unlink "/w/a"'"#, .perl)
        expectLimited(#"perl -Mstrict -I lib -E'unlink "/w/a"'"#, .perl)
        expectLimited(#"php -r'shell_exec("rm -r /w");'"#, .php)
        expectLimited(#"php -nr 'shell_exec("id");'"#, .php)
        expectLimited(#"php --run='shell_exec("id");'"#, .php)
        expectLimited(#"php -d a=b -R 'shell_exec("id");'"#, .php)
        expectLimited(#"lua -e'io.popen("id")'"#, .lua)
        expectLimited(#"gawk -be 'BEGIN{system("id")}'"#, .awk)
        expectLimited(#"gawk -e'BEGIN{system("id")}'"#, .awk)
        expectLimited(#"gawk --sou='BEGIN{system("id")}'"#, .awk)
        expectLimited(#"perl 2>/dev/null -e 'system("id")'"#, .perl)
        expectLimited("doas -a x -z rm -r /w", .doas)
        expectComplete("doas -a x rm -r /w", inner: "rm -r /w", layers: [.doas])
        expectLimited(#"perl -z 1 -e 'print 1'"#, .perl)
        expectNotWrapper(#"perl -ne'print if /x/' f"#)
        expectNotWrapper(#"perl -lane 'print $F[0]' f"#)
        expectNotWrapper(#"perl run.pl -e 'system'"#)
        expectNotWrapper(#"php -r'echo 1;'"#)
        expectNotWrapper(#"php -d memory_limit=1G artisan migrate"#)
        expectNotWrapper(#"gawk -v x=1 -F'|' '{print $2}' f"#)
        expectNotWrapper(#"mawk -W version"#)
    }

    @Test func pythonNodeRubyGenericSpawnReferencesLimit() {
        expectLimited(#"python3 -c 'import os as o; o.system(x)'"#, .python)
        expectLimited(#"python3 -c 'from os import system; system(x)'"#, .python)
        expectLimited(#"python3 -c 'import importlib; importlib.import_module(x)'"#, .python)
        expectLimited(#"python3 -c 'eval(x)'"#, .python)
        expectLimited(#"node -e 'require("child_process").spawn(x)'"#, .node)
        expectLimited(#"node -e 'const m = "child_process"; require(m).execSync(x)'"#, .node)
        expectLimited(#"ruby -e 'Kernel.system(x)'"#, .ruby)
        expectLimited(#"ruby -e 'system x'"#, .ruby)
        expectLimited(#"ruby -e 'IO.popen(x)'"#, .ruby)
    }

    @Test func pythonNodeRubyPlainProgramsPass() {
        expectNotWrapper(#"python3 -c 'print(1)'"#)
        expectNotWrapper(#"node -e 'console.log(1)'"#)
        expectNotWrapper(#"ruby -e 'puts 1'"#)
    }

    @Test func reservedWordsAreStrippedFromSegments() {
        #expect(splitSegments("if :; then rm -r ~; fi").contains("rm -r ~"))
        #expect(splitSegments("while true; do rm -r ~; done").contains("rm -r ~"))
        #expect(splitSegments("! rm -r ~") == ["rm -r ~"])
        #expect(splitSegments("echo then") == ["echo then"])
    }

    @Test func gitLongOptionPrefixesResolveWhenUnique() {
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--har"]) == ["--hard"])
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--so", "HEAD"]) == ["--soft", "HEAD"])
        #expect(resolveGitLongOptions(subcommand: "clean", args: ["--forc", "-d"]) == ["--force", "-d"])
        #expect(resolveGitLongOptions(subcommand: "checkout", args: ["--forc", "."]) == ["--force", "."])
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--hard"]) == ["--hard"])
    }

    @Test func gitLongOptionAmbiguousUnknownAndPastTerminatorAreUntouched() {
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--re"]) == ["--re"])
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--zzz"]) == ["--zzz"])
        #expect(resolveGitLongOptions(subcommand: "reset", args: ["--", "--har"]) == ["--", "--har"])
        #expect(resolveGitLongOptions(subcommand: "log", args: ["--on"]) == ["--on"])
    }

    @Test func gitResetAbbreviationParsesAsHardReset() {
        let analysis = analyzeGit(ShellCommand(rawValue: "git reset --har"))
        #expect(analysis.gitAction == .reset(mode: .hard, target: nil))
    }
}

private func expectComplete(_ raw: String, inner: String, layers: [WrapperKind]) {
    let outcome = unwrapCommand(ShellCommand(rawValue: raw))
    guard case .complete(let unwrapped) = outcome else {
        Issue.record("expected complete unwrap of \(raw), got \(outcome)")
        return
    }
    #expect(unwrapped.command.rawValue == inner, "\(raw)")
    #expect(unwrapped.layers == layers, "\(raw)")
}

private func expectLimited(_ raw: String, _ kind: WrapperKind) {
    let outcome = unwrapCommand(ShellCommand(rawValue: raw))
    guard case .limited(let layers) = outcome else {
        Issue.record("expected limited unwrap of \(raw), got \(outcome)")
        return
    }
    #expect(layers.contains(kind), "\(raw)")
}

private func expectNotWrapper(_ raw: String) {
    let outcome = unwrapCommand(ShellCommand(rawValue: raw))
    guard case .complete(let unwrapped) = outcome else {
        Issue.record("expected complete surface for \(raw), got \(outcome)")
        return
    }
    #expect(unwrapped.layers.isEmpty, "\(raw)")
}

/// Each unmatched `$(` cost a scan to the end of the text, so a payload of
/// thousands of them was quadratic (a 40 KB hook payload pinned rvd's CPU
/// for minutes). Past `maxUnmatchedSubstitutionOpeners` the segment is
/// unscannable and fails closed; a few unmatched openers are unchanged.
@Test func manyUnmatchedSubstitutionOpenersFailClosedQuickly() {
    let few = "echo " + String(repeating: "$(", count: maxUnmatchedSubstitutionOpeners) + "x"
    #expect(splitSegments(few).contains(unscannableSegment) == false)

    let many = "echo " + String(repeating: "$(", count: 20_000) + "x"
    let started = ContinuousClock.now
    let segments = splitSegments(many)
    #expect(segments.contains(unscannableSegment))
    #expect(ContinuousClock.now - started < .seconds(10))

    let process = "cat " + String(repeating: "<(", count: 5_000) + "x"
    #expect(splitSegments(process).contains(unscannableSegment))
}

/// Discarding output to `/dev/null` writes nothing, so it is no redirect
/// target; every other destination, near-miss spellings included, still is.
@Test func devNullOutputIsNotAWriteTarget() {
    #expect(parseRedirectOnly(["ls", "2>/dev/null"]) == nil)
    #expect(parseRedirectOnly(["make", ">", "/dev/null", "2>&1"]) == nil)
    #expect(parseRedirectOnly(["echo", "x", ">", "/dev/nul"])?.paths == ["/dev/nul"])
    #expect(parseRedirectOnly(["echo", "x", ">/dev/null", ">", "out.txt"])?.paths == ["out.txt"])
    #expect(parseRedirectOnly(["ls", ">/dev/sda"])?.paths == ["/dev/sda"])
}

/// `tee` and `dd` writing exactly `/dev/null` write nothing; any other
/// target is still a write (out of repo here: no working directory).
@Test func devNullWriterTargets() {
    #expect(parseTee(["/dev/null"]) == nil)
    #expect(parseTee(["-a", "/dev/null"]) == nil)
    #expect(parseTee(["/dev/null", "out.txt"])?.paths == ["out.txt"])
    #expect(parseTee(["/dev/nul"])?.paths == ["/dev/nul"])
    #expect(parseTee(["/dev/sda"])?.paths == ["/dev/sda"])
    #expect(parseTee(["./dev/null"])?.paths == ["./dev/null"])
    #expect(parseDd(["if=/dev/zero", "of=/dev/null", "count=1"]) == nil)
    #expect(parseDd(["if=x", "of=/dev/null", "of=/tmp/y"])?.paths == ["/tmp/y"])
    #expect(parseDd(["if=/dev/zero", "of=/dev/sda"])?.paths == ["/dev/sda"])
    #expect(parseDd(["if=/dev/zero", "of=/dev//null"])?.paths == ["/dev//null"])
}
