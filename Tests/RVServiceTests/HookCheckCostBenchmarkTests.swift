import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVService
import Synchronization

/// Per-call cost of the hook check's policy and screen phases
/// (`decideAgent`: evaluate with semantics, then posture) on realistic
/// 150-350 character agent commands. Off by default; `RV_BENCH=1` runs it
/// and prints microseconds per call and per command byte.
@Suite("Hook check cost benchmark", .enabled(if: ProcessInfo.processInfo.environment["RV_BENCH"] == "1"))
struct HookCheckCostBenchmarkTests {
    static let commands: [String] = [
        "cd /tmp/work/rv && git status && git fetch origin && git merge origin/main && git log --oneline -5 && git diff --stat HEAD~1 && swift build --build-path .build-linux 2>&1 | tail -20",
        "for n in 722 723 726 731 740; do gh pr view $n --json title,state,mergeable,headRefName --jq '.title + \" \" + .state'; done; gh pr list --state open --limit 20 --json number,title",
        "swift test --skip-build --build-path .build-linux --filter RVEngineTests 2>&1 | grep -E 'passed|failed|error:' | tail -20 && swift test --skip-build --filter RVCorpusTests 2>&1 | tail -5",
        "find Sources -name '*.swift' -newer Package.swift | xargs grep -l 'evaluateWithSemantics' | sort | uniq -c | sort -rn | head -20 && wc -l Sources/RVEngine/*.swift | tail -1",
        "cat build.log | grep -v warning | awk -F: '{print $1}' | sort | uniq -c | sort -rn | head -30 && jq -r '.cases[] | select(.expected == \"deny\") | .command' Tests/RVEngineTests/Fixtures/corpus/day-one.json | head",
        "curl -s https://api.github.com/repos/apple/swift/releases?per_page=5 | jq -r '.[] | .tag_name + \" \" + .published_at' && npm view typescript versions --json | jq '.[-5:]' && node --version",
        "git add -A && git commit -m 'engine: parse the command once per evaluation and pass the tokens down to every guard' && git push origin HEAD:claude/uptime-b && gh pr create --fill --draft",
        "docker ps --format '{{.ID}} {{.Image}} {{.Status}}' | grep -v Exited; docker logs --tail 50 web-1 2>&1 | grep -iE 'error|warn' | sed 's/^/  /' ; docker compose -f deploy/compose.yml config --services",
        "python3 -c 'import json,sys; d=json.load(open(\"package.json\")); print(d[\"version\"])' && ls -la dist/ && du -sh node_modules 2>/dev/null; rg -n 'TODO|FIXME' src --type ts | wc -l",
        "kubectl get pods -n staging -o wide | grep -v Running; kubectl describe deploy api -n staging | sed -n '1,40p' && kubectl logs deploy/api -n staging --since=10m | tail -50",
    ]

    @Test func decideAgentCostPerCall() throws {
        let home = try guardHome(mode: "enforce")
        defer { remove(home) }
        let repo = URL(fileURLWithPath: home.rawValue).appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let cwd = try #require(WorkingDirectory(validating: repo.path))
        let inputs = EvaluationInputs.gather(home: home, cwd: cwd, environment: [:])
        let gate = GatedEvaluate()
        let now = Date()
        let rounds = Int(ProcessInfo.processInfo.environment["RV_BENCH_ROUNDS"] ?? "") ?? 20
        // Cold: no recent identical call (`EvaluationMemoCache` emptied first).
        // Warm: the same command again, as an agent's repeated call.
        for warm in [false, true] {
            var totalBytes = 0
            var totalNanos: Int64 = 0
            for command in Self.commands {
                let request = EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs)
                _ = gate.decideAgent(request, cwd: cwd, home: home, now: now, inputs: inputs)
                var nanos: Int64 = 0
                for _ in 0..<rounds {
                    if warm == false { EvaluationMemoCache.shared.withLock { $0.removeAll() } }
                    let clock = ContinuousClock()
                    let start = clock.now
                    _ = gate.decideAgent(request, cwd: cwd, home: home, now: now, inputs: inputs)
                    let elapsed = clock.now - start
                    nanos += elapsed.components.seconds * 1_000_000_000 + elapsed.components.attoseconds / 1_000_000_000
                }
                let perCall = Double(nanos) / Double(rounds) / 1000
                print(String(
                    format: "bench %@ %4d bytes %9.1f us/call  %@", (warm ? "warm" : "cold") as NSString, command.utf8.count, perCall,
                    String(command.prefix(48)) as NSString))
                totalBytes += command.utf8.count * rounds
                totalNanos += nanos
            }
            let calls = Self.commands.count * rounds
            print(String(
                format: "bench %@ total: %.1f us/call, %.3f us/byte over %d calls", (warm ? "warm" : "cold") as NSString,
                Double(totalNanos) / Double(calls) / 1000, Double(totalNanos) / Double(totalBytes) / 1000, calls))
        }
    }
}

/// Verdict snapshot over every corpus command through the hook check
/// (`decideAgent`, enforce and observe homes) for before/after equivalence
/// of an optimization: `RV_GOLDEN_OUT=<file>` writes it, `RV_GOLDEN_IN=<file>`
/// compares against it. Off unless one is set.
@Suite("Hook check verdict snapshot", .enabled(if: ProcessInfo.processInfo.environment["RV_GOLDEN_OUT"] != nil
    || ProcessInfo.processInfo.environment["RV_GOLDEN_IN"] != nil))
struct HookCheckVerdictSnapshotTests {
    @Test func snapshot() throws {
        let env = ProcessInfo.processInfo.environment
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RVEngineTests/Fixtures/corpus")
        var commands = HookCheckCostBenchmarkTests.commands
        for name in try FileManager.default.contentsOfDirectory(atPath: fixtures.path).sorted() where name.hasSuffix(".json") {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent(name)))
            let cases = (object as? [String: Any])?["cases"] as? [[String: Any]] ?? []
            commands += cases.compactMap { $0["command"] as? String }
        }
        var lines: [String] = []
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for mode in ["enforce", "observe"] {
            let home = try guardHome(mode: mode)
            defer { remove(home) }
            let repo = URL(fileURLWithPath: home.rawValue).appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            let cwd = try #require(WorkingDirectory(validating: repo.path))
            let inputs = EvaluationInputs.gather(home: home, cwd: cwd, environment: [:])
            let gate = GatedEvaluate()
            for command in commands {
                let request = EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs)
                let decided = gate.decideAgent(request, cwd: cwd, home: home, now: now, inputs: inputs)
                let text = "\(mode)\t\(command)\t\(decided.result)\t\(decided.effects.count)"
                lines.append(text.replacingOccurrences(of: home.rawValue, with: "$HOME")
                    .replacingOccurrences(of: "\n", with: "\\n"))
            }
        }
        if let out = env["RV_GOLDEN_OUT"] {
            try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
        if let input = env["RV_GOLDEN_IN"] {
            let expected = try String(contentsOfFile: input, encoding: .utf8).components(separatedBy: "\n")
            #expect(expected.count == lines.count)
            var mismatches = 0
            for (a, b) in zip(expected, lines) where a != b {
                mismatches += 1
                if mismatches <= 10 { Issue.record("verdict changed:\nwas: \(a)\nnow: \(b)") }
            }
            #expect(mismatches == 0)
        }
    }
}
