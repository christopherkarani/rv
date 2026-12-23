import Foundation
import RVDomain
import Testing
@testable import RVService

/// Round four of real command shapes under the lean (default) list: false
/// stops from build 10's would-stop log on a Mac, and the stops each fix
/// must keep. `HOME` in a command is the test's home folder, `SCRATCH` a
/// folder in it that is no repository. Every path and name is made up.
@Suite("Real command shapes under lean, round four", .timeLimit(.minutes(6)))
struct RealShapesRound4Tests {
    typealias Place = LeanStopsTests.Place

    @Test(
        "runs: search words, quoted formats, arithmetic over a set number, and rv's own logs",
        arguments: [
            // A later grep's pattern is no file of the first grep.
            "grep -rnE \"todayEvents|decisionLog\" Sources --include='*.swift' | grep -v \"^Sources/RVCLI/.*///\" | head -60",
            "cat notes.txt | grep -v '^S/.*///'",
            // `\"` inside double quotes ends no quote.
            "grep -nE \"hold\\\"|spawn\" -r Sources | head -20; grep -nE \"signal|SIG|unlink\" Sources/a.swift | head -60",
            // A `>` in a format string is no redirect.
            "stat -f '%SB -> %Sm' -t '%H:%M:%S' notes.txt",
            "date '+%H -> %M'",
            // A name set to a number, read bare inside `$(( ))` and as `$A`.
            "A=120; F=Sources/a.swift; sed -n \"$A,$((A+75))p\" $F",
            // Arithmetic rv can't work out runs after a copy (Chris, 21 Dec 2026).
            "sed -n \"$A,$((A+75))p\" notes.txt",
            // A move with fixed paths, and a later line naming a variable.
            "[ -e .build/x-1 ] || mv .build/x .build/x-1\nbash -n $S/run.sh && cut -c1-230 $S/run.sh",
            // rv's logs, as Chris chose (19 Dec 2026).
            "tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220",
            "grep -c would_be ~/.config/rv/decisions/*.jsonl",
            "wc -l ~/.config/rv/judge-log.jsonl ~/.config/rv/blocks.jsonl",
            "shasum -a 256 ~/.config/rv/microvm/kernel/2026.12.1/vmlinux",
        ]
    )
    func falseStopsRun(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound3Tests.lean(command, place)
        #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
    }

    @Test(
        "stops: what each round-four reading must never let through",
        arguments: [
            // A pattern blanked never hides a file read.
            "grep a Sources | cat .env",
            "grep -l x ~/.ssh/* | head",
            "grep a Sources | grep b ~/.ssh/id_rsa",
            // A format kept only for printers: a real redirect still counts.
            // An unknown name in arithmetic can run code.
            // A move continued onto the next line keeps its dynamic path.
            "mv notes.txt \\\n$X/b",
            // rv's config: anything but its logs, and every write.
            "cat ~/.config/rv/mcp.json",
            "cat ~/.config/rv/seats.json",
            "cat ~/.config/rv/workspace-sessions.jsonl",
            "cat ~/.config/rv/blocks.jsonl ~/.config/rv/secrets.json",
            "cat ~/.config/rv/decisions/../mcp.json",
            "cat ~/.config/rv/blocks.json*",
            "cat ~/.config/rv/microvm/box1/seats.json",
            "grep -r token ~/.config/rv",
            "grep -r token ~/.config/rv/",
            "grep -f ~/.config/rv/mcp.json ~/.config/rv/blocks.jsonl",
            "jq --rawfile a ~/.config/rv/secrets.json . ~/.config/rv/blocks.jsonl",
            "cat $(echo ~/.config/rv/blocks.jsonl)",
            "tail ~/.config/rv/blocks.jsonl | xargs cat",
            "cat ~/.config/rv/decisions/*.jsonl | sh",
            "cat ~/.config/rv/decisions/x ~/.ssh/id_rsa",
            "echo x > ~/.config/rv/box-landings.jsonl",
            "echo x >> ~/.config/rv/blocks.jsonl",
            "rm ~/.config/rv/blocks.jsonl",
            "cp /tmp/x ~/.config/rv/blocks.jsonl",
            "tee ~/.config/rv/blocks.jsonl < /tmp/x",
            "sed -i 's/a/b/' ~/.config/rv/blocks.jsonl",
            "mv ~/.config/rv/decisions /tmp/d",
            "truncate -s0 ~/.config/rv/blocks.jsonl",
            "cat ~/.config/rv/blocks.jsonl > ~/.config/rv/config.json",
            "bash -c 'cat ~/.config/rv/mcp.json'",
            // A glob old bash matches against `..` reaches the token files.
            "cat ~/.config/rv/decisions/.?/mcp.json",
            "cat ~/.config/rv/decisions/.*/mcp.json",
            "tail -n 999 ~/.config/rv/decisions/.[.]/workspace-sessions.jsonl",
            "cat ~/.config/rv/microvm/kernel/.?/.?/seats.json",
            "grep -r . ~/.config/rv/decisions/.?/",
            "cat ~/.config/rv/decisions/*/../mcp.json",
            // No quote opens in a comment: the next line still runs.
            "echo hi # \"\\\"\nrm -rf ~\n# \"\"",
            "echo hi # \"\\\"\ncat ~/.ssh/id_rsa\n# \"\"",
            "echo hi # \"\ncat ~/.ssh/id_rsa\n# \"",
            "echo hi # it's\nrm -rf ~\n# it's",
            // A blank the shell keeps in the word starts no comment.
            "echo a\\ #; rm -rf ~",
            // A quoted newline in a move keeps its dynamic path.
            // Brace expansion reaches `..`; jq loads modules off its library path.
            "cat ~/.config/rv/decisions/.{.,}/mcp.json",
            "grep -r . ~/.config/rv/decisions/.{.,}",
            "jq -L ~/.config 'import \"rv/mcp\" as $m; $m' ~/.config/rv/blocks.jsonl",
            // A shell with comments off reads these quotes; one with them on, not.
            "echo #\"\n\"; rm -rf ~; echo \"\n#\"",
            "(( 1 #\"\n\" )); rm -rf ~; echo \"\n#\"",
            "echo '\u{301} #'; rm -rf ~; echo '\u{301}'",
            "echo x # \\\"\nrm -rf ~",
        ]
    )
    func stillStops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound3Tests.lean(command, place)
        #expect(lean.result.decision != .allow, "\(command) ran")
    }

    /// Build 29 ("Packs are the stop list"): these stopped only on what rv
    /// could not read, or on a stop the host's list no longer holds; on the
    /// host they run and are logged as the stop full would make.
    /// SPEC: Cut: can't-read verdicts, out-of-repo-write off the kept places, pack fix 1 (reads of ~/.config/rv), pack fix 3 (dynamic redirect).
    @Test(
        "runs on the host stop list (build 29): stops: what each round-four reading must never let through",
        arguments: [
            "date '+%H' > $OUT",
            "sh -c 'echo > $X'",
            "awk '{print > \"/etc/x\"}' notes.txt",
            "cat ~/.config/rv/config.json",
            "mv notes.txt 'a\nb' \"$TARGET\"",
            "printf 'a > b' > $X",
        ]
    )
    func cantReadRuns(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = try await RealShapesRound3Tests.lean(command, place)
        #expect(lean.result.decision == .allow, "\(command) runs under lean")
    }
}
