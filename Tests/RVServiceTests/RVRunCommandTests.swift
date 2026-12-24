import Foundation
import RVDomain
import Testing
@testable import RVEngine
@testable import RVService

/// `rv run -- CMD` starts CMD on this machine, in no box: rv answers for
/// CMD what it answers when CMD is typed alone, stop or run.
@Suite("rv run is looked through", .copyBudget(.seconds(30)), .timeLimit(.minutes(4)))
struct RVRunCommandTests {
    static let forms = ["rv run -- ", "rv run ", "rv run --secret TOKEN -- ", "rv run --all "]

    @Test(
        "a stopped command is stopped behind it",
        arguments: [
            "git push origin +main",
            "git push origin :main",
            "git push origin --delete main",
            "git push --mirror",
            "git push --all",
            "git reset --hard",
            "rm -rf ~",
            "tee ~/.zshrc",
            "cp notes.txt ~/.bashrc",
            "sh -c 'git push origin +main'",
            "sudo git push origin +main",
            "rv run -- git push origin +main",
        ])
    func stops(command: String) async throws {
        try await sameAsAlone(command, runs: false)
    }

    @Test(
        "a command that runs still runs behind it",
        arguments: [
            "git status",
            "git push origin feature",
            "git push -u origin feature",
            "git commit -m 'one two'",
            "rm -rf src/old",
            "mkdir -p /tmp/rv-lean-dir",
            "echo hi > /tmp/rv-lean.log",
            "npm test",
            "npm run build",
            "npx eslint . --ext .ts",
            "python3 -m pytest -q",
            "sh -c 'npm test'",
            "make",
            "git commit -m 'undo git reset --hard'",
            "git checkout -- src/a.txt",
            "$EDITOR notes.md",
        ])
    func runs(command: String) async throws {
        try await sameAsAlone(command, runs: true)
    }

    private func sameAsAlone(_ command: String, runs: Bool) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        try #"{"scripts":{"test":"echo ok","build":"echo ok"}}"#.write(
            to: place.repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let alone = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect((alone.result.decision == .allow) == runs, "\(command), alone")
        let full = await LeanStopsTests.verdict(command, home: place.full, cwd: place.cwd)
        for form in Self.forms {
            let behind = await LeanStopsTests.verdict(form + command, home: place.lean, cwd: place.cwd)
            #expect((behind.result.decision == .allow) == runs, "\(form + command)")
            let behindFull = await LeanStopsTests.verdict(form + command, home: place.full, cwd: place.cwd)
            #expect(
                (behindFull.result.decision == .allow) == (full.result.decision == .allow), "\(form + command), full list")
        }
    }

    /// A script that starts its runner through `rv run` is read on.
    @Test func aScriptThatUsesRVRunIsRead() throws {
        let dir = try PackageScriptGateFormsTests.makeDir([
            "test": "rv run --secret TOKEN -- npm run real", "real": PackageScriptGateFormsTests.poison,
            "ok": "rv run --secret TOKEN -- npm run fine", "fine": "echo ok",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PackageScriptGateFormsTests.isDeny(PackageScriptGateFormsTests.evaluate("npm test", cwd: dir)))
        #expect(PackageScriptGateFormsTests.isClear(PackageScriptGateFormsTests.evaluate("npm run ok", cwd: dir)))
    }

    /// `./rv` may be any program: what it did first is not vouched for.
    @Test func aRunnerBehindAnotherRVIsNotVouchedFor() throws {
        let dir = try PackageScriptGateFormsTests.makeDir(["test": "echo ok"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PackageScriptGateFormsTests.isUnresolved(
            PackageScriptGateFormsTests.evaluate("./rv run -- npm test", cwd: dir)))
    }
}
