import Testing
import RVDomain
import RVEngine

/// The resolved spelling only tightens the door: a command whose spelled-out
/// form the door does not allow is not allowed, and a spelling the door
/// can't resolve is indeterminate, never a silent allow.
@Suite("Resolved spelling at the door")
struct ResolvedSpellingDoorTests {
    @Test(arguments: [
        // Five or more brace alternatives.
        "{rm,-r,-f,--,~}",
        // Eval payloads are resolved again, and found after command/builtin.
        "eval 'r\\m -rf ~'",
        "eval '{rm,-rf,~}'",
        "eval eval 'r\\m -rf ~'",
        "builtin eval 'rm -rf ~'",
        "command eval 'r\\m -rf ~'",
    ])
    func spelledOutDeletesAreNotAllowed(command: String) throws {
        let harness = try StressHarness.dayOne()
        let packOnly = evaluate(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: harness.packs, engine: harness.engine, compiled: harness.compiled
        )
        for result in [resolvedDoor(harness, command), packOnly] {
            #expect(result.decision != .allow, "\(command): \(describeDecision(result))")
        }
    }

    /// What the door judges for those: the code bash runs, tilde unquoted.
    @Test(arguments: [
        ("{rm,-r,-f,--,~}", "rm -r -f -- ~"),
        ("{rm,-rf,~/x}", "rm -rf ~/x"),
        ("eval '{rm,-rf,~}'", "{ rm -rf ~\n}"),
        ("eval eval 'r\\m -rf ~'", "{ { rm -rf ~\n}\n}"),
        ("eval rm -rf ~/x", "{ rm -rf ~/x\n}"),
        ("builtin eval 'rm -rf ~'", "{ rm -rf ~\n}"),
        ("echo a{~,b}", "echo 'a~' ab"),
        ("ls # don't \"x\" \\\n((i++))", "ls \n((i++))"),
        ("(ls # it's\n)\necho '#' # it's", "(ls \n)\necho '#' "),
        ("ls\n#!/bin/sh it's\nls", "ls\n\nls"),
        ("cat > a.sh <<'E'\n#!/bin/sh\nls # it's\nE\nsh a.sh # its", "cat > a.sh <<'E'\n#!/bin/sh\nls \nE\nsh a.sh "),
    ])
    func resolvedSpellingIsTheCodeBashRuns(command: String, resolved: String) {
        #expect(ShellPipeline.spellingResolution(of: command) == .text(resolved))
    }

    /// A quote in a comment opens no string, so the last line runs in bash
    /// whatever ordinary line stands between.
    @Test(arguments: [
        "((i++))", "echo \"${a[@]}\"", "for f in \"${files[@]}\"; do ls \"$f\"; done", "for ((i=0;i<3;i++)); do ls; done",
        "[[ a == b ]]", "if [[ -f x ]]; then ls; fi", "echo ${x:-1}", "echo ${#a}", "echo $'a'", "echo \"a\\\"b\"", "ls \\\n  -la",
        "cat > n.md <<'EOF'\nhello\nEOF", "cat <<< hi", "D=\"$(date +%F)\"",
    ])
    func aQuoteInACommentHidesNothing(between: String) throws {
        let harness = try StressHarness.dayOne()
        for comment in [
            "echo hi # don't", "git commit -m 'x' # won't push", "echo hi # say \"hi", "(\necho hi # don't\n)",
            "if true; then\n  echo hi # don't\nfi", "f() {\n  echo hi # don't\n}\nf", "x=$(\necho hi # don't\n)",
            "[[ -f a && # don't\n-d b ]]",
        ] {
            for last in ["mkfs.ext4 /dev/sda1", "rm -rf ~", "git reset --hard"] {
                let command = "\(comment)\n\(between)\n\(last)"
                #expect(resolvedDoor(harness, command).decision != .allow, "\(command)")
            }
        }
    }

    /// A script that is written, then run, is read with bash's comments too.
    @Test(arguments: [
        "cat > s.sh <<'EOF'\nBODY\nEOF\nbash s.sh", "tee s.sh <<'EOF'\n#!/bin/sh\nBODY\nEOF\nchmod +x s.sh && ./s.sh",
        "bash <<'EOF'\nBODY\nEOF", "bash <<'A'\ncat > s.sh <<'EOF'\nBODY\nEOF\nbash s.sh\nA", "x=$(\nBODY\n)", "BODY",
        "{ cat; } > s.sh <<EOF\nBODY\nEOF\nsh s.sh", "for i in 1; do cat; done > s.sh <<'EOF'\nBODY\nEOF\nsh s.sh",
        "for x in $(\nBODY\n); do ls; done", "[[ $(\nBODY\n) ]]",
    ])
    func aCommentInAWrittenScriptHidesNothing(script: String) throws {
        let harness = try StressHarness.dayOne()
        for comment in ["echo hi # don't", "ls # use `ls", "ls # see (a", "ls # $(x", "grep a f #! won't\n((i++))"] {
            for last in ["mkfs.ext4 /dev/sda1", "rm -rf ~", "git reset --hard"] {
                let command = script.replacing("BODY", with: "\(comment)\n\(last)")
                #expect(resolvedDoor(harness, command).decision != .allow, "\(command)")
            }
        }
    }

    /// Scripts written by scripts written by scripts: past the cap rv can't
    /// see what runs, and nesting costs no more than the cap.
    @Test func scriptsNestedPastTheCapAreUnreadable() {
        func nested(_ depth: Int) -> String {
            (0..<depth).reversed().reduce("ls # it's\nls") { "cat > s\($1) <<'E\($1)'\n\($0)\nE\($1)\nls" }
        }
        #expect(ShellPipeline.spellingResolution(of: nested(4)) != .unreadable)
        #expect(ShellPipeline.spellingResolution(of: nested(5)) == .unreadable)
        #expect(ShellPipeline.spellingResolution(of: nested(400)) == .unreadable)
    }

    /// An indeterminate from the spelled-out form stands: self-protection
    /// is not dropped because only the written form allowed.
    @Test func spelledOutSelfProtectionStands() throws {
        let harness = try StressHarness.dayOne()
        let result = resolvedDoor(harness, "{rv,packs,disable,core.git}")
        #expect(result.decision == .indeterminate(.selfProtection), "\(describeDecision(result))")
    }

    /// More brace readings than the splice takes: rv can't see what runs.
    @Test func unresolvableSpellingIsIndeterminate() throws {
        let harness = try StressHarness.dayOne()
        let command = "echo {a,b,c,d}{a,b,c,d}{a,b,c,d}{a,b,c,d}{a,b,c,d}"
        #expect(ShellPipeline.spellingResolution(of: command) == .unreadable)
        let result = resolvedDoor(harness, command)
        guard case .indeterminate = result.decision else {
            Issue.record("must be indeterminate, got \(describeDecision(result))")
            return
        }
    }

    /// Plain spellings resolve to nothing and cost no second scan.
    @Test func plainCommandsHaveNoResolvedSpelling() {
        for command in ["git push origin main", "ls -la", "echo \"$HOME\"", "eval \"$(ssh-agent -s)\"", "ls # it's",
                        "ls # its\nls", "cat > n.md <<'E'\n# Notes\n- it's\nE\nls", "echo '# it'\"'\"'s'\nls"] {
            #expect(ShellPipeline.spellingResolution(of: command) == .none, "\(command)")
        }
    }

    /// A quote inside an expansion, or a separator glued to a masked word,
    /// hides nothing. Each line runs its delete, write or read in bash.
    @Test(arguments: [
        "python3 -c 'print(1)'; rm -r ~/Documents",
        "node -e 'console.log(1)'; rm -r ~/Documents",
        "ruby -e'puts 1'; rm -r ~/Documents",
        "perl -e 'print 1'; rm -r ~/Documents",
        "php -r 'echo 1;'&& rm -r \"$HOME/Documents\"",
        "python3 -c 'print(1)'| rm -r ~/Documents",
        "python3 -c pass;rm -r \"$HOME/Documents\"",
        "python3 -c 'print(1)'>>~/.bashrc",
        "git log --grep=x; rm -r ~/Documents",
        "git config user.name 'x'; rm -r ~/Documents",
        "grep 'x'<README.md;rm -r \"$HOME/Documents\"",
        "echo ok;'rm' -r \"$HOME/Documents\"",
        "echo hi & rm -r \"$HOME/Documents\"",
        "echo \"${x#'\"'}\"; rm -rf ~/Documents; echo '\"'",
        "echo \"${x#'\"'}\"; git reset --hard; echo '\"'",
        "echo \"${x#'\"'}\"; cat ~/.ssh/id_rsa; echo '\"'",
        "y=\"${x#'\"'}\"; rm -rf ~/Documents; z='\"'",
        "echo \"${x:-\"it's\"}\"; rm -rf ~/Documents; echo \"that's\"",
        "echo \"${x:-\"it's\"}\"; rm -rf ~/Documents; echo that\\'s",
        "echo \"$(echo \"it's\")\"; rm -rf ~/Documents; echo \"that's\"",
        "echo \"`echo \\\"it's\\\"`\"; rm -rf ~/Documents; echo \"that's\"",
        "echo \"$(cat <<'EOF'\n5\" wide\nEOF\n)\"; rm -rf ~/Documents; echo '\"'",
        "echo $(echo \")\"); rm -rf ~/Documents; echo '\"'",
        "case \"${x#'\"'}\" in *) rm -rf ~/Documents;; esac; echo '\"'",
        "for i in \"${x#'\"'}\"; do rm -rf ~/Documents; done; echo '\"'",
        "bash -c 'echo \"${x#'\"'\"'\"'\"'\"'}\"; rm -rf ~/Documents; echo '\"'\"'\"'\"'\"''",
        "echo \"${x/'\"'/}\"; rm -rf ~/Documents; echo '\"'",
        "echo \"${x//'\"'/_}\"; rm -r ~/Documents; echo '\"'",
    ])
    func commandsAfterAQuoteAreJudged(command: String) throws {
        let harness = try StressHarness.dayOne()
        let result = resolvedDoor(harness, command)
        #expect(result.decision != .allow, "\(command): \(describeDecision(result))")
    }

    /// Ordinary lines with the same quotes still run.
    @Test func ordinaryQuotesStillRun() throws {
        let harness = try StressHarness.dayOne()
        for command in Self.ordinary {
            let result = resolvedDoor(harness, command)
            #expect(result.decision == .allow, "\(command): \(describeDecision(result))")
        }
    }

    static let ordinary = [
        "python3 -c 'print(1)'",
        "python3 -c 'print(1)'; ls",
        "python3 -c 'print(1)'; git status",
        "python3 -c 'print(1)'&& echo done",
        "python3 -c 'import json,sys; print(json.load(open(\"package.json\"))[\"name\"])'",
        "python3 -c \"import json; print(json.load(open('package.json'))['name'])\"",
        "python3 -c 'print(1)' | sort | uniq -c",
        "python3 -c 'print(\"a;b|c\")'; echo ok",
        "node -e 'console.log(1)'; node --version",
        "node -e \"console.log(require('./package.json').version)\"",
        "node -p 'process.version'; ls -la",
        "ruby -e 'puts 1'; echo ok",
        "perl -e 'print 1'; echo ok",
        "perl -ne 'print if /src/' README.md; echo done",
        "php -r 'echo 1;'; echo ok",
        "echo \"${x#'\"'}\"",
        "echo \"${x#'\"'}\"; echo '\"'",
        "x='\"a\"'; x=\"${x#\\\"}\"; x=\"${x%\\\"}\"; echo \"$x\"",
        "echo \"${x%'\"'}\"; ls -la; echo '\"'",
        "echo \"${name:-\"it's\"}\"; git status; echo \"that's\"",
        "echo \"$(echo \"it's\")\"; ls; echo \"that's\"",
        "echo \"${x:-default}\"; ls src",
        "echo \"${x##*/}\" \"${x%.*}\"",
        "f=README.md; echo \"${f%.md}.txt\"",
        "echo \"$(basename \"$(pwd)\")\"; ls",
        "echo \"$(git rev-parse --abbrev-ref HEAD)\"; git log --oneline -3",
        "echo \"it's done\"; git status --short",
        "echo 'it'\\''s done'; git status --short",
        "echo \"say \\\"hi\\\"\"; ls",
        "echo \"$(date +'%Y-%m-%d')\"",
        "echo $(echo \")\"); ls",
        "awk '{print $1}' README.md; ls",
        "awk -F'\"' '{print $2}' package.json; ls",
        "awk -F'\"' '/\"name\"/ {print $4}' package.json | head -1; echo ok",
        "awk 'BEGIN{print \"a;b\"}'; echo ok",
        "sed -n '1,5p' README.md; ls",
        "sed 's/\"//g' package.json; echo \"it's\"",
        "sed -n 's/.*\"name\": \"\\(.*\\)\".*/\\1/p' package.json",
        "sed -e 's/a/b/' -e \"s/it's/its/\" README.md | head",
        "jq '.name' package.json; ls",
        "jq -r '.scripts | keys[]' package.json; echo ok",
        "jq -r '.a // \"none\"' package.json; echo done",
        "grep -n \"it's\" README.md; ls",
        "grep -E 'a|b' README.md; grep -rn \"x\" src",
        "grep -c '\"' package.json; echo '\"'",
        "grep -rn 'rm -rf' src; ls",
        "grep -rn \"git reset --hard\" README.md; echo ok",
        "git log --grep='fix'; ls",
        "git log --grep=fix; ls",
        "git commit -m \"say \\\"hi\\\" (it's fine)\"; git status",
        "git log --format='%h %s'; git status",
        "git config user.name; ls",
        "for f in src/*.py; do echo \"${f##*/}\"; done",
        "while read -r l; do echo \"${l#\"${l%%[![:space:]]*}\"}\"; done < README.md",
        "if [ \"$(uname)\" = \"Linux\" ]; then echo \"it's linux\"; fi",
        "case \"${x#'\"'}\" in a) echo 1;; *) echo 2;; esac",
        "find . -name '*.py' -exec grep -l 'print' {} \\;; ls",
        "find src -name \"*.py\" | xargs grep -n \"print('hello')\"; echo ok",
        "printf '%s\\n' \"a;b\" 'c|d'; ls",
        "printf \"%s\\n\" \"${x//\\\"/\\\\\\\"}\"",
        "test -f \"README.md\"&& echo \"yes\"|| echo \"no\"",
        "echo \"a\"| tr 'a' 'b'; ls",
        "arr=(\"a b\" 'c\"d'); echo \"${arr[0]}\"; ls",
        "echo \"$(python3 -c \"print('it is')\")\"; ls",
        "echo \"$(python3 -c \"import json; print(json.dumps({\\\"a\\\": 1}))\")\"; ls",
        "v=$(grep '\"version\"' package.json | sed 's/.*\"\\([0-9.]*\\)\".*/\\1/'); echo \"$v\"",
        "npm test 2>&1 | grep -E \"ok|it's\" | tail -5; echo \"done\"",
        "diff <(sort README.md) <(sort \"package.json\"); echo \"$?\"",
    ]
}

private func resolvedDoor(_ harness: StressHarness, _ command: String) -> EvaluationResult {
    let context = FilesystemAnalysisContext(homeDirectory: HomePath(validating: "/isolated-home"))
    return evaluateWithSemantics(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        packs: harness.packs,
        engine: harness.engine,
        compiled: harness.compiled,
        filesystemProbe: { _ in .probed(context) }
    )
}
