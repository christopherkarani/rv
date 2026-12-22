import ArgumentParser
import Foundation
import RVDomain
import RVIPC
import RVPacks
import RVPolicy
import RVService
import RVTheme
import Testing
@testable import RVCLI

/// `rv packs` at a terminal: the state and the frame, apart from the
/// terminal (mockup https://claude.ai/artifact/FT3RpTFMGdnJgQCyQoQitz).
@Suite("rv packs list")
struct PacksBrowserTests {
    static func browser(on: [String] = [], path: Set<String> = [], observing: Bool = false) throws -> PacksBrowser {
        let home = try isolatedHome()
        if on.isEmpty == false { _ = try PacksFacade.enableTightening(home: home, ids: on) }
        return PacksBrowser(
            ink: Ink(colorOffPalette), list: try PackToolList.load(home: home, onPath: path.contains),
            observing: observing, rule: PacksText.rule(for:))
    }

    private func press(_ keys: [PacksBrowser.Key], _ browser: PacksBrowser, _ state: inout PacksBrowser.State) -> PacksBrowser.Outcome? {
        for key in keys { if let outcome = browser.apply(key, to: &state) { return outcome } }
        return nil
    }

    @Test func opensOnThisMacsTools_withTheFirstOnesStops() throws {
        let browser = try Self.browser(on: ["database.redis"], path: ["docker", "psql"])
        let frame = browser.render(.init(), columns: 90, rows: 30)
        #expect(frame[0] == "◆ rv packs · 4 of 71 on")
        #expect(frame[2] == "› ▏a tool, or a command you're worried about")
        #expect(frame[4] == "    On this Mac, off")
        #expect(frame[5].hasPrefix("❯ ○ Docker"))
        #expect(frame[5].hasSuffix("2 packs"))
        #expect(frame.contains("Docker  off · on this Mac · stops agents deleting volumes and their data"))
        #expect(frame.contains("  ✕ docker compose down -v"))
        #expect(frame.contains("  ✓ still runs  docker build ., docker ps, docker compose up"))
        #expect(frame.last == "↵ turn on   tab mark several   ↑↓ move   esc leave")
    }

    /// Typing, moving and no match all draw the same number of lines, none
    /// wider than the terminal: the frame is erased by counting them.
    @Test func everyFrameIsTheSameHeight_andFits() throws {
        let browser = try Self.browser(on: ["cloud.aws"], path: ["docker"], observing: true)
        for (columns, rows) in [(80, 24), (120, 50), (60, 19), (200, 24)] {
            var heights: Set<Int> = []
            for typed in ["", "aws", "drop table", "vercel", String(repeating: "x y ", count: 90), "force push main"] {
                var state = PacksBrowser.State(typed: typed)
                for _ in 0..<80 {
                    let frame = browser.render(state, columns: columns, rows: rows)
                    heights.insert(frame.count)
                    #expect(frame.count < rows, "\(columns)x\(rows)")
                    #expect(frame.allSatisfy { $0.count < columns }, "\(typed) at \(columns): \(frame.max { $0.count < $1.count } ?? "")")
                    _ = browser.apply(.down, to: &state)
                }
            }
            #expect(heights.count == 1, "\(columns)x\(rows): \(heights)")
        }
    }

    @Test func movingKeepsTheSelectionInView() throws {
        let browser = try Self.browser()
        var state = PacksBrowser.State()
        for _ in 0..<71 {
            #expect(browser.render(state, columns: 80, rows: 24).filter { $0.hasPrefix("❯") }.count == 1)
            _ = browser.apply(.down, to: &state)
        }
        #expect(state.selected == 70)
    }

    @Test func enterTurnsOnThisOne_orEveryMarkedOne() throws {
        let browser = try Self.browser()
        var state = PacksBrowser.State()
        guard case .turnOn(let one)? = press([.text("aws"), .enter], browser, &state) else {
            Issue.record("Enter turned nothing on")
            return
        }
        #expect(one.map(\.name) == ["AWS"])
        #expect(one[0].packIDs.count == 9)

        state = .init()
        // Marks stay while the search changes.
        guard case .turnOn(let several)? = press(
            [.text("docker"), .tab, .clear, .text("github"), .tab, .escape, .enter], browser, &state)
        else {
            Issue.record("Enter turned nothing on")
            return
        }
        #expect(several.map(\.name) == ["Docker", "GitHub"])
    }

    /// The list only adds protection: Enter on a tool that is on opens its
    /// page, and Tab never marks it.
    @Test func aToolThatIsOnIsNeverChangedHere() throws {
        let browser = try Self.browser()
        var state = PacksBrowser.State(typed: "git")
        #expect(browser.apply(.tab, to: &state) == nil)
        #expect(state.marked.isEmpty)
        guard case .open(let tool)? = browser.apply(.enter, to: &state) else {
            Issue.record("Enter on Git did not open its page")
            return
        }
        #expect(tool.name == "Git")
    }

    @Test func escapeClearsTheSearch_thenLeaves() throws {
        let browser = try Self.browser()
        var state = PacksBrowser.State(typed: "aws")
        #expect(browser.apply(.escape, to: &state) == nil)
        #expect(state.typed.isEmpty)
        #expect(browser.apply(.escape, to: &state) == .left)
    }

    /// No pack: a rule only when rv can save that sentence, never a
    /// suggestion rv then refuses.
    @Test func noPack_offersOnlyWhatWorks() throws {
        let browser = try Self.browser()
        var state = PacksBrowser.State(typed: "vercel remove")
        let frame = browser.render(state, columns: 80, rows: 24)
        #expect(frame.contains("rv has no vercel pack."))
        #expect(frame.contains("  rv packs new vercel"))
        #expect(frame.last == "esc clear")
        #expect(browser.apply(.enter, to: &state) == nil)
    }

    @Test func watching_neverReadsAsStopping() throws {
        let browser = try Self.browser(observing: true)
        let frame = browser.render(.init(typed: "git"), columns: 90, rows: 30)
        #expect(frame[0] == "◆ rv packs · 3 of 71 on · watching, nothing stops")
        #expect(frame.contains { $0.hasPrefix("❯ ◐ Git") })
        #expect(frame.contains { $0.hasPrefix("Git  on, only watching") })
    }

    @Test func partOfATool_offersTheRest() throws {
        let browser = try Self.browser(on: ["cloud.aws"])
        let frame = browser.render(.init(typed: "aws"), columns: 90, rows: 30)
        #expect(frame.contains { $0.hasPrefix("❯ ◐ AWS") && $0.hasSuffix("1 of 9 on") })
        #expect(frame.last?.hasPrefix("↵ turn on the rest") == true)
    }

    @Test func keys_readArrowsPastesAndControl() {
        #expect(PacksBrowser.keys([27, 91, 66]) == [.down])
        #expect(PacksBrowser.keys([27, 91, 66, 27, 91, 66]) == [.down, .down])
        #expect(PacksBrowser.keys([27]) == [.escape])
        #expect(PacksBrowser.keys([9]) == [.tab])
        #expect(PacksBrowser.keys([3]) == [.quit])
        // A pasted command, its newline too, is text: never an Enter.
        #expect(PacksBrowser.keys(Array("aws s3 rb\n".utf8)) == [.text("aws s3 rb ")])
        #expect(PacksBrowser.keys(Array("é".utf8)) == [.text("é")])
        #expect(PacksBrowser.keys([27, 91, 49, 59, 53, 67]) == [.other])
        #expect(PacksBrowser.keys([27, 91, 72, 27, 91, 65]) == [.other, .up])
        #expect(PacksBrowser.keys([27, 27]) == [.other])
    }
}

/// `rv packs` off a terminal, and turning on whole tools.
@Suite("rv packs, plain")
struct PacksPlainListTests {
    private func run(_ arguments: [String], home: HomeDirectory) async throws -> String {
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await Packs.List.parse(arguments).run()
        }
        return capture.stdout
    }

    @Test func list_isOneLineATool_withWordsForOnAndOff() async throws {
        let out = try await run([], home: isolatedHome())
        let lines = out.split(separator: "\n")
        #expect(lines[0] == "◆ rv packs · 3 of 71 on")
        #expect(lines.contains { $0.hasPrefix("  files ") && $0.contains(" on ") })
        #expect(lines.contains { $0.hasPrefix("  docker ") && $0.contains(" off ") })
        #expect(out.contains("containers.") == false)
    }

    @Test func oneTool_showsEveryStop() async throws {
        let out = try await run(["docker"], home: isolatedHome())
        #expect(out.hasPrefix("docker  off  deleting volumes and their data\n\n  stops   docker compose down -v\n"))
        #expect(out.contains("\n  runs    docker build .\n"))
        #expect(out.hasSuffix("> Turn it on: rv protect docker\n> As data: rv packs docker --json\n"))
    }

    @Test func searchFlagAndWordsAreTheSame() async throws {
        let home = try isolatedHome()
        #expect(try await run(["--search", "drop table"], home: home) == run(["drop", "table"], home: home))
        #expect(try await run(["vercel"], home: home) == "✕ rv has no pack for vercel\n\n  Start one of your own:\n    rv packs new vercel\n")
    }

    @Test func json_isTheSameDocument_ofWhatWasFound() async throws {
        let home = try isolatedHome()
        struct Row: Decodable { var id: String }
        struct Document: Decodable { var packs: [Row] }
        func ids(_ arguments: [String]) async throws -> [String] {
            try JSONDecoder().decode(Document.self, from: Data(try await run(arguments, home: home).utf8)).packs.map(\.id)
        }
        #expect(try await ids(["--json"]).count == 89)
        #expect(try await ids(["docker", "--json"]) == ["containers.compose", "containers.docker"])
    }

    /// rvd stands in: each command is stopped by the pack it comes from.
    private static func eachPacksOwn(_ packs: [PackID]) throws -> @Sendable (String) -> ProtectProbeAnswer {
        var owner: [String: PackID] = [:]
        for document in try PackRegistry.loadAllDocuments() where packs.contains(document.id) {
            for stop in PackStops.of(document) where owner[stop.command] == nil { owner[stop.command] = document.id }
        }
        let owners = owner
        return { command in owners[command].map { .stopped(rule: RuleID(pack: $0, pattern: "t")) } ?? .runs }
    }

    /// A stop by another pack is said, never counted as this pack's proof:
    /// with PostgreSQL on, its rule stops SQLite's first test command.
    @Test func protect_aNeighborsStopIsNotProof_andTheNextCommandIs() async throws {
        func sqlite(_ probe: @escaping @Sendable (String) -> ProtectProbeAnswer) async throws -> String {
            let capture = CLIOutputCapture()
            try await withCLIProcess(home: try isolatedHome(), protectProbe: probe, output: capture) {
                try await Protect.parse(["sqlite"]).run()
            }
            return capture.stdout
        }
        let postgres = RuleID(pack: .init(rawValue: "database.postgresql"), pattern: "t")
        let own = RuleID(pack: .init(rawValue: "database.sqlite"), pattern: "t")
        let proven = try await sqlite { $0.contains("<") ? .stopped(rule: own) : .stopped(rule: postgres) }
        #expect(proven.contains("✓ Stopped a test sqlite3 db.sqlite < wipe.sql before it ran"), "\(proven)")
        let hidden = try await sqlite { _ in .stopped(rule: postgres) }
        #expect(hidden.contains("◐ Another pack stops sqlite3 app.db \"DROP TABLE users\" first, so SQLite isn't tested by itself"), "\(hidden)")
        #expect(hidden.contains("is protected") == false)
    }

    /// `rv protect aws` turns on and proves all nine; off takes all nine.
    @Test func protectTurnsOnAndOffTheWholeTool() async throws {
        let home = try isolatedHome()
        let packs = PackFamilies.packs(of: PackID(rawValue: "cloud.aws"))
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: try Self.eachPacksOwn(packs), output: capture) {
            try await Protect.parse(["aws"]).run()
        }
        #expect(capture.stdout.contains("✓ Stopped 9 test commands, one from each pack"), "\(capture.stdout)")
        #expect(Set(try PacksFacade.effectiveIDs(home: home)).isSuperset(of: packs))
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated
        ) { try await Protect.parse(["aws", "off"]).run() }
        #expect(Set(try PacksFacade.effectiveIDs(home: home)).isDisjoint(with: packs))
    }

    /// Fail closed: one pack of the tool not stopping is never ✓.
    @Test func protect_oneOfAToolsPacksLetsItsTestThrough_isAStop() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: { command in
            command.hasPrefix("docker compose") ? .runs : .stopped(rule: RuleID(pack: .init(rawValue: "containers.docker"), pattern: "t"))
        }, output: capture) {
            let command = try Protect.parse(["docker"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(capture.stdout.contains("✕ rvd let a test docker compose down -v through"))
        #expect(capture.stdout.contains("is protected") == false)
    }

    @Test func severalAtOnce_eachProven_andAFailureIsAnExit() async throws {
        let home = try isolatedHome()
        let list = try PackToolList.load(home: home, onPath: { _ in false })
        let targets = ["docker", "redis"].compactMap(list.named).map(PacksListRun.target)
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: try Self.eachPacksOwn(targets.flatMap(\.packIDs)), output: capture) {
            try ProtectFlow.turnOn(targets, screen: ProtectScreen(ctx: .current(command: "packs", json: false, robot: false, plain: true, noColor: true)))
        }
        let out = ProtectCommandTests.untimed(capture.stdout)
        #expect(out.contains("✓ Docker  stopped a test docker"), "\(out)")
        #expect(out.contains("✓ Redis   stopped a test redis-cli FLUSHALL"))
        #expect(out.hasSuffix("  On for every agent, from their next command.\n\n> See what they stop: rv protect\n"))

        let failing = CLIOutputCapture()
        try await withCLIProcess(home: try isolatedHome(), protectProbe: { _ in .runs }, output: failing) {
            #expect(throws: ExitCode(1)) {
                try ProtectFlow.turnOn(targets, screen: ProtectScreen(ctx: .current(command: "packs", json: false, robot: false, plain: true, noColor: true)))
            }
        }
        #expect(failing.stdout.contains("✓ Docker") == false)
    }
}
