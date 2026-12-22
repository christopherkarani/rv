import Foundation
import RVDomain
import RVHistory
import RVPolicy
import Testing
@testable import RVService

/// Chris, 22 Dec 2026 ("Run it and log it"): on the host's lean stop list a
/// command whose package scripts rv cannot see
/// (`indeterminate(.packageScriptUnresolved)`) runs, logged as a lean
/// would-stop. Any other part on the list, and a script rv reads that hits
/// a pack rule, still stop; `guard.stops: full` keeps the stop.
@Suite("Lean: package scripts rv cannot see", .timeLimit(.minutes(4)))
struct LeanPackageScriptTests {
    /// Earlier work, then a manifest the command may create, then an
    /// install that reads it: rv cannot tell which scripts run.
    static let unresolved =
        "cd proj && mkdir -p src && { [ -f package.json ] || npm init -y >/dev/null; } && npm install left-pad"

    private static func decide(
        _ command: String, stops: StopList, place: LeanStopsTests.Place, cwd: URL
    ) async throws -> (result: EvaluationResult, call: DecisionCall) {
        let home = place.lean
        let folder = try #require(WorkingDirectory(validating: cwd.path))
        let inputs = EvaluationInputs(
            guardMode: .enforce, judge: JudgeSelection(engine: .ft, bundle: nil, shadow: false),
            store: .gather(home: home, cwd: folder), stops: stops)
        let call = DecisionCall()
        let result = await DecisionCall.$current.withValue(call) {
            await GatedEvaluate().gated(
                .apply, GatedEvaluate.makeRequest(command: ShellCommand(rawValue: command), home: home),
                cwd: folder, home: home, grants: EphemeralAllowOnceTable(), now: LeanStopsTests.now,
                allowlist: { .empty }, host: .hook(.claude), tool: .bash, inputs: inputs)
        }
        return (result, call)
    }

    /// An empty `proj` folder in the place's repository.
    private static func project(_ place: LeanStopsTests.Place, scripts: [String: String]? = nil) throws -> URL {
        let proj = place.repo.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        if let scripts {
            let manifest = try JSONSerialization.data(withJSONObject: ["name": "demo", "scripts": scripts])
            try manifest.write(to: proj.appendingPathComponent("package.json"))
        }
        return proj
    }

    @Test("lean: an install after `npm init` runs, logged as a lean would-stop")
    func unresolvedRunsAndIsLogged() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        _ = try Self.project(place)
        let decided = try await Self.decide(Self.unresolved, stops: .lean, place: place, cwd: place.repo)
        #expect(decided.result.decision == .allow, "\(decided.result.decision)")
        let wouldBe = try #require(decided.call.wouldBe, "no would-be logged")
        #expect(wouldBe.rule == "rv.indeterminate:packageScriptUnresolved")
        #expect(wouldBe.verdict != .allowed)
        #expect(wouldBe.isLeanCut)
    }

    /// With no earlier work and no manifest named, the gate leaves the
    /// install to the judge (`needsJudge`), not unresolved: it runs.
    @Test("lean: a plain `npm init` then install runs")
    func plainInitRuns() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        _ = try Self.project(place)
        let command = "cd proj && npm init -y >/dev/null && npm install left-pad"
        let decided = try await Self.decide(command, stops: .lean, place: place, cwd: place.repo)
        #expect(decided.result.decision == .allow, "\(decided.result.decision)")
    }

    @Test("full: an install after `npm init` still stops, as rv cannot see its scripts")
    func fullStillStops() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        _ = try Self.project(place)
        let decided = try await Self.decide(Self.unresolved, stops: .full, place: place, cwd: place.repo)
        #expect(decided.result.decision == .indeterminate(.packageScriptUnresolved), "\(decided.result.decision)")
    }

    /// Was a lean stop in `RealShapesRound3Tests.stillStops`: a global
    /// install of a local folder runs that folder's scripts, which rv does
    /// not read. Flipped by Chris's pick; `full` still stops it.
    @Test("a global install of a local folder: runs under lean, logged; stops under full")
    func globalLocalInstall() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let command = "npm install -g ./evil"
        let lean = try await Self.decide(command, stops: .lean, place: place, cwd: place.repo)
        #expect(lean.result.decision == .allow, "\(lean.result.decision)")
        #expect(lean.call.wouldBe?.rule == "rv.indeterminate:packageScriptUnresolved")
        #expect(lean.call.wouldBe?.isLeanCut == true)
        let full = try await Self.decide(command, stops: .full, place: place, cwd: place.repo)
        #expect(full.result.decision == .indeterminate(.packageScriptUnresolved), "\(full.result.decision)")
    }

    @Test("lean: a part on the list beside unseen package scripts still stops", arguments: [
        "npm init -y && npm install x && rm -rf ~",
        unresolved + " && rm -rf ~",
        unresolved + " && git reset --hard",
        "npm init -y && npm install x && git reset --hard",
        "npm init -y && npm install x; cat .env",
    ])
    func partOnTheListStops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        _ = try Self.project(place)
        let decided = try await Self.decide(command, stops: .lean, place: place, cwd: place.repo)
        #expect(decided.result.decision != .allow, "\(command) must stop under lean")
    }

    @Test("lean: a package script rv reads that hits a pack rule still stops", arguments: [
        "rm -rf ~", "git reset --hard",
    ])
    func readableScriptStops(body: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let proj = try Self.project(place, scripts: ["postinstall": body])
        for stops in [StopList.lean, .full] {
            let decided = try await Self.decide("npm install", stops: stops, place: place, cwd: proj)
            guard case .deny = decided.result.decision else {
                Issue.record("\(body) under \(stops) must stop, got \(decided.result.decision)")
                continue
            }
        }
    }
}
