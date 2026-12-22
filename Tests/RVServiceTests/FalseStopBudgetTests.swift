import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
@testable import RVService

/// False-stop budget: a replay corpus of benign coding-agent commands runs
/// through the live door (`LiveEvaluateWorld.peek`, the hook's path minus
/// the grant spend) and every command that does not come back `.allow` is a
/// stop the agent sees (HookMapper renders deny and indeterminate alike).
///
/// The stops it makes today are the budget, listed in
/// `Fixtures/false-stop/baseline.tsv`. A change that stops one more corpus
/// command fails here and names it; a change that stops one fewer fails
/// until the baseline drops that row, and a budgeted stop whose verdict
/// changes fails too. The baseline holds exactly `maximumStops` rows per
/// profile and recording refuses more, so the budget only ratchets down.
///
/// Tightening the shell matcher must not raise this. Fix the matcher, not the
/// baseline. Accepting a new stop on purpose is a reviewed decision: raise
/// `maximumStops`, re-record with
/// `RV_FALSE_STOP_RECORD=1 swift test --filter FalseStopBudget` and say why in
/// the PR. The corpus only grows (`minimumCorpusSize`).
///
/// Run: `swift test --filter RVServiceTests.FalseStopBudget`
@Suite("False-stop budget")
struct FalseStopBudgetTests {
    /// Floor for the corpus row count: rows are added, never deleted.
    static let minimumCorpusSize = 649

    @Test func corpusIsWellFormed() throws {
        let corpus = try FalseStopCorpus.load()
        #expect(corpus.count >= Self.minimumCorpusSize, "replay corpus shrank to \(corpus.count) rows")
        var seen = Set<String>()
        let duplicates = corpus.filter { seen.insert($0).inserted == false }
        #expect(duplicates.isEmpty, "duplicate corpus rows: \(duplicates)")
        #expect(corpus.allSatisfy { $0.isEmpty == false }, "empty corpus row")
    }

    @Test(arguments: FalseStopProfile.allCases)
    func stopsStayWithinBudget(_ profile: FalseStopProfile) async throws {
        let corpus = try FalseStopCorpus.load()
        let stops = try await FalseStopReplay.stops(of: corpus, under: profile)
        let rate = Double(stops.count) / Double(corpus.count) * 100
        print("false-stop budget [\(profile.rawValue)]: \(stops.count)/\(corpus.count) stop (\(String(format: "%.1f", rate))%)")

        #expect(
            stops.count <= profile.maximumStops,
            """
            \(stops.count) false stops [\(profile.rawValue)], at most \(profile.maximumStops): fix the matcher. \
            Raising `maximumStops` is a reviewed decision; nothing is recorded above it.
            """
        )
        if FalseStopBaseline.recording {
            guard stops.count <= profile.maximumStops else { return }
            try FalseStopBaseline.record(stops, profile: profile)
            return
        }

        let budget = try FalseStopBaseline.load(profile: profile)
        #expect(
            budget.count == profile.maximumStops,
            "the baseline holds \(budget.count) stops [\(profile.rawValue)]; set `maximumStops` to match")
        let corpusSet = Set(corpus)
        let stale = budget.keys.filter { corpusSet.contains($0) == false }.sorted()
        #expect(stale.isEmpty, "baseline rows not in the corpus [\(profile.rawValue)]:\n\(stale.joined(separator: "\n"))")

        let added = stops.keys.filter { budget[$0] == nil }.sorted()
        #expect(
            added.isEmpty,
            """
            False-stop budget exceeded [\(profile.rawValue)]: \(added.count) benign \
            command(s) now stop that ran before.
            \(added.map { "  \(stops[$0, default: "?"])  <-  \($0.debugDescription)" }.joined(separator: "\n"))
            Fix the matcher. To accept a stop on purpose, re-record with \
            RV_FALSE_STOP_RECORD=1, raise `maximumStops` and justify both in the PR.
            """
        )

        let changed = stops.filter { command, verdict in budget[command].map { $0 != verdict } ?? false }
            .keys.sorted()
        #expect(
            changed.isEmpty,
            """
            \(changed.count) budgeted stop(s) changed verdict [\(profile.rawValue)]; re-record with \
            RV_FALSE_STOP_RECORD=1 and say why in the PR:
            \(changed.map { "  \(budget[$0, default: "?"]) -> \(stops[$0, default: "?"])  <-  \($0.debugDescription)" }.joined(separator: "\n"))
            """
        )

        let freed = budget.keys.filter { stops[$0] == nil }.sorted()
        #expect(
            freed.isEmpty,
            """
            \(freed.count) budgeted stop(s) now allow [\(profile.rawValue)]; lower the \
            budget with RV_FALSE_STOP_RECORD=1 and lower `maximumStops`:
            \(freed.map { "  was \(budget[$0, default: "?"])  <-  \($0.debugDescription)" }.joined(separator: "\n"))
            """
        )
    }
}

/// Owner config the corpus replays under. `lean` is a fresh install;
/// `full` is the longest stop list, where a matcher change shows first.
enum FalseStopProfile: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case lean
    case full

    var testDescription: String { rawValue }

    /// The false-stop budget: how many corpus commands may stop. Lower it
    /// when a fix frees one; never raise it to turn a matcher change green.
    var maximumStops: Int {
        switch self {
        case .lean: 24
        case .full: 32
        }
    }

    var configJSON: String {
        switch self {
        case .lean:
            "{}"
        case .full:
            #"{"guard":{"stops":"full"}}"#
        }
    }
}

enum FalseStopCorpus {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/false-stop", isDirectory: true)

    /// `corpus.txt`: one JSON string per line (so heredocs keep their
    /// newlines); `#` lines and blank lines are section notes.
    static func load() throws -> [String] {
        let text = try String(contentsOf: directory.appendingPathComponent("corpus.txt"), encoding: .utf8)
        return try text.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { $0.hasPrefix("#") == false && $0.allSatisfy(\.isWhitespace) == false }
            .map { try JSONDecoder().decode(String.self, from: Data($0.utf8)) }
    }
}

enum FalseStopReplay {
    /// Command -> one-line verdict, for every corpus command that is not `.allow`.
    static func stops(of corpus: [String], under profile: FalseStopProfile) async throws -> [String: String] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-false-stop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(profile.configJSON.utf8).write(to: config.appendingPathComponent("config.json"))
        let workspace = try FalseStopWorkspace.plant()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let home = try #require(HomeDirectory(validating: root.path))
        let cwd = wd(workspace.path)
        let world = LiveEvaluateWorld(
            home: home,
            store: AllowOnceStore(baseDirectory: try isolatedAllowOnceDirectory()),
            clock: { Date(timeIntervalSince1970: 1_700_000_000) },
            allowlist: { _, _ in .empty }
        )
        var stops: [String: String] = [:]
        for command in corpus {
            let result = await world.peek(command: ShellCommand(rawValue: command), cwd: cwd, host: .hook(.claude))
            switch result.decision {
            case .allow:
                continue
            case .deny(let deny):
                stops[command] = "deny \(deny.ruleID.rawValue)"
            case .indeterminate(let reason):
                stops[command] = "indeterminate \(reason.rawValue)"
            }
        }
        return stops
    }
}

/// `baseline.tsv`: `profile<TAB>verdict<TAB>JSON command`, sorted.
enum FalseStopBaseline {
    static let url = FalseStopCorpus.directory.appendingPathComponent("baseline.tsv")
    static let recording = ProcessInfo.processInfo.environment["RV_FALSE_STOP_RECORD"] == "1"
    private static let header = "# profile\tverdict\tcommand (JSON). Re-record: RV_FALSE_STOP_RECORD=1 swift test --filter FalseStopBudget"

    struct Row: Sendable {
        var profile: String
        var verdict: String
        var command: String
    }

    static func rows() throws -> [Row] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").filter { $0.hasPrefix("#") == false }.map { line in
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw BaselineError.malformed(String(line)) }
            let command = try JSONDecoder().decode(String.self, from: Data(fields[2].utf8))
            return Row(profile: String(fields[0]), verdict: String(fields[1]), command: command)
        }
    }

    static func load(profile: FalseStopProfile) throws -> [String: String] {
        Dictionary(
            try rows().filter { $0.profile == profile.rawValue }.map { ($0.command, $0.verdict) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Replaces this profile's rows; parallel profiles serialize on the lock.
    static func record(_ stops: [String: String], profile: FalseStopProfile) throws {
        try recordLock.withLock { _ in
            let kept = try rows().filter { $0.profile != profile.rawValue }
            let fresh = stops.map { Row(profile: profile.rawValue, verdict: $0.value, command: $0.key) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let lines = try (kept + fresh)
                .sorted { ($0.profile, $0.command) < ($1.profile, $1.command) }
                .map { row in
                    let json = String(decoding: try encoder.encode(row.command), as: UTF8.self)
                    return "\(row.profile)\t\(row.verdict)\t\(json)"
                }
            try ([header] + lines).joined(separator: "\n").appending("\n")
                .write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static let recordLock = Locked(())

    enum BaselineError: Error {
        case malformed(String)
    }
}

/// The project the agent works in: a real git repository (inside-repo
/// detection is live, as in production) holding the files and package
/// scripts the corpus names, so a stop measures rv, not a missing file.
enum FalseStopWorkspace {
    static let directories = [
        "src/components", "src/utils", "src/pages", "Sources/App/Support", "Tests/AppTests/Fixtures",
        "web/src", "frontend/src", "templates/basic", "node_modules/react", "dist", "build", ".build/debug",
        ".next", "target", "__pycache__", ".pytest_cache", ".mypy_cache", "coverage", "DerivedData", "tmp",
        "empty-dir", "logs", "docs", "Scripts", "scripts", "migrations", "internal/auth", "cmd/server", "app",
        "tests", "assets", "public", ".github/workflows",
    ]

    static let files: [String: String] = [
        "README.md": "# app\n",
        "CHANGELOG.md": "# Changelog\n",
        "LICENSE": "MIT\n",
        "Makefile": "test:\n\tswift test\n",
        "Package.swift": "// swift-tools-version:6.0\n",
        "Sources/App/main.swift": "print(\"hi\")\n",
        "Sources/App/Parser.swift": "func parse(_ s: String) -> [String] { [] }\n",
        "Sources/App/Helpers.swift": "\n",
        "Sources/App/Old.swift": "\n",
        "Tests/AppTests/MainTests.swift": "\n",
        "Tests/AppTests/Fixtures/output.json": "{}\n",
        "package.json": FalseStopWorkspace.packageJSON,
        "web/package.json": FalseStopWorkspace.packageJSON,
        "frontend/package.json": FalseStopWorkspace.packageJSON,
        "package-lock.json": "{}\n",
        "tsconfig.json": "{}\n",
        "src/index.ts": "export {}\n",
        "src/old.ts": "export {}\n",
        "src/server.ts": "export {}\n",
        "src/config.ts": "export {}\n",
        "app.py": "print('hi')\n",
        "main.py": "print('hi')\n",
        "requirements.txt": "requests\n",
        ".env.example": "API_URL=\n",
        ".gitignore": "node_modules/\n",
        "config.json": "{}\n",
        "config.template.json": "{}\n",
        "build.log": "ok\n",
        "test.log": "ok\n",
        "dev.log": "ok\n",
        "notes.md": "notes\n",
        "list.txt": "a\n",
        "files.txt": "a\n",
        "data.txt": "a\n",
        "data.csv": "a,b,c\n",
        "old.txt": "a\n",
        "new.txt": "b\n",
        "fix.patch": "\n",
        "patch.diff": "\n",
        "schema.sql": "\n",
        "seed.sql": "\n",
        "migrations/001_init.sql": "\n",
        "Dockerfile": "FROM swift:6.0\n",
        "docker-compose.yml": "services: {}\n",
        "Info.plist": "\n",
        "Scripts/build.sh": "#!/bin/sh\n",
        "Scripts/setup.sh": "#!/bin/sh\n",
        "Scripts/preflight.sh": "#!/bin/sh\n",
        "scripts/test.sh": "#!/bin/sh\n",
        "scripts/build.js": "\n",
        "install-deps.sh": "#!/bin/sh\n",
        "run-tests.sh": "#!/bin/sh\n",
        "script.sh": "#!/bin/sh\n",
        "logs/dev.log": "ok\n",
        "docs/guide.md": "\n",
        "assets/logo.png": "\n",
        "assets/icon.png": "\n",
        "notebook.ipynb": "{}\n",
    ]

    /// Every script a corpus `npm run` / `pnpm` / `yarn` names, with an
    /// ordinary body, so the script screen reads a real graph.
    static let packageJSON = """
        {"name":"app","version":"1.2.0","scripts":{\
        "build":"tsc -p .","dev":"vite","lint":"eslint .","test":"vitest run",\
        "typecheck":"tsc --noEmit","format":"prettier --write ."}}

        """

    static func plant() throws -> URL {
        let repo = try GitFixture.repository()
        let fm = FileManager.default
        for directory in directories {
            try fm.createDirectory(at: repo.appendingPathComponent(directory, isDirectory: true), withIntermediateDirectories: true)
        }
        for (path, body) in files {
            try Data(body.utf8).write(to: repo.appendingPathComponent(path))
        }
        return repo
    }
}
