import Foundation
import RVDomain
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// `LaunchSpec` holds the rules the launch path used to check at spawn.
@Suite("LaunchSpec")
struct LaunchSpecTests {
    private static let workspace = "/tmp/ws"

    private static func request(_ launch: IsolatedLaunchRequest.Launch) throws -> IsolatedLaunchRequest {
        let plan = try compileIsolationPlan(IsolationCompileRequest(
            requested: launch == .unsandboxed ? .observed : .contained,
            workspace: WorkingDirectory(validating: workspace)
        )).get()
        let command = try #require(IsolatedCommand(executable: "/bin/sh"))
        return try #require(IsolatedLaunchRequest(plan: plan, command: command, launch: launch))
    }

    private static let sealed = SeatbeltProfile(source: "(version 1)\n(deny default)", workspacePath: workspace)
        .denyingWorkspaceControlPaths()
    private static func microVM() throws -> MicroVMProfile {
        let options = try #require(MicroVMLaunchOptions(image: "alpine:3"))
        return MicroVMProfile(workspacePath: workspace, options: options)
    }

    private static let reader = KeychainReader(read: { _, _ in Data("live".utf8) })
    private static let retained = RetainedLaunch(id: PreparedLaunchID(), environment: ["A=1"], executable: nil)
    private static let cwd = CwdCommitVerification(
        policyWorkspacePath: workspace,
        expected: CwdIdentityStamp(resolvedPath: workspace, device: 1, inode: 2, mountSource: "disk"))

    @Test func aRequestedDeadlineShortensTheOwnersCeilingAndNeverExtendsIt() throws {
        let capped = CageProcessLimits(policy: RuntimeProcessLimits(timeoutSeconds: 60))
        for (asked, expected) in [(nil, 60), (10, 10), (600, 60)] as [(UInt64?, UInt64)] {
            let spec = try LaunchSpec(
                request: Self.request(.seatbelt(Self.sealed)), provenance: .direct(Self.reader),
                limits: capped, timeoutSeconds: asked)
            #expect(spec.limits.timeoutSeconds == expected)
        }
    }

    @Test func aMicroVMRefusesARequestedDeadlineAndTakesNoCageLimits() throws {
        let request = try Self.request(.microvm(Self.microVM()))
        let capped = CageProcessLimits(policy: RuntimeProcessLimits(openFiles: 64, timeoutSeconds: 60))
        #expect(throws: IsolationApplyError.backendMismatch) {
            try LaunchSpec(request: request, provenance: .direct(Self.reader), limits: capped, timeoutSeconds: 5)
        }
        let spec = try LaunchSpec(request: request, provenance: .direct(Self.reader), limits: capped)
        #expect(spec.limits == .standard)
        #expect(spec.backend == .microvm)
        #expect(spec.seatbeltProfile == nil)
        #expect(spec.workspacePath == Self.workspace)
    }

    @Test func anUncontainedRequestIsNoLaunch() throws {
        let request = try Self.request(.unsandboxed)
        #expect(throws: IsolationApplyError.containedGuaranteesUnsupported) {
            try LaunchSpec(request: request, provenance: .direct(Self.reader), limits: .standard)
        }
    }

    @Test func onlyADirectLaunchReadsTheKeychain() throws {
        let request = try Self.request(.seatbelt(Self.sealed))
        func spec(_ provenance: LaunchSpec.Provenance) throws -> LaunchSpec {
            try LaunchSpec(request: request, provenance: provenance, limits: .standard)
        }
        let direct = try spec(.direct(Self.reader))
        #expect(direct.keychainReader.read("s", "a") != nil)
        #expect(direct.retained == nil)
        #expect(direct.cwdVerification == nil)

        let prepared = try spec(.prepared(Self.retained, at: Date()))
        #expect(prepared.keychainReader.read("s", "a") == nil)
        #expect(prepared.keychainReader.allowsSecrets == false)
        #expect(prepared.retained == Self.retained)
        #expect(prepared.cwdVerification == nil)

        let accepted = try spec(.accepted(Self.retained, cwd: Self.cwd))
        #expect(accepted.keychainReader.read("s", "a") == nil)
        #expect(accepted.keychainReader.allowsSecrets == false)
        #expect(accepted.retained == Self.retained)
        #expect(accepted.cwdVerification == Self.cwd)
    }

    /// The host that routed a launch must not pick its credentials (F2).
    @Test func theRoutingHostNeverBecomesTheStagingTag() throws {
        let spec = try LaunchSpec(
            request: Self.request(.seatbelt(Self.sealed)), provenance: .direct(Self.reader),
            limits: .standard, routedBy: .claude)
        #expect(spec.stagingAgent == nil)
        #expect(spec.routedBy == .claude)
    }
}

@Suite("Sealed Seatbelt profile")
struct SealedSeatbeltProfileTests {
    /// SBPL is last-match: the control-path deny is the last rule text,
    /// after grants that would otherwise reopen the paths.
    @Test func theControlPathDenyIsTheLastText() {
        let workspace = "/tmp/ws"
        let sealed = SeatbeltProfile(source: "(version 1)\n(deny default)", workspacePath: workspace)
            .allowingCanonicalResources(
                privateHome: "/tmp/home", executableTargets: [], readFiles: [], readTrees: [],
                writeTrees: [workspace])
            .denyingWorkspaceControlPaths()
        #expect(sealed.source.hasSuffix("\n" + workspaceControlDenies(workspacePath: workspace)))
        #expect(sealed.workspacePath == workspace)
    }

    @Test(arguments: [true, false])
    func sealingKeepsProvenance(isContainedCompilerOutput: Bool) {
        let sealed = SeatbeltProfile(
            source: "(version 1)", workspacePath: "/tmp/ws",
            isContainedCompilerOutput: isContainedCompilerOutput
        ).allowingLoopbackEgress().denyingWorkspaceControlPaths()
        #expect(sealed.isContainedCompilerOutput == isContainedCompilerOutput)
    }
}
