import Foundation
import RVDomain
import RVTheme
import Testing
@testable import RVCLI

/// The pure pieces of the bold install and uninstall
/// (https://claude.ai/artifact/7Qy5Hwp9KtFqocbW7DaBG7): what uninstall takes
/// back and in which order, what install.sh tells rv it drew, the box
/// parts' progress files, and the indented step lines.
@Suite struct InstallBoldTests {
    // MARK: Taking back (B4, B5)

    @Test func takeBackPlanRunsNewestFirstAndCountsDown() {
        let plan = TakeBackPlan.make(TakeBackInputs(
            parked: ["/Users/c/code/app"],
            mcp: [.init(target: "wax", label: "Claude"), .init(target: "github", label: "Cursor")],
            agents: ["Claude", "Codex"],
            services: [.init(target: "/p/dev.rv.evaluate.plist", label: "rvd")],
            files: ["/Users/c/.local/bin/rv"],
            pathLines: ["/Users/c/.zshrc"],
            recorded: [
                .init(kind: "keychain", target: "rv.approvals", label: "Touch ID key", at: Date(timeIntervalSince1970: 0)),
                // Named by a group already: not counted twice.
                .init(kind: "file", target: "/Users/c/.local/bin/rv", label: "rv", at: Date(timeIntervalSince1970: 0)),
            ]))
        #expect(plan.count == 9)
        #expect(plan.groups == [.parked, .mcp, .agents, .services, .files, .other, .pathLine])
        #expect(plan.left(after: []) == 9)
        #expect(plan.left(after: [.parked, .mcp]) == 6)
        #expect(plan.left(after: Set(TakeBackPlan.Group.allCases)) == 0)
        #expect(plan.items(in: .other).map(\.label) == ["Touch ID key"])
    }

    @Test func installRecordKeepsTheFirstDayAndOneEntryPerTarget() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-record-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = Date(timeIntervalSince1970: 1_797_000_000)
        let entry = InstallRecord.Entry(kind: "keychain", target: "rv.approvals", label: "Touch ID key", at: first)
        #expect(InstallRecord.add(nil, configDirectory: directory.path, now: first))
        #expect(InstallRecord.add(entry, configDirectory: directory.path, now: first.addingTimeInterval(86_400)))
        #expect(InstallRecord.add(entry, configDirectory: directory.path, now: first.addingTimeInterval(172_800)))
        let read = InstallRecord.read(configDirectory: directory.path)
        #expect(read.since == first)
        #expect(read.entries == [entry])
    }

    // MARK: What install.sh drew (B13)

    @Test func installPaintedReadsTheContract() throws {
        let painted = try #require(InstallPainted.fromEnvironment([
            "RV_INSTALL_PAINTED": "3,1",
            "RV_INSTALL_NEW_VERSION": "0.4.0",
            "RV_INSTALL_PLATFORM": "macOS 27 · Apple Silicon",
            "RV_INSTALL_PATH_ADDED": "1",
        ], columns: 120))
        #expect(painted.headerRows == 3 && painted.stepRows == 1)
        #expect(painted.note == "0.4.0" && painted.right == "macOS 27 · Apple Silicon")
        #expect(painted.pathAdded && painted.width == 66)
        // A screen install.sh couldn't count is never rewritten.
        #expect(InstallPainted.fromEnvironment(["RV_INSTALL_PAINTED": "0,0"], columns: 80)?.headerRows == 0)
        for bad in ["", "3", "1,3", "-1,0", "x,y", "100,1"] {
            #expect(InstallPainted.fromEnvironment(["RV_INSTALL_PAINTED": bad], columns: 80) == nil, "\(bad)")
        }
        #expect(InstallPainted.fromEnvironment([:], columns: 80) == nil)
    }

    @Test func installHeaderGetsItsPillAndKeepsTheMachineRight() throws {
        var painted = InstallPainted(headerRows: 3, stepRows: 1)
        painted.note = "0.4.0"
        painted.right = "macOS 27 · Apple Silicon"
        let ink = Ink(colorOffPalette)
        let line = painted.header(ink: ink, pill: .on)
        #expect(line.hasPrefix("rv  install  0.4.0  on "), "\(line)")
        #expect(line.hasSuffix("macOS 27 · Apple Silicon"))
        #expect(Ink.visibleWidth(line) == 66)
    }

    // MARK: Box parts (B2)

    @Test func boxPartsReadProgressAndStatus() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-box-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let parts = try #require(InstallBoxParts.fromEnvironment(["RV_INSTALL_BOX_PARTS": directory.path]))
        #expect(parts.progress() == nil)
        #expect(parts.status() == nil)
        try "38000000 115000000\n".write(to: directory.appendingPathComponent("progress"), atomically: true, encoding: .utf8)
        #expect(parts.progress()?.done == 38_000_000)
        #expect(parts.progress()?.total == 115_000_000)
        try "ok 115000000 2400\n".write(to: directory.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        #expect(parts.status() == .ready(bytes: 115_000_000, seconds: 2.4))
        try "failed\n".write(to: directory.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        #expect(parts.status() == .failed)
        // Only an absolute path to a directory counts.
        #expect(InstallBoxParts.fromEnvironment(["RV_INSTALL_BOX_PARTS": ""]) == nil)
        #expect(InstallBoxParts.fromEnvironment(["RV_INSTALL_BOX_PARTS": "relative"]) == nil)
    }

    @Test func megabytesReadAsInstallShWritesThem() {
        #expect(InkSteps.megabytes(4_200_000) == "4.2")
        #expect(InkSteps.megabytes(9_400_000) == "9.4")
        #expect(InkSteps.megabytes(115_000_000) == "115")
        #expect(InkSteps.megabytes(-1) == "0.0")
    }

    // MARK: The indented lines

    @Test func marginIndentsStepsDetailsAndTheVerdictButNotPlainLines() {
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        steps.margin = "  "
        steps.step("Getting box parts", { }, end: { _, _ in .done("Boxes are ready        ", detail: "115 MB") })
        steps.step("Looking again", { }, end: { _, _ in .done("Looked again           ") })
        steps.detail("as rv found it")
        steps.verdict("✓ rv is off this Mac", shimmer: false)
        steps.line("> Come back")
        #expect(steps.transcript == """
              ✓ Boxes are ready         115 MB
              ✓ Looked again
                as rv found it
              ✓ rv is off this Mac
            > Come back

            """)
    }

    @Test func progressStepWithoutMotionPrintsOnlyItsEnd() {
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        steps.beginProgress("Getting box parts") { (1, 2) }
        steps.finish { _ in .done("Boxes are ready") }
        #expect(steps.transcript == "✓ Boxes are ready\n")
    }
}

/// Build 25 on a 100-column Mac: ten agents ran past the edge (Pi cut off).
@Test func agentNamesFitTheRowAndSayHowManyMore() {
    let ten: [HookHost] = [.antigravity, .claude, .codex, .cursor, .grok, .hermes, .muse, .openclaw, .opencode, .pi]
    let full = SetupScreenWords.names(ten)
    #expect(SetupScreenWords.names(ten, width: 0) == full)
    let fitted = SetupScreenWords.names(ten, width: 71)
    #expect(fitted.count <= 71, "\(fitted)")
    #expect(fitted.hasSuffix(" more"), "\(fitted)")
    #expect(SetupScreenWords.names(ten, width: full.count) == full)
    #expect(SetupScreenWords.names(ten, width: 5) == "10 agents")
}
