import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// Guard mode (the lean list) on commands whose only "risk" was how rv read
/// the shell text: a variable the same command set to a literal, a quoted
/// regex or jq program the view split at `|`, a separator glued to a word,
/// a read inside a substitution. The real risks next to them still stop.
@Suite("Lean: reading the command", .timeLimit(.minutes(4)))
struct LeanCommandReadingTests {
    @Test(
        "runs: the reading is no longer a write",
        arguments: [
            "OUT=/tmp/rv-read-run1 && mkdir -p $OUT && echo hi > $OUT/t.log 2>&1",
            "OUT=/tmp/rv-read-run2; echo hi > $OUT/t.log 2>&1",
            "D=.build/rv-read; mkdir -p $D && cp notes.txt $D/notes.txt",
            "W=/usr/bin/true; $W --help",
            "W=/usr/bin/true; $W --version 2>&1 | head -5",
            #"gh run list -b main -L 6 --json name,conclusion --jq '.[]|"\(.name) \(.conclusion)"'"#,
            #"gh run view 1 --json jobs --jq '[.jobs[]|.conclusion]|group_by(.)|map("\(.[0]):\(length)")'"#,
            #"python3 find.py every.txt 'a\.b' 'c|d.{0,40}(e|f)' > found.txt"#,
            #"G=gui/$(id -u); echo $G"#,
            #"f=$(ls -d *x*)/y.jsonl; echo $f"#,
            #"cd Sources; grep -rn "any \w*\|: (\w.*) -> " a.swift | head -15"#,
            #"cd Sources; grep -nE ': Bool|\w+\?' a.swift | head -20"#,
            #"for k in 'enum X' 'a|b'; do grep -rn "$k" . | head -2; done"#,
            #"swift test --skip-build --filter "A.Box|B.Workspace" 2>&1 | tail -3"#,
            #"echo x; grep -E "Executed .* tests" t.log | tail -2"#,
            #"echo x; grep -o '"k.type": "[a-z_]*"' all.txt | sort | uniq -c"#,
            "kill $(cat /tmp/rv-read-none.pids) 2>/dev/null; true",
            #"(echo hi > /tmp/rv-read-b.log 2>&1; echo "exit=$?" >> /tmp/rv-read-b.log)"#,
            "L=/tmp/rv-read-l && (echo a > $L/a.log 2>&1; echo b >> $L/a.log)",
            // `python3 -c` code that runs nothing: python reads its pieces, the shell none.
            #"for n in a b; do python3 -I -c "import json;print('$n',{k:round(v,1) for k,v in {}.items()})"; done"#,
        ]
    )
    func runs(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        try FileManager.default.createDirectory(
            at: place.repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
    }

    @Test(
        "stops: a resolved variable shows the real risk, an unknown one stays unknown",
        arguments: [
            "R=/; rm -rf $R",
            "H=~; rm -rf $H",
            "C=~/.config/rv; echo {} > $C/config.json",
            "K=.env; cat $K",
            "S=~/.ssh/id_rsa; cat $S",
            "D=/tmp/rv-read-x; read D; rm -rf ~",
            "X=git; $X reset --hard",
            "P=main; git push --force origin $P",
            #"echo x; grep KEY .env"#,
            #"echo x; cat .env"#,
            #"grep -E "Executed .* tests" t.log; cp .env /tmp"#,
            #"python3 find.py 'a|b' && cat ~/.ssh/id_rsa"#,
            "(echo hi > /tmp/rv-read-c.log 2>&1; rm -rf ~)",
            "(cd /tmp && rm -rf ~/proj) 2>&1 | tail -1",
            "(echo a; cp /dev/zero /dev/sda)",
            // A variable rv cannot be sure of keeps its stop.
            "HOME=/tmp/rv-read-safe\r rm -rf $HOME",
            "X=/tmp/rv-read-safe; printf -vX %s ~; rm -rf $X",
            "X=/tmp/rv-read-safe; compgen -VX ~; rm -rf $X",
            "X=/tmp/rv-read-safe; print -vX ~; rm -rf $X",
            "X=/tmp/rv-read-safe; wait -pX; rm -rf $X",
            "X=/tmp/rv-read-safe; : ${X::=/home}; rm -rf $X",
            "X=/tmp/rv-read-safe; rm -rf $X:h/..",
            "X=/tmp/rv-read-safe/a/b; rm -rf $X:h:h:h",
            "X=/tmp/rv-read-safe/link; rm -rf $X:A",
            "X=/tmp/rv-read-safe/link; rm -rf $X:a",
            // A quoted word a wrapper runs as shell is code.
            // `python3 -c` code that may run a shell is code.
            // A quoted redirect is git's word, not the shell's.
            "git clean '>' -fdx .",
            "git clean -d '>' -f .",
            "git clean 'x>' -fdx .",
            #"git clean "<" -ffdx ."#,
            "git reset '>' --hard",
            "git push origin HEAD:main '>' --force",
            #"git push origin "x>" --mirror"#,
            #"git push origin ";" --mirror"#,
            #"git push origin "|" --mirror"#,
        ]
    )
    func stops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect(lean.result.decision != .allow, "\(command) must stop")
    }

    @Test("a read inside a substitution runs where no repository is")
    func readInSubstitutionOutsideRepository() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let plain = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-read-plain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        let cwd = try #require(WorkingDirectory(validating: plain.path))
        for command in ["kill $(cat /tmp/rv-read-x/workers.pids)", "kill $(cat /tmp/rv-read-x/workers.pids); sleep 0"] {
            let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: cwd)
            #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
        }
        let wipe = await LeanStopsTests.verdict("kill $(cat /tmp/x.pids); rm -rf ~/proj", home: place.lean, cwd: cwd)
        #expect(wipe.result.decision != .allow)
    }

    @Test(
        "a redirect's & or | is no chain separator",
        arguments: [
            ("swift build > /tmp/x.log 2>&1; echo done", ["swift build > /tmp/x.log 2>&1", "echo done"]),
            ("a &>/dev/null & b", ["a &>/dev/null", "b"]),
            ("echo a >|f | cat", ["echo a >|f", "cat"]),
            ("cat <&3 && ls", ["cat <&3", "ls"]),
            (#"find . -exec rm {} \; ; ls"#, [#"find . -exec rm {} \;"#, "ls"]),
            ("a & b", ["a", "b"]),
            ("a | b || c", ["a", "b", "c"]),
        ]
    )
    func redirectIsNoSeparator(raw: String, segments: [String]) {
        #expect(shellChainSegments(raw) == segments)
    }

    @Test("groups stay whole only where the caller asks")
    func groupsStayWhole() {
        #expect(shellChainSegments("(a; b) && c", keepingGroups: true) == ["(a; b)", "c"])
        #expect(shellChainSegments("x $(a; b) | c", keepingGroups: true) == ["x $(a; b)", "c"])
        #expect(shellChainSegments("(a; b) && c") == ["(a", "b)", "c"])
    }

    /// Build 29 ("Packs are the stop list"): these stopped only on what rv
    /// could not read, or on a stop the host's list no longer holds; on the
    /// host they run and are logged as the stop full would make.
    /// SPEC: Cut: can't-read verdicts run (unresolvedInvocation, dynamic heads inside payloads).
    @Test(
        "runs on the host stop list (build 29): stops: a resolved variable shows the real risk, an unknown one stays unknown",
        arguments: [
            "$W --help",
            "$W --help 2>&1",
            "flock /tmp/rv-l -c 'true; $(printf rm) -rf ~/Documents'",
            "watch -n1 'true; $(printf rm) -rf ~/Documents'",
            "script -qc 'true; $(printf rm) -rf ~/Documents' /dev/null",
            "tmux new-session -d 'true; $(printf rm) -rf ~/Documents'",
            "su -c 'true; $(printf rm) -rf ~/Documents'",
            "parallel ::: 'true; $(printf rm) -rf ~/Documents'",
            "entr -s 'true; $(printf rm) -rf ~/Documents'",
            "expect -c 'spawn sh -c {true; $(printf rm) -rf ~/Documents}'",
            "busybox sh -c 'true; $(printf rm) -rf ~/Documents'",
            "flock /tmp/rv-l -c 'true; `printf rm` -rf ~/Documents'",
            "export R=rm; flock /tmp/rv-l -c 'true; $R -rf ~/Documents'",
            #"python3 -c 'import os; os.system("true; $(printf rm) -rf ~/Documents")'"#,
            #"for n in a; do python3 -c "import subprocess;subprocess.run('true; $(printf rm) -rf ~/Documents',shell=True)"; done"#,
        ]
    )
    func cantReadRuns(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect(lean.result.decision == .allow, "\(command) runs under lean")
    }
}
