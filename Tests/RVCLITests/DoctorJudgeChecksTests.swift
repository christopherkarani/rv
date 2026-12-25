#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVPresentation
import RVTheme
import Testing
#if os(macOS)
import RVIsolation
#endif
@testable import RVCLI

/// Doctor's judge rows: rvd's judge warnings reach the human output, and on
/// macOS a judge bundle with no running pool agent is named.
@Suite struct DoctorJudgeChecksTests {
    private func paths() throws -> (URL, OwnedPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-doctor-judge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let home = try #require(HomeDirectory(validating: root.path))
        return (root, OwnedPaths(home: home))
    }

    private func touchExecutable(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func snapshot(_ checks: [DoctorCheck]) -> ServiceDiagnosticResult {
        .xpc(
            snapshot: DoctorSnapshotReply(
                serviceSemver: "1.0.0", state: .running, idleExitSeconds: 300, packsEnabled: [], checks: checks),
            localCorePacksReady: true)
    }

    @Test func serviceJudgeWarningsBecomeProblems() {
        let problems = DoctorJudgeChecks.serviceWarnings(snapshot([
            DoctorCheck(id: .packs, status: .warning, message: "not mine"),
            DoctorCheck(id: .judge, status: .warning, message: "laya-ft bundle invalid at /m: tokenizer"),
            DoctorCheck(id: .judgePool, status: .warning, message: "judge pool unreachable"),
            DoctorCheck(id: .judgePool, status: .ok, message: "workers fine"),
        ]))
        #expect(problems.map(\.id) == ["judge", "judge-pool"])
        #expect(problems.allSatisfy { $0.severity == .warn })
        #expect(problems[0].summary.contains("tokenizer"))
        #expect(problems[1].summary.contains("unreachable"))
        #expect(problems[1].fix == "rv setup")
    }

    @Test func noWarningsFromALocalDiagnostic() {
        #expect(DoctorJudgeChecks.serviceWarnings(.local(ServiceFallbackDiagnostic(cause: .down, corePacksReady: true))).isEmpty)
    }

    @Test func agentIsNotCheckedWithoutABundle() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: false, bundleInstalled: false) == nil)
    }

    @Test func bundleWithoutRvJudgeIsAWarning() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let problem = try #require(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: false, bundleInstalled: true))
        #expect(problem.id == "judge-agent")
        #expect(problem.severity == .warn)
        #expect(problem.summary.contains("rv-judge"))
        #expect(problem.summary.contains("review"))
    }

    @Test func rvJudgeWithoutAgentOrNotLoadedIsAWarning() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        try touchExecutable(SetupRun.judgeExecutable(rvdPath: layout.localRvd))
        let unregistered = try #require(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: false, bundleInstalled: true))
        #expect(unregistered.summary.contains(layout.judgeLaunchAgent))
        #expect(unregistered.fix == "rv setup")

        try FileManager.default.createDirectory(
            atPath: (layout.judgeLaunchAgent as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let judge = SetupRun.judgeExecutable(rvdPath: layout.localRvd)
        try LaunchAgentTemplate.renderedJudge(judgePath: judge)
            .write(toFile: layout.judgeLaunchAgent, atomically: true, encoding: .utf8)
        let unloaded = try #require(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: false, bundleInstalled: true))
        #expect(unloaded.summary.contains("not loaded"))
        #expect(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: true, bundleInstalled: true) == nil)
        #expect(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: nil, bundleInstalled: true) == nil,
            "launchd not observed (Linux, tests): nothing to say")
    }

    @Test("a judge agent that is not RunAtLoad + KeepAlive, or loaded in both domains, is a warning")
    func judgeAgentOnDemandOrDuplicateIsAWarning() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let judge = SetupRun.judgeExecutable(rvdPath: layout.localRvd)
        try touchExecutable(judge)
        try FileManager.default.createDirectory(
            atPath: (layout.judgeLaunchAgent as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let onDemand = try LaunchAgentTemplate.renderedJudge(judgePath: judge)
            .replacingOccurrences(of: "<key>RunAtLoad</key>\n\t<true/>", with: "<key>RunAtLoad</key>\n\t<false/>")
        try #require(onDemand.contains("<false/>"))
        try onDemand.write(toFile: layout.judgeLaunchAgent, atomically: true, encoding: .utf8)
        let problem = try #require(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: true, bundleInstalled: true))
        #expect(problem.id == "judge-agent-on-demand")
        #expect(problem.summary.contains("RunAtLoad + KeepAlive"))
        #expect(problem.fix == "rv setup")

        try LaunchAgentTemplate.renderedJudge(judgePath: judge)
            .write(toFile: layout.judgeLaunchAgent, atomically: true, encoding: .utf8)
        let duplicate = try #require(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: true, bundleInstalled: true, loadedInBothDomains: true))
        #expect(duplicate.id == "judge-agent-duplicate")
        #expect(DoctorJudgeChecks.agent(
            paths: layout, fileManager: .default, loaded: true, bundleInstalled: true, loadedInBothDomains: false) == nil)
    }
    @Test func humanDoctorPrintsTheAgentCauseAndRvdsPoolWarning() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = DoctorEnvironment(
            home: layout.home, pathEntries: [], fileManager: .default, launchAgentLoaded: true,
            install: {
                var probes = DoctorInstallProbes(userID: getuid(), launchd: nil, trustManifest: .notApplicable)
                probes.judgeLoaded = false
                probes.judgeBundleInstalled = true
                return probes
            }())
        let diagnostics = snapshot([
            DoctorCheck(id: .judgePool, status: .warning, message: "judge pool unreachable or unverified"),
        ])
        let outcome = DoctorRun.run(environment: environment, diagnostics: diagnostics, appearance: .pretty(colorOffPalette))
        #expect(outcome.stdout.contains("rv-judge is missing"))
        #expect(outcome.stdout.contains("judge pool unreachable"), "rvd's own warning is kept beside the cause")

        let noAgentIssue = DoctorEnvironment(
            home: layout.home, pathEntries: [], fileManager: .default, launchAgentLoaded: true)
        let plain = DoctorRun.run(environment: noAgentIssue, diagnostics: diagnostics, appearance: .pretty(colorOffPalette))
        #expect(plain.stdout.contains("judge pool unreachable or unverified"))
        #expect(plain.stdout.contains("fix: rv setup"))
    }
    @Test func manifestWithoutJudgeEntryIsAProblem() {
        let problem = DoctorJudgeChecks.manifestRole(lacksJudge: true)
        #expect(problem?.id == "peer-trust-judge-role-missing")
        #expect(problem?.severity == .warn)
        #expect(problem?.summary.contains("judge entry") == true)
        #expect(problem?.summary.contains("review") == true)
        #expect(DoctorJudgeChecks.manifestRole(lacksJudge: false) == nil)
    }

    @Test func manifestLacksJudgeOnlyWhenRvJudgeIsInstalledAndAManifestOmitsIt() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(DoctorJudgeChecks.lacksJudge(paths: layout, manifestRoles: ["service"]) == false, "no rv-judge")
        try touchExecutable(SetupRun.judgeExecutable(rvdPath: layout.localRvd))
        #expect(DoctorJudgeChecks.lacksJudge(paths: layout, manifestRoles: ["service"]))
        #expect(DoctorJudgeChecks.lacksJudge(paths: layout, manifestRoles: ["service", "judge"]) == false)
        #expect(DoctorJudgeChecks.lacksJudge(paths: layout, manifestRoles: nil) == false, "no manifest: sibling pin")
    }

    @Test func judgeRoleTrustIsCheckedAndNamesTheEffect() throws {
        let (root, layout) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        #if os(macOS)
        #expect(RoleTrustProbe.binaries(layout).contains { $0.role == .judge })
        #endif
        let rows = DoctorInstallChecks.roleTrust([
            DoctorRoleTrust(role: "judge", path: "/x/rv-judge",
                            trust: DoctorServiceTrust(source: "manifest", satisfied: false, reason: "cdhash differs")),
        ])
        #expect(rows.first?.summary.contains("rv-judge") == true)
        #expect(rows.first?.summary.contains("review") == true)
    }

    @Test("a group- or world-writable config or cache level is named; owner-only levels are not")
    func cacheExposure() throws {
        let (root, _) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent(".config/rv").path
        #expect(DoctorJudgeChecks.cacheExposure(configDirectory: config) == nil, "missing levels are fine")
        let models = config + "/cache/laya/models"
        try FileManager.default.createDirectory(
            atPath: models, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for level in [config, config + "/cache", config + "/cache/laya", models] {
            #expect(chmod(level, 0o700) == 0)
        }
        #expect(DoctorJudgeChecks.cacheExposure(configDirectory: config) == nil)

        #expect(chmod(config + "/cache", 0o777) == 0)
        #expect(chmod(models, 0o770) == 0)
        let problem = try #require(DoctorJudgeChecks.cacheExposure(configDirectory: config))
        #expect(problem.id == "judge-cache-exposed")
        #expect(problem.summary.contains(config + "/cache (mode 777)"))
        #expect(problem.summary.contains(models + " (mode 770)"))
        #expect(!problem.summary.contains(config + "/cache/laya ("))
        // Only what is wrong is changed, and nothing changes owner.
        #expect(problem.fix == "chmod go-w '\(config)/cache' && chmod go-w '\(models)'")
    }

    @Test("a symlinked cache level is named, never followed")
    func cacheLevelSymlink() throws {
        let (root, _) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent(".config/rv").path
        try FileManager.default.createDirectory(
            atPath: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let elsewhere = root.appendingPathComponent("elsewhere").path
        try FileManager.default.createDirectory(
            atPath: elsewhere, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(atPath: config + "/cache", withDestinationPath: elsewhere)
        let problem = try #require(DoctorJudgeChecks.cacheExposure(configDirectory: config))
        #expect(problem.summary.contains(config + "/cache (a symlink)"))
        // chmod would follow the link to a folder that isn't rv's.
        #expect(problem.fix == "rm '\(config)/cache'")
        #expect(DoctorJudgeChecks.exposure("/", follow: true) == (geteuid() == 0 ? nil : .foreignOwner(0)))
    }
}
