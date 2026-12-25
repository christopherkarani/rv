import Foundation
import RVDomain
import RVPolicy
import RVUndo
import Testing
@testable import RVService

/// What rv lets an agent's command take, `rv undo` gives back. Each command
/// is decided as the agent's hook call is, really run, and undone.
@Suite("rv undo gives back what a command takes", .copyBudget(.seconds(30)), .timeLimit(.minutes(4)))
struct UndoRoundTripTests {
    typealias Place = LeanStopsTests.Place

    /// Files and links of the project, but for git's own and the versions
    /// of the agent's that `rv undo` sets aside.
    typealias Files = [String: String]

    /// A command and the tool it needs, where a machine may lack it.
    struct Case: CustomTestStringConvertible {
        let command: String
        var tool: String? = nil
        var testDescription: String { command }
    }

    static let cases: [Case] = [
        "rm notes.txt", "rm -f local.db", "rm src/main.py", "rm -r src", "rm -rf src build", "rm *.txt",
        "rm -f src/{main,util}.py", "rm './it'\\''s mine.md'", "unlink notes.txt",
        "for f in notes.txt local.db; do rm $f; done", "bash -c 'rm -rf src'", "cd src && rm main.py; cd ..",
        "N=notes.txt; rm \"$N\"", "true && rm notes.txt || true", "echo x > notes.txt", ": > notes.txt",
        "cat /dev/null > src/main.py", "cat > notes.txt <<'E'\nother\nE", "echo x | tee notes.txt src/main.py",
        "cp new.txt notes.txt", "mv new.txt notes.txt", "mv notes.txt src/main.py", "cp -r other/. src/",
        "install new.txt notes.txt", "ln -sf /dev/null notes.txt", "dd if=/dev/zero of=src/main.py count=1 2>/dev/null",
        "perl -i -pe 's/.*//' src/main.py", "tar -xf src.tar", "tar -xf src.tar -C .", "sort -o notes.txt /dev/null",
        "awk 'BEGIN{print \"x\" > \"notes.txt\"}'", "git rm -q -f notes.txt", "git mv -f notes.txt src/main.py",
        "git checkout-index -f -a", "git checkout -- notes.txt", "git restore notes.txt src/main.py",
        "git checkout -- notes.txt && rm local.db", "git apply -R change.patch",
    ].map { Case(command: $0) } + [
        Case(command: "sed -i d notes.txt", tool: "gsed-style"), Case(command: "truncate -s 0 src/main.py", tool: "truncate"),
        Case(command: "shred -u notes.txt", tool: "shred"), Case(command: "shred notes.txt", tool: "shred"),
        Case(command: "python3 -c \"import os; os.truncate('notes.txt', 0)\"", tool: "python3"),
        Case(command: "rsync -a --delete other/ src/", tool: "rsync"),
        Case(command: "rsync -a other/ src/", tool: "rsync"), Case(command: "unzip -o -q src.zip", tool: "zip and unzip"),
        Case(command: "tar --remove-files -cf a.tar src", tool: "gnu-tar"),
    ]

    @Test("every file a command deletes or writes over is back as it was", arguments: cases)
    func roundTrip(_ example: Case) async throws {
        if let tool = example.tool, Self.has(tool) == false { try Test.cancel("no \(tool) here") }
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let before = try Self.files(place)
        // One hook call, so one id: what it takes comes back in one go.
        let result = await DecisionCall.$current.withValue(DecisionCall()) {
            await LeanCopyFirstTests.apply(example.command, place: place)
        }
        try #require(result.decision == .allow, "rv lets it run")
        try Self.run(example.command, in: place.repo)
        #expect(try Self.files(place) != before, "it takes something")

        let store = LeanCopyFirstTests.store(place)
        let moment = try #require(UndoMoment.all(in: store.list()).first)
        #expect(moment.notes == [])
        for copy in moment.copies { _ = try UndoRestore.restore(copy, from: store, into: copy.repoRoot) }
        let after = try Self.files(place)
        for (path, content) in before { #expect(after[path] == content, "\(path)") }
    }

    @Test("a command that takes nothing leaves no copy", arguments: [
        "ls -la", "cat notes.txt", "grep -rn x . | head", "echo x > brand-new.txt", "echo x >> notes.txt", "touch notes.txt",
        "mkdir -p out/deep", "cp notes.txt copy.txt", "mv notes.txt moved.txt", "git status", "git add -A",
        "git commit -q -m wip", "git switch -q feature", "git stash list", "rm -f nothing-there.txt", "rm -rf build",
        "tar -cf /dev/null src", "echo x > /tmp/rv-undo-round-trip.txt",
    ])
    func nothingTaken(_ command: String) async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        try? FileManager.default.removeItem(at: place.repo.appendingPathComponent("build"))
        #expect(await LeanCopyFirstTests.apply(command, place: place).decision == .allow)
        #expect(LeanCopyFirstTests.store(place).list() == [])
    }

    /// Two tracked files, one with unsaved work, two untracked, an ignored
    /// database and a folder nothing refills.
    static func place() throws -> Place {
        let place = try LeanStopsTests.place()
        let write = { try LeanUnreadCopyTests.write($0, $1, place) }
        try write(".gitignore", "*.db\n")
        try write("src/main.py", "print('one')\n")
        try write("src/util.py", "util\n")
        try GitFixture.git(["add", "-A"], in: place.repo)
        try GitFixture.git(
            ["-c", "user.name=rv", "-c", "user.email=rv@example.invalid", "commit", "-q", "-m", "two"], in: place.repo)
        try write("notes.txt", "unsaved notes\n")
        try write("change.patch", GitFixture.git(["diff"], in: place.repo) + "\n")
        try write("src/main.py", "print('unsaved')\n")
        try write("local.db", "rows\n")
        try write("new.txt", "the agent's\n")
        try write("it's mine.md", "mine\n")
        try write("build/kept.txt", "built by hand\n")
        try write("other/main.py", "the agent's too\n")
        let pack = "mkdir -p .pack/src && cp new.txt .pack/src/main.py && cp new.txt .pack/notes.txt"
            + " && tar -C .pack -cf src.tar src notes.txt"
            + " && { ! command -v zip >/dev/null || (cd .pack && zip -q -r ../src.zip src notes.txt); } && rm -r .pack"
        try run(pack, in: place.repo)
        return place
    }

    static func run(_ command: String, in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(command)")
    }

    static func files(_ place: Place) throws -> Files {
        var files: Files = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: place.repo.path)
        where path.hasPrefix(".git/") == false && path.contains(".from-agent") == false {
            let full = place.repo.path + "/" + path
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: full) {
                files[path] = "-> " + link
            } else if let data = FileManager.default.contents(atPath: full) {
                files[path] = String(decoding: data, as: UTF8.self)
            }
        }
        return files
    }

    private static func has(_ tool: String) -> Bool {
        let probe = switch tool {
        case "gsed-style": "sed --version | grep -q GNU"
        // `place` packs src.zip with zip.
        case "zip and unzip": "command -v zip && command -v unzip"
        case "gnu-tar": "tar --version | grep -q GNU"
        default: "command -v \(tool)"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "(\(probe)) >/dev/null 2>&1"]
        return (try? process.run()).map { process.waitUntilExit(); return process.terminationStatus == 0 } ?? false
    }
}
