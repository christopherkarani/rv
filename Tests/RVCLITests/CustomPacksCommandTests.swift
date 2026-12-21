import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPolicy
import RVService
@testable import RVCLI

/// G5: the owner's own packs through `rv packs`, `rv packs test`,
/// `rv protect` and `rv packs new`.
@Suite("custom packs")
struct CustomPacksCommandTests {
    static let acme = """
    {
      "schema_version": 1,
      "id": "custom.acme",
      "name": "Acme",
      "description": "Acme deploy tool.",
      "keywords": ["acme"],
      "destructive_patterns": [
        {
          "name": "prod-rollback",
          "pattern": "\\\\bacme\\\\s+rollback\\\\s+--env\\\\s+prod\\\\b",
          "severity": "critical",
          "description": "Rolls production back.",
          "safer_command": "acme status --env prod",
          "examples": {
            "stop": ["acme rollback --env prod"],
            "allow": ["acme rollback --env staging"]
          }
        }
      ]
    }
    """

    static func install(_ text: String, _ name: String, home: HomeDirectory) throws {
        let folder = CustomPackDirectory.url(home: home)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func run(_ home: HomeDirectory, _ body: @escaping () async throws -> Void) async throws -> CLIOutputCapture {
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) { try await body() }
        return capture
    }

    @Test func packsTest_customPack_isTestedLikeABundledOne() async throws {
        let home = try isolatedHome()
        try Self.install(Self.acme, "acme.json", home: home)
        let capture = try await Self.run(home) {
            let command = try Packs.TestPack.parse(["custom.acme", "--plain", "--no-color"])
            await #expect(throws: ExitCode(0)) { try await command.run() }
        }
        #expect(capture.stdout == "  ✓ prod-rollback   stops 1 · allows 2\n\n  ✓ Ready. rv protect acme\n")
    }

    @Test func protect_customPack_byItsName() async throws {
        let home = try isolatedHome()
        try Self.install(Self.acme, "acme.json", home: home)
        let capture = try await Self.run(home) { try await Protect.parse(["acme"]).run() }
        #expect(capture.stdout.hasPrefix("◆ rv protect\n\n✓ Turned on Acme 1 check"), "\(capture.stdout)")
        #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(rawValue: "custom.acme")))
    }

    @Test func brokenPack_testSaysWhy_protectChangesNothing() async throws {
        let home = try isolatedHome()
        try Self.install(Self.acme.replacingOccurrences(of: "\"severity\": \"critical\"", with: "\"severity\": \"low\""),
                         "acme.json", home: home)
        let test = try await Self.run(home) {
            let command = try Packs.TestPack.parse(["custom.acme", "--plain", "--no-color"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(test.stdout == """
              ✕ custom.acme did not load: rule prod-rollback: severity must be critical or high (custom rules stop commands)
              > Fix it in ~/.config/rv/packs/acme.json, then test it again.

            """)
        let protect = try await Self.run(home) {
            let command = try Protect.parse(["acme"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(protect.stderr.hasPrefix("✕ Pack custom.acme did not load, so nothing changed: rule prod-rollback: severity"))
        #expect(protect.stderr.hasSuffix("\n\n  See why:\n    rv packs test custom.acme\n"))
        #expect(PacksConfigStore.isAbsent(home: home))
    }

    @Test func packsList_showsYoursAndWhyOneDidNotLoad() async throws {
        let home = try isolatedHome()
        try Self.install(Self.acme, "acme.json", home: home)
        try Self.install("{ nope", "garbled.json", home: home)
        try await withCLIProcess(home: home) { try await Protect.parse(["acme"]).run() }
        let capture = try await Self.run(home) {
            try await Packs.List.parse(["--enabled", "--plain", "--no-color"]).run()
        }
        let lines = capture.stdout.split(separator: "\n").map(String.init)
        let at = try #require(lines.firstIndex(of: "  custom (yours):"))
        #expect(lines[at + 1] == "    ✓ custom.acme - Acme")
        #expect(lines[at + 2] == "    ✕ custom.garbled - not loaded: not valid JSON (a pack is one JSON object)")
        #expect(lines.last == "4 of 90 packs on. See every pack: rv packs --all")
    }

    @Test func packsList_noCustomPacks_unchanged() async throws {
        let home = try isolatedHome()
        let capture = try await Self.run(home) {
            try await Packs.List.parse(["--enabled", "--plain", "--no-color"]).run()
        }
        #expect(capture.stdout.contains("custom") == false)
        #expect(capture.stdout.hasSuffix("3 of 89 packs on. See every pack: rv packs --all\n"))
    }

    @Test func packsNew_writesAStarterThatPasses() async throws {
        let home = try isolatedHome()
        let capture = try await Self.run(home) { try await Packs.NewPack.parse(["acme_deploy"]).run() }
        let path = CustomPackDirectory.fileURL(home: home, stem: "acme_deploy").path
        #expect(capture.stdout == "  ✓ Wrote \(path). It starts off.\n  > Write your rules, then: rv packs test custom.acme_deploy\n")
        let test = try await Self.run(home) {
            let command = try Packs.TestPack.parse(["custom.acme_deploy", "--plain", "--no-color"])
            await #expect(throws: ExitCode(0)) { try await command.run() }
        }
        #expect(test.stdout == "  ✓ destroy   stops 1 · allows 3\n\n  ✓ Ready. rv protect acme_deploy\n")
    }

    @Test func packsTest_file_beforeInstalling() async throws {
        let home = try isolatedHome()
        let file = URL(fileURLWithPath: home.rawValue).appendingPathComponent("acme-deploy.json")
        try Data(Self.acme.utf8).write(to: file)
        let capture = try await Self.run(home) {
            let command = try Packs.TestPack.parse([file.path, "--plain", "--no-color"])
            await #expect(throws: ExitCode(0)) { try await command.run() }
        }
        #expect(capture.stdout == "  ✓ prod-rollback   stops 1 · allows 2\n\n  ✓ Ready. cp \(file.path) ~/.config/rv/packs/acme.json\n")
    }

    @Test func packsTest_file_withARepeatedID_isRefused() async throws {
        let home = try isolatedHome()
        let file = URL(fileURLWithPath: home.rawValue).appendingPathComponent("aaa.json")
        let spoof = Self.acme.replacingOccurrences(
            of: #""id": "custom.acme","#, with: #""id": "custom.acme", "id": "custom.aaa","#)
        try Data(spoof.utf8).write(to: file)
        let capture = try await Self.run(home) {
            let command = try Packs.TestPack.parse([file.path, "--plain", "--no-color"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(capture.stdout.hasPrefix("  ✕ custom.aaa did not load: the key id is written twice in one object\n"))
    }

    @Test func packsList_warnsWhenAnEnabledPackStopsLoading() async throws {
        let home = try isolatedHome()
        try Self.install(Self.acme, "acme.json", home: home)
        try await withCLIProcess(home: home) { try await Protect.parse(["acme"]).run() }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666],
            ofItemAtPath: CustomPackDirectory.url(home: home).appendingPathComponent("acme.json").path)
        let capture = try await Self.run(home) { try await Packs.List.parse(["--enabled", "--plain", "--no-color"]).run() }
        #expect(capture.stderr == "warning: custom.acme is on but did not load: other accounts can change it (chmod go-w); rv stops commands with acme until you fix it\n")
        #expect(capture.stdout.contains("    ✕ custom.acme - not loaded: other accounts can change it (chmod go-w)"))
        // An unrelated pack still turns on.
        let protect = try await Self.run(home) { try await Protect.parse(["redis"]).run() }
        #expect(protect.stdout.hasPrefix("◆ rv protect\n\n✓ Turned on Redis 13 checks"))
        // Bare `rv protect` (and bare `rv packs`) names it with the fix.
        let view = try await Self.run(home) { try await Protect.parse([]).run() }
        #expect(view.stdout.contains("  ✕ acme     didn't load: other accounts can change it (chmod go-w)"), "\(view.stdout)")
        #expect(view.stdout.contains("> See what's wrong: rv packs test custom.acme"))
    }
}
