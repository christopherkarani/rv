import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// Dynamic command names at the real door: the engine lifts the stop on a
/// name the line or the person's environment gives, and the checks after
/// it (package scripts, inline programs without a judge) read the program
/// too, never only `$(which perl)`.
@Suite("Dynamic command names at the door", .timeLimit(.minutes(4)))
struct DynamicHeadServiceTests {
    private static func decisions(_ command: String) async throws -> [Decision] {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for (path, text) in [
            ("scripts/build.js", ""), ("src/index.js", ""), ("x.py", "print(1)"), ("x.sh", "echo 1"),
            ("package.json", #"{"scripts":{"test":"vitest run","wipe":"git reset --hard"}}"#),
        ] {
            let file = place.repo.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        let full = await LeanStopsTests.verdict(command, home: place.full, cwd: place.cwd)
        return [lean.result.decision, full.result.decision]
    }

    @Test(arguments: [
        "\"$(command -v node)\" scripts/build.js",
        "\"$(npm bin)/eslint\" src",
        "$(which python3) -m pytest",
        "$EDITOR notes.txt",
        "${PAGER:-less} notes.txt",
        "$SHELL -lc 'echo ready'",
    ])
    func aNamedProgramRuns(command: String) async throws {
        #expect(try await Self.decisions(command) == [.allow, .allow], "\(command)")
    }

    /// Each with the plain line the shell may run: a list that stops that
    /// one stops it too (the lean list runs what rv cannot read after a
    /// copy, once its scan finds nothing). An unknown git alias behind a
    /// name keeps the unnamed-head stop, which lean never lifts.
    @Test(arguments: [
        ("$(command -v cd) ~ && $(command -v nosuch) rm Documents/thesis.docx", "cd ~ && rm Documents/thesis.docx"),
        ("$(which nosuch) cd ~ && $(which rm) Documents/thesis.docx", "cd ~ && rm Documents/thesis.docx"),
        ("$SHELL -lc 'git pf'", "bash -lc 'git pf'"),
        ("$(which git) pf", "git pf"),
        ("$(which perl) -e 'truncate \"/Users/me/notes.db\", 0'", "perl -e 'truncate \"/Users/me/notes.db\", 0'"),
        (
            "echo \"$( $(which perl) -e 'truncate \"/Users/me/notes.db\", 0' )\"",
            "echo \"$( perl -e 'truncate \"/Users/me/notes.db\", 0' )\""
        ),
        (
            "echo `$(which perl) -e 'truncate \"/Users/me/notes.db\", 0'`",
            "echo `perl -e 'truncate \"/Users/me/notes.db\", 0'`"
        ),
        ("$(which python3) < x.py", "python3 < x.py"),
        ("$(which nosuch) python3 < x.py", "python3 < x.py"),
        ("$(which npm) run wipe", "npm run wipe"),
        ("$(which nosuch) npm run wipe", "npm run wipe"),
    ])
    func aStopBehindANameStays(command: String, plain: String) async throws {
        let stops = try await Self.decisions(command).map { $0 != .allow }
        let plainStops = try await Self.decisions(plain).map { $0 != .allow }
        #expect(plainStops.last == true, "\(plain)")
        #expect(zip(stops, plainStops).allSatisfy { $0 || $1 == false }, "\(command): \(stops), \(plainStops)")
    }

    /// A name read as a program that denies stops both lists, also when
    /// another reading is one rv cannot read.
    @Test(arguments: [
        "$EDITOR -r ~/Documents/thesis", "$X -r ~/Documents/thesis", "$EDITOR ~/Documents/a.md; $X -rf .",
        "$SHELL -c 'rm -r ~/Documents/thesis'",
    ])
    func aNameThatMayDeleteStops(command: String) async throws {
        for decision in try await Self.decisions(command) {
            #expect(decision != .allow, "\(command)")
        }
    }

    /// Otherwise a lookup gets the verdict of the name it finds.
    @Test(arguments: [
        ("perl", "-e 'truncate \"/Users/me/notes.db\", 0'"), ("python3", "< x.py"), ("python3", "x.py"),
        ("bash", "x.sh"), ("bash", "< x.sh"), ("npm", "test"), ("npm", "run wipe"), ("node", "--run test"),
        ("git", "status"),
    ])
    func aLookupGetsThePlainVerdict(program: String, arguments: String) async throws {
        let plain = try await Self.decisions(program + " " + arguments)
        #expect(try await Self.decisions("$(which \(program)) \(arguments)") == plain, "\(program) \(arguments)")
    }
}
