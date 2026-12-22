import Foundation
import RVDomain
import RVEngine
import RVPacks
import RVPolicy
import Testing
@testable import RVService

/// `rv packs`'s tools and search (approved 22 Dec 2026).
@Suite("rv packs tools")
struct PackToolListTests {
    private static func list(on ids: [String] = [], path: Set<String> = []) throws -> PackToolList {
        let home = try temporaryHome()
        if ids.isEmpty == false { _ = try PacksFacade.enableTightening(home: home, ids: ids) }
        return try PackToolList.load(home: home, onPath: path.contains)
    }

    private static func temporaryHome() throws -> HomeDirectory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-pack-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try #require(HomeDirectory(validating: url.resolvingSymlinksInPath().path))
    }

    private static func found(_ typed: String, in list: PackToolList) -> [String] {
        list.search(typed).flatMap(\.hits).map(\.tool.name)
    }

    @Test func everyPackIsInExactlyOneTool() throws {
        let list = try Self.list()
        let packs = list.tools.flatMap(\.packIDs)
        #expect(Set(packs) == Set(try PackRegistry.loadIndex().packIDs))
        #expect(packs.count == Set(packs).count)
        #expect(list.tools.count == 71)
        #expect(list.onCount == 3)
    }

    /// A tool's typed name turns on the whole tool, and only that tool.
    @Test func typedNamesResolveToTheirTool() throws {
        let tools = try ProtectTools.bundled()
        for tool in try Self.list().tools {
            guard case .found(let target) = tools.resolve(tool.typed) else {
                Issue.record("\(tool.typed) names nothing")
                continue
            }
            #expect(target.packIDs == tool.packIDs, "\(tool.typed)")
            #expect(tool.typed.contains(" ") == false, "\(tool.typed)")
            #expect(PackListText.stops[tool.id.rawValue] != nil, "\(tool.id.rawValue) has no line")
        }
        for (table, name) in [(PackListText.stops, "stops"), (PackListText.words, "words")] {
            let ids = Set(try Self.list().tools.map(\.id.rawValue))
            #expect(Set(table.keys).subtracting(ids).isEmpty, "\(name) names a pack that leads no tool")
        }
    }

    @Test func aPackIDIsThatPackAlone() throws {
        guard case .found(let one) = try ProtectTools.bundled().resolve("cloud.aws") else {
            Issue.record("cloud.aws names nothing")
            return
        }
        #expect(one.packIDs.map(\.rawValue) == ["cloud.aws"])
    }

    @Test func search_findsWhatAPersonWouldType() throws {
        let list = try Self.list()
        #expect(Self.found("tf", in: list) == ["Terraform"])
        #expect(Self.found("aws", in: list) == ["AWS"])
        #expect(Self.found("s3", in: list) == ["AWS"])
        #expect(Self.found("K8S", in: list) == ["Kubernetes"])
        #expect(Self.found("dokcer", in: list) == ["Docker"])
        #expect(list.search("dokcer").first?.title == PackToolList.guessTitle)
        #expect(Set(Self.found("database", in: list)) == [
            "MongoDB", "MySQL", "PostgreSQL", "Redis", "Snowflake", "SQLite", "Supabase",
        ])
        #expect(Set(Self.found("drop table", in: list)).isSuperset(of: ["PostgreSQL", "MySQL", "SQLite"]))
        #expect(Set(Self.found("delete bucket", in: list)).isSuperset(of: ["AWS", "Google Cloud", "Cloudflare"]))
        #expect(Self.found("aws s3 rb s3://shop-1", in: list) == ["AWS"])
        #expect(Self.found("docker volume rm shop_db", in: list) == ["Docker"])
        #expect(Self.found("vercel remove", in: list).isEmpty)
        #expect(Self.found("  ", in: list).count == 71)
    }

    @Test func search_saysWhichCommandMatched() throws {
        let hit = try #require(try Self.list().search("drop table").flatMap(\.hits).first { $0.tool.name == "MySQL" })
        #expect(hit.command == "mysql -e \"DROP TABLE users\"")
        #expect(try Self.list().search("mysql").first?.hits.first?.command == nil)
    }

    @Test func sections_openWithThisMac_thenOn_thenKinds() throws {
        let list = try Self.list(on: ["database.redis"], path: ["docker", "psql", "redis-cli"])
        let sections = list.sections()
        #expect(sections[0].title == "On this Mac, off")
        #expect(sections[0].hits.map(\.tool.name) == ["Docker", "PostgreSQL"])
        #expect(sections[1].title == "On")
        #expect(sections[1].hits.map(\.tool.name) == ["Files", "Git", "Disks", "Redis"])
        #expect(sections.flatMap(\.hits).count == 71)
    }

    @Test func partOfAToolIsSaid_andListedAsMissing() throws {
        let list = try Self.list(on: ["cloud.aws"])
        let aws = try #require(list.named("aws"))
        #expect(aws.state == .part(on: 1, of: 9))
        #expect(list.sections()[0].hits.map(\.tool.name) == ["AWS"])
        #expect(try Self.list(on: aws.packIDs.map(\.rawValue)).named("aws")?.state == .on)
    }

    /// The list never promises a stop that only logs: every command it
    /// shows is stopped by the host's own ruling with the tool's packs on,
    /// and every "still runs" command runs.
    @Test func everyStopShownStops_andEverydayCommandsRun() throws {
        let documents = try PackRegistry.loadAllDocuments()
        let engine = ICUPatternEngine()
        let home = try Self.temporaryHome()
        let cwd = WorkingDirectory(validating: home.rawValue)
        for tool in try Self.list().tools {
            let ids = dayOnePackIDs + tool.packIDs.filter { dayOnePackIDs.contains($0) == false }
            let packs = documents.filter { ids.contains($0.id) }.map(\.snapshot)
            let compiled = try CompiledPacks<ICUCompiledPattern>.compile(packs: packs, using: engine)
            func stops(_ command: String) -> Bool {
                func read(_ command: ShellCommand) -> EvaluationResult {
                    evaluateWithSemantics(
                        EvaluationRequest(command: command, enabledPacks: ids), packs: packs, engine: engine,
                        compiled: compiled)
                }
                let command = ShellCommand(rawValue: command)
                let reader = HostStopList.Reader(cwd: cwd, home: home, segmentVerdict: read)
                if case .stops = HostStopList.ruling(read(command), command: command, reader: reader) { return true }
                return false
            }
            for stop in try PackStops.of(documents.filter { tool.packIDs.contains($0.id) }) {
                #expect(stops(stop.command), "\(tool.name) lists \(stop.command), which runs")
            }
            for command in PackListText.first[tool.id.rawValue] ?? [] {
                #expect(stops(command), "\(tool.name) opens with \(command), which runs")
            }
            // The packs that start on read the repository too: next test.
            for command in tool.runs where dayOnePackIDs.contains(tool.id) == false {
                #expect(stops(command) == false, "\(tool.name) says \(command) runs, and it stops")
            }
            #expect(tool.stops.isEmpty == false, "\(tool.name) lists no stop")
        }
    }

    /// Files, Git and Disks depend on where the command runs, so their
    /// everyday commands go through rv's whole gate, in a repository.
    @Test func everydayCommandsOfThePacksThatStartOn_runInARepository() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for tool in try Self.list().tools where dayOnePackIDs.contains(tool.id) {
            #expect(tool.runs.isEmpty == false)
            for command in tool.runs {
                let verdict = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
                if case .deny(let deny) = verdict.result.decision {
                    Issue.record("\(tool.name) says \(command) runs, and \(deny.ruleID) stops it")
                }
            }
        }
    }

    /// `rv protect` proves a pack by a stop from its own rule. With every
    /// pack on, each still has one among the commands it tries, so a
    /// neighbor that stops the same command never fails the proof.
    @Test func everyPackHasAStopOfItsOwn_withAllPacksOn() throws {
        let documents = try PackRegistry.loadAllDocuments()
        let engine = ICUPatternEngine()
        let packs = documents.map(\.snapshot)
        let ids = documents.map(\.id)
        let compiled = try CompiledPacks<ICUCompiledPattern>.compile(packs: packs, using: engine)
        for document in documents {
            let own = PackStops.of(document).prefix(12).contains { stop in
                let result = evaluateWithSemantics(
                    EvaluationRequest(command: ShellCommand(rawValue: stop.command), enabledPacks: ids),
                    packs: packs, engine: engine, compiled: compiled)
                if case .deny(let deny) = result.decision { return deny.ruleID.pack == document.id }
                return false
            }
            // SSH's own stops wrap `rm -rf` and `git reset --hard`, which the
            // packs that start on read first: rv says so instead of ✓.
            if document.id.rawValue == "remote.ssh" { continue }
            #expect(own, "\(document.id.rawValue) is always stopped by another pack first")
        }
    }

    /// Why one name is all of a tool: its lead pack alone misses stops.
    @Test func aWholeToolStopsMoreThanItsLeadPack() throws {
        let documents = try PackRegistry.loadAllDocuments()
        for (lead, members) in PackFamilies.members {
            let ids = [lead] + members
            #expect(ids.allSatisfy { id in documents.contains { $0.id.rawValue == id } }, "\(lead)")
            #expect(members.allSatisfy { PackFamilies.lead(of: PackID(rawValue: $0)).rawValue == lead })
        }
    }
}
