import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTheme
@testable import RVCLI
import RVHistory

struct PacksCommandRunTests {
    @Test func list_missingHome() async throws {
        try await withCLIProcess(environment: [:]) {
            let command = try Packs.List.parse([])
            await #expect(throws: ExitCode(1)) {
                try await command.run()
            }
        }
    }

    @Test func list_defaultPrettyAndRobot() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            let pretty = try Packs.List.parse(["--plain", "--no-color"])
            try await pretty.run()
            let robot = try Packs.List.parse(["--json"])
            try await robot.run()
            let verbose = try Packs.List.parse([
                "--verbose", "--expand", "--max-patterns", "0", "--search", "git",
            ])
            try await verbose.run()
            let enabled = try Packs.List.parse(["--enabled", "--category", "core"])
            try await enabled.run()
            let all = try Packs.List.parse(["--all", "--enabled"])
            try await all.run()
        }
    }

    @Test func list_emptyFilterHints() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            let none = try Packs.List.parse(["--search", "zzz-no-such-pack"])
            try await none.run()
            let category = try Packs.List.parse(["--category", "no-such-category"])
            try await category.run()
        }
        try PacksConfigStore.save(
            PacksConfig(enabled: [], disabled: ["core.git", "core.filesystem", "system.disk"]),
            home: home
        )
        try await withCLIProcess(home: home) {
            let enabled = try Packs.List.parse(["--enabled"])
            try await enabled.run()
        }
    }

    @Test func filter_trimsEmptyCategoryAndSearch() throws {
        let snapshot = try PacksFacade.list(home: try isolatedHome())
        #expect(snapshot.packs.isEmpty == false)
        let same = PacksListFilter.apply(
            snapshot,
            category: "   ",
            search: "   ",
            enabledOnly: false
        )
        #expect(same == snapshot)
    }

    @Test func enable_missingHomeEmptyAndUnknown_failBeforeTheOwnerCheck() async throws {
        // G3: names and config are checked before the owner is asked, so
        // these fail with their own error, not the owner refusal.
        try await withCLIProcess(environment: [:]) {
            let home = try Packs.Enable.parse(["core.git"])
            await #expect(throws: ExitCode(1)) {
                try await home.run()
            }
        }
        let isolated = try isolatedHome()
        try await withCLIProcess(home: isolated) {
            var empty = Packs.Enable()
            empty.ids = []
            await #expect(throws: (any Error).self) {
                try await empty.run()
            }
            let unknown = try Packs.Enable.parse(["not-a-pack"])
            await #expect(throws: ExitCode(1)) {
                try await unknown.run()
            }
            // G6: a real name is enabled with no owner check.
            let known = try Packs.Enable.parse(["database.redis"])
            try await known.run()
        }
    }

    @Test func enableBody_missingHomeEmptyUnknownAndSuccess() async throws {
        // Body behind the gate: exercised directly until authenticated
        // service mutation routes land and the gate opens.
        try withCLIProcess(environment: [:]) {
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["core.git"], enabling: true, by: .notAsked)
            }
        }
        let isolated = try isolatedHome()
        try withCLIProcess(home: isolated) {
            #expect(throws: (any Error).self) {
                try applyPackMutation(ids: [], enabling: true, by: .notAsked)
            }
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["not-a-pack"], enabling: true, by: .notAsked)
            }
            try applyPackMutation(ids: ["core.git"], enabling: true, by: .notAsked)
            try applyPackMutation(ids: ["core"], enabling: true, by: .notAsked)
        }
    }

    @Test func disable_requiresOwnerAuthorization() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            let disable = try Packs.Disable.parse(["core.git"])
            await #expect(throws: ExitCode(EX_NOPERM)) {
                try await disable.run()
            }
        }
    }

    @Test func disableBody_succeedsAndUnwritableConfig() async throws {
        let home = try isolatedHome()
        try withCLIProcess(home: home) {
            try applyPackMutation(ids: ["core.git"], enabling: false, by: .testOwner)
        }
        try replacePathWithDirectory(PacksConfigStore.configURL(home: home))
        try withCLIProcess(home: home) {
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["core.filesystem"], enabling: false, by: .testOwner)
            }
        }
        let isolated = try isolatedHome()
        try withCLIProcess(home: isolated) {
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["not-a-pack"], enabling: false, by: .testOwner)
            }
        }
    }

    @Test func anUnwritableConfigSaysSo() throws {
        let home = try isolatedHome()
        // The config folder's own place is taken by a file.
        let folder = PacksConfigStore.configURL(home: home).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: folder)
        let output = CLIOutputCapture()
        try withCLIProcess(home: home, output: output) {
            #expect(throws: ExitCode(1)) { try failPackMutation(.configUnwritable, home: home) }
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["database.redis"], enabling: true, by: .notAsked)
            }
        }
        #expect(output.stderr.contains("config.toml could not be written; nothing changed."))
        #expect(output.stdout.isEmpty)
    }

    @Test func disableBody_unreadableConfigFailsWithoutOverwriting() async throws {
        let home = try isolatedHome()
        let url = PacksConfigStore.configURL(home: home)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bytes = Data([0xFF, 0xFE, 0x5B, 0x70])
        try bytes.write(to: url)
        try withCLIProcess(home: home) {
            #expect(throws: ExitCode(1)) {
                try applyPackMutation(ids: ["core.git"], enabling: false, by: .testOwner)
            }
        }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func info_missingHomeUnknownAndPrettyRobot() async throws {
        try await withCLIProcess(environment: [:]) {
            let home = try Packs.Info.parse(["core.git"])
            await #expect(throws: ExitCode(1)) {
                try await home.run()
            }
        }
        let isolated = try isolatedHome()
        try await withCLIProcess(home: isolated) {
            let invalid = try Packs.Info.parse(["NOT VALID"])
            await #expect(throws: ExitCode(1)) {
                try await invalid.run()
            }
            let missing = try Packs.Info.parse(["zzz.missing"])
            await #expect(throws: ExitCode(1)) {
                try await missing.run()
            }
            let pretty = try Packs.Info.parse(["core.git"])
            try await pretty.run()
            let robot = try Packs.Info.parse(["--robot", "core.git"])
            try await robot.run()
        }
    }

    @Test func info_escapesUnknownPackID() async throws {
        let home = try isolatedHome()
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let id = "x\u{1B}[2J\u{1B}[H" + sentence + "\u{2028}" + sentence + "\u{2029}" + sentence + "\u{202E}" + sentence
        var threw = false
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            let info = try Packs.Info.parse([id])
            do {
                try await info.run()
            } catch is ExitCode {
                threw = true
            }
        }
        #expect(threw)
        let line = capture.stderr.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .first { $0.contains("unknown pack id: x") } ?? ""
        #expect(line.hasPrefix("unknown pack id: "))
        #expect(line.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(line.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(line.unicodeScalars.contains { $0.value == 0x2029 } == false)
        #expect(line.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(line.contains("\\u001b[2J"))
        #expect(line.contains("\\u2028"))
        #expect(line.contains("\\u2029"))
        #expect(line.contains("\\u202e"))
        let split = line.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
        #expect(split.contains(sentence) == false)
    }

    @Test func prettyFormat_prettyAppearance() {
        let model = packsViewModel(
            enabled: [.coreGit],
            catalog: [(.coreGit, "git")]
        )
        let text = PacksListFormat.pretty(model, appearance: .pretty(colorOffPalette))
        #expect(text.contains("core.git"))
        let grouped = groupedPacksViewModel(
            rows: [
                GroupedPackRow(
                    id: .coreGit,
                    name: "Core Git",
                    category: "core",
                    description: "git",
                    isEnabled: true,
                    safePatternCount: 0,
                    destructivePatternCount: 1
                ),
            ],
            enabledCount: 1,
            totalCount: 1
        )
        let groupedText = PacksListFormat.prettyGrouped(
            grouped,
            appearance: .pretty(colorOffPalette),
            verbose: false
        )
        #expect(groupedText.contains("core.git"))
        let robotPretty = PacksListFormat.pretty(model, appearance: .robot)
        #expect(robotPretty.contains("core.git"))
        let robotGrouped = PacksListFormat.prettyGrouped(
            grouped,
            appearance: .robot,
            verbose: true,
            expand: true,
            maxPatterns: 1
        )
        #expect(robotGrouped.contains("core.git"))
    }
}

