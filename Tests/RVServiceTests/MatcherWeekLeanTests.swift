import Foundation
import RVDomain
import Testing
@testable import RVService

/// Matcher false stops from a week of agent work (week 28, groups B4 to
/// B9) through the real lean route: each shape runs, and the danger beside
/// it still stops. `HOME` in a command is the test's home folder. Every
/// path and name is made up.
@Suite("Matcher week shapes under lean", .timeLimit(.minutes(4)))
struct MatcherWeekLeanTests {
    static func lean(_ command: String, _ place: LeanStopsTests.Place) async -> GatedVerdict {
        await LeanStopsTests.verdict(
            command.replacingOccurrences(of: "HOME", with: place.lean.rawValue), home: place.lean, cwd: place.cwd)
    }

    @Test(
        "runs",
        arguments: [
            // B4: a log named by a run-time date, from anywhere or after a cd.
            "tail -8 ~/.config/rv/decisions/$(date -u +%F).jsonl | cut -c1-200; echo done",
            "cd ~/.config/rv/decisions && tail -3 $(date +%F).jsonl",
            // B5: find that only lists names in rv's folder.
            "cd ~/.config/rv; find . -type f \\( -name '*.log' -o -name '*.jsonl' \\) -newermt '2026-01-02 03:04' 2>/dev/null | head -30",
            // B6: rv's status and help pages.
            "~/.local/bin/rv auto status </dev/null 2>&1 | head -12",
            "rv budget --help --all 2>&1 | grep -iE 'plain|json'",
            "rv term --help --all 2>&1 | grep -i once",
            // B7: rv's dev build judging words, by path or a literal variable.
            ".build/debug/rv test --json 'rm -rf ~/x' </dev/null | head -3",
            ".build/release/rv-cli why \"git reset --hard\" --json",
            "RV=.build/debug/rv; $RV why 'git reset --hard'",
            // B8: a temp folder held in a variable, after a cd into it.
            "d=/tmp/rv-mw-test.AbC; cd \"$d\" && rm -rf \"$d/sub\"; echo \"exit $?\"; ls -la \"$d\"",
            "T=/tmp/rv-mw-test.AbC; rm -rf \"$T\"",
            // B9: a named-file checkout the copy can be placed for.
            "git checkout -q -- README.md",
        ]
    )
    func runs(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await Self.lean(command, place)
        #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
    }

    @Test(
        "still stops",
        arguments: [
            // B4: a key file, a write, or a program that builds the name.
            "tail ~/.config/rv/decisions/$(date +%F; cat ~/.config/rv/seats.json)",
            "cat ~/.config/rv/$(date +%F)/../seats.json",
            "echo x >> ~/.config/rv/decisions/$(date +%F).jsonl",
            "python3 -c \"import os; print(open(os.path.expanduser('~/.config/rv/'+'seats.json')).read())\"",
            // B5: find that runs, deletes or writes.
            "cd ~/.config/rv; find . \\( -name '*.json' \\) -exec cat {} +",
            "cd ~/.config/rv; find . \\( -name '*.json' \\) -delete",
            // B6: weakening forms.
            "rv auto off",
            "rv auto status off",
            "rv budget 20 --help --all",
            // B7: rv by its path that weakens rv, or danger beside it.
            ".build/debug/rv uninstall",
            "./rv-cli packs disable core.git",
            "RV=.build/debug/rv; $RV observe on",
            ".build/debug/rv test 'x' && rm -rf ~",
            "$X/rv test 'rm -rf ~/x'",
            // Review of 22 Dec: a path rv's installer and a repo's build never
            // use may be any program (`ln -sf /bin/sh rv`), so its words are
            // a command (flips/review-1222.md).
            "./rv-cli why 'git push --force origin main'",
            // B8: a system folder or a path above the temp folder, through a
            // variable (this test's home is itself in a temp folder).
            "d=/etc; cd \"$d\" && rm -rf \"$d/hosts\"; ls",
            "d=/tmp/rv-mw-test.AbC; cd \"$d\" && rm -rf \"$d/../..\"; ls",
            "d=/tmp/rv-mw-test.AbC; cd \"$d\" && rm -rf ~; ls",
            // B9: a discard rv cannot place a copy for, or of everything.
            "cd HOME/a; git status; cd ../b && git checkout -q -- README.md",
            "git checkout -q -- .",
        ]
    )
    func stops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await Self.lean(command, place)
        #expect(lean.result.decision != .allow, "\(command) must stop under lean")
    }
}
