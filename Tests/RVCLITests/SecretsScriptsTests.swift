import ArgumentParser
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RVPolicy
import RVIsolation
import Testing
@testable import RVCLI

/// v6 "Scripts can trust it": a kind no for get / show / export, stable
/// JSON error codes, and `rv secrets scan` on files with 1 for a finding
/// and 2 for a scan rv could not do.
@Suite("rv secrets: scripts can trust it")
struct SecretsScriptsTests {
    /// A GitHub token shape no placeholder marker matches.
    static let token = "ghp_" + "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z0A"

    func run<C: ParsableCommand>(_ type: C.Type, _ argv: [String], home: HomeDirectory, capture: CLIOutputCapture)
        throws -> Int32
    {
        try withCLIProcess(home: home, output: capture) {
            var command = try type.parse(argv)
            do {
                try command.run()
                return 0
            } catch let exit as ExitCode {
                return exit.rawValue
            }
        }
    }

    func compactSorted(_ json: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: kind no

    @Test func getShowAndExportParse_asTheKindNo() throws {
        for verb in ["get", "show", "export"] {
            let parsed = try RV.parseAsRoot(["secrets", verb, "STRIPE_KEY"])
            #expect(parsed is SecretsGet || parsed is SecretsShow || parsed is SecretsExport, "\(verb)")
        }
    }

    @Test func theKindNo_showsWhereAndTheFingerprint_neverTheValue() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        try SecretsEditTests.seed(fixture.environment())
        let configuration = try SecretsRun.configuration(fixture.environment()).get()
        let secret = try #require(configuration.secret(named: "GITHUB_TOKEN"))
        let row = SecretsRun.CheckRow(name: "GITHUB_TOKEN", source: "x", ok: true, fingerprint: "24ee62e4197a514c", error: nil)
        let store = SecretKeychain.storeName.replacingOccurrences(of: "the ", with: "your ")
        #expect(SecretsKindNo.text(row, secret: secret) == """
            ◆ rv rv never shows a value. That's the point.
              ✓ GITHUB_TOKEN is in \(store) · fingerprint 24ee62e4
            → rv run --secret GITHUB_TOKEN -- <command>

            """)
        let json = try compactSorted(try RobotJSON.encode(SecretsKindNo.report(row, secret: secret), options: .pretty))
        #expect(json.contains(#""code":"neverShown""#))
        #expect(json.contains(#""fingerprint":"24ee62e4197a514c""#))
        #expect(json.contains("ghp_fake_edit") == false)
    }

    @Test func theKindNo_onTheCLI_exitsOneWithNothingOnStdout() throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        #expect(try run(SecretsGet.self, ["STRIPE_KEY"], home: home, capture: capture) == 2)
        #expect(capture.stdout.isEmpty)
        #expect(capture.stderr == "✕ No key called STRIPE_KEY.\n→ rv keys\n")
        let bare = CLIOutputCapture()
        #expect(try run(SecretsShow.self, [], home: home, capture: bare) == 1)
        #expect(bare.stdout.isEmpty)
        #expect(bare.stderr.hasPrefix("◆ rv rv never shows a value. That's the point.\n"))
    }

    // MARK: errors are data

    @Test func checkJSON_aNameNotDefined_isTheNotDefinedEnvelope() throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        #expect(try run(SecretsCheck.self, ["STRIPE_KEY", "--json"], home: home, capture: capture) == 1)
        #expect(try compactSorted(capture.stdout) == #"""
            {"error":{"code":"notDefined","message":"STRIPE_KEY is not defined in secrets.json","name":"STRIPE_KEY","next":"rv secrets add STRIPE_KEY"},"secrets":[]}
            """#)
        // Text output is the line it always was.
        let text = CLIOutputCapture()
        #expect(try run(SecretsCheck.self, ["STRIPE_KEY"], home: home, capture: text) == 1)
        #expect(text.stderr == "rv secrets check: STRIPE_KEY is not defined in secrets.json\n")
    }

    @Test func errorCodes_areStable() {
        #expect([SecretsErrorCode.notDefined, .neverShown, .configUnreadable, .pathNotFound, .notScannable].map(\.rawValue)
            == ["notDefined", "neverShown", "configUnreadable", "pathNotFound", "notScannable"])
    }

    // MARK: scan a file

    func tree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("const a = 1\nconst gh = \"\(Self.token)\"\n".utf8).write(to: root.appendingPathComponent("src/config.ts"))
        try Data("FOO=bar\n".utf8).write(to: root.appendingPathComponent(".env.local"))
        return root
    }

    @Test func scansOneFile_andSeveral_namingThemAsTyped() throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let targets = try SecretsScanTargets.resolve(["src/config.ts", ".env.local"], directory: root.path).get()
        let report = try SecretsScanTargets.scan(targets, values: [], skipped: [], directory: root.path).get()
        #expect(report.findings == [SecretLeakFinding(path: "src/config.ts", line: 2, secret: "github-token")])
        #expect(SecretsScanTargets.text(report, defined: []) == """
            ✕ src/config.ts:2   github-token
            → rv secrets add GITHUB_TOKEN   moves it out of the file

            """)
        let folders = try SecretsScanTargets.resolve(["src", ".env.local"], directory: root.path).get()
        let both = try SecretsScanTargets.scan(folders, values: [], skipped: [], directory: root.path).get()
        #expect(both.findings.map(\.path) == ["src/config.ts"])
    }

    @Test func aCleanScanSaysSo() throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let targets = try SecretsScanTargets.resolve([".env.local"], directory: root.path).get()
        let report = try SecretsScanTargets.scan(targets, values: [], skipped: [], directory: root.path).get()
        #expect(SecretsScanTargets.text(report, defined: []) == "✓ No secrets found.\n")
    }

    @Test func aBadPath_isAFailure_notAFinding() throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = SecretsScanTargets.resolve(["src/nope.ts"], directory: root.path)
        #expect(missing == .failure(.init(code: .pathNotFound, path: "src/nope.ts", message: "src/nope.ts does not exist")))
    }

    @Test func scanExitCodes_onTheCLI_zeroOneTwo() throws {
        let home = try isolatedHome()
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("src/config.ts").path
        let found = CLIOutputCapture()
        #expect(try run(SecretsScan.self, [file], home: home, capture: found) == 1)
        #expect(found.stdout.contains(":2   github-token\n"))
        let clean = CLIOutputCapture()
        #expect(try run(SecretsScan.self, [root.appendingPathComponent(".env.local").path], home: home, capture: clean) == 0)
        let bad = CLIOutputCapture()
        #expect(try run(SecretsScan.self, ["/nonexistent-rv-scan"], home: home, capture: bad) == 2)
        #expect(bad.stderr == "rv secrets scan: /nonexistent-rv-scan does not exist\n")
        let badJSON = CLIOutputCapture()
        #expect(try run(SecretsScan.self, ["/nonexistent-rv-scan", "--json"], home: home, capture: badJSON) == 2)
        #expect(try compactSorted(badJSON.stdout) == #"""
            {"error":{"code":"pathNotFound","message":"/nonexistent-rv-scan does not exist","path":"/nonexistent-rv-scan"},"findings":[]}
            """#)
    }

    // MARK: nothing unscanned passes

    func bigFile(_ url: URL) throws {
        try Data(count: SecretLeakScanner.maximumFileBytes + 1).write(to: url)
    }

    @Test func aFileOverTheCap_failsTheScan_namedOrInAFolder() throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        try bigFile(root.appendingPathComponent("src/big.bin"))
        // One folder names its files relative to it, as its findings are.
        for (paths, shown) in [(["src/big.bin"], "src/big.bin"), (["src"], "big.bin"), (["src/config.ts", "src/big.bin"], "src/big.bin"),
                               (["src", ".env.local"], "src/big.bin")] {
            let targets = try SecretsScanTargets.resolve(paths, directory: root.path).get()
            let result = SecretsScanTargets.scan(targets, values: [], skipped: [], directory: root.path)
            #expect(result == .failure(.init(
                code: .notScannable, path: shown, message: "\(shown) is over 8 MiB, so rv did not scan it")),
                "\(paths)")
        }
    }

    @Test func theFileLimit_failsTheScan() throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let targets = try SecretsScanTargets.resolve([], directory: root.path).get()
        let result = SecretsScanTargets.scan(targets, values: [], skipped: [], directory: root.path, fileLimit: 1)
        guard case .failure(let detail) = result else {
            Issue.record("a walk cut off at its file limit must fail")
            return
        }
        #expect(detail.code == .notScannable)
        #expect(detail.message.hasPrefix("rv stopped after \(SecretLeakScanner.maximumFiles) files in ."))
    }

    @Test func anUnreadableRoot_isReported_notClean() {
        let report = SecretLeakScanner.scan(root: URL(fileURLWithPath: "/nonexistent-rv-scan-root"), secrets: [])
        #expect(report.unreadable == ["."])
        #expect(report.complete == false)
    }

    @Test func anUnreadableFile_failsTheScan() throws {
        // Root reads every file whatever its mode, so this runs only as a normal user.
        guard getuid() != 0 else { return }
        let root = try tree()
        defer {
            chmod(root.appendingPathComponent("src/config.ts").path, 0o644)
            try? FileManager.default.removeItem(at: root)
        }
        chmod(root.appendingPathComponent("src/config.ts").path, 0)
        for (paths, shown) in [(["src/config.ts"], "src/config.ts"), (["src"], "config.ts")] {
            let targets = try SecretsScanTargets.resolve(paths, directory: root.path).get()
            let result = SecretsScanTargets.scan(targets, values: [], skipped: [], directory: root.path)
            #expect(result == .failure(.init(
                code: .notScannable, path: shown, message: "rv could not read \(shown)")), "\(paths)")
        }
    }

    @Test func aFileOverTheCap_exitsTwo_onTheCLI() throws {
        let home = try isolatedHome()
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let big = root.appendingPathComponent("big.bin")
        try bigFile(big)
        let capture = CLIOutputCapture()
        #expect(try run(SecretsScan.self, [big.path], home: home, capture: capture) == 2)
        #expect(capture.stderr == "rv secrets scan: \(big.path) is over 8 MiB, so rv did not scan it\n")
    }

    @Test func scanText_escapesWhatItShows() {
        let report = SecretsRun.ScanReport(
            findings: [SecretLeakFinding(path: "a\u{1B}[2J.ts", line: 1, secret: "github-token")], skipped: [])
        let text = SecretsScanTargets.text(report, defined: [])
        #expect(text.unicodeScalars.contains { $0.value == 0x1B } == false)
    }
}
