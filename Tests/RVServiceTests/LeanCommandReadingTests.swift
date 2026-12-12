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
            "$W --help",
            "$W --help 2>&1",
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
}
