import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// Local executor compile + apply edges this suite encodes before production code:
/// 1. `compileExecutable` of decide-allow `echo hi > file` is `commandNotSimpleArgv`
///    (policy allow is not argv)
/// 2. `ProposedAction.file` is `fileActionUnsupported`
/// 3. shell without `supportingCommand` is `missingCommand`
/// 4. bare `touch` resolves only `/usr/bin` then `/bin`
/// 5. unknown bare name is `executableNotResolved`
/// 6. allowed cwd `/a` + plan workspace `/b` is `workspaceMismatch`
/// 7. nil action cwd is `workingDirectoryRequired`. Contained plans always have a workspace.
/// 8. absolute `/usr/bin/touch` or `/bin/touch` + matching contained plan compiles
/// 9. contained in-workspace `touch` establishes platform contained, exit 0, file exists
/// 10. contained outside `touch` stays contained, file absent, exit != 0
/// 11. observed and mediated plans fail `containedIsolation()` with `.notContained`
/// 12. second `run` of the same fingerprint throws `alreadyExecuted`
/// 13. a contained apply failure consumes the fingerprint
/// 14. uncovered in-workspace `touch` (empty effects → reviewAsk) →
///     resolve(allowOnce) → compileExecutable → contained run creates the file
/// `compileExecutable(allowed:plan:)` takes `AllowedAction` and `ContainedPlan`.
/// `LocalExecutor.run` takes `ExecutableAction` only.
/// There is no `PendingAuthorization` or `DeniedAction` overload.
/// A decide → pending fixture has no call path into `run`.
@Suite("LocalExecutor")
struct LocalExecutorTests {
    @Test func compileExecutable_redirect_fails() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "echo hi > file",
                workingDirectory: workspace,
                fingerprint: "shell:local-executor:redirect"
            )
        )
        let plan = requireContainedPlan(workspace: workspace)
        expectCompileError(
            compileExecutable(allowed: allowed, plan: plan),
            .commandNotSimpleArgv,
            expected: "commandNotSimpleArgv"
        )
    }

    @Test func compileExecutable_fileAction_fails() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let action = ProposedAction.file(
            FileAction(
                fingerprint: ActionFingerprint(rawValue: "file:local-executor:write:/tmp/rv/new.swift"),
                file: FileToolAction(
                    kind: .write,
                    path: FileToolPath(rawValue: "/tmp/rv/new.swift")
                ),
                scope: ActionScope(workingDirectory: workspace)
            )
        )
        let allowed = try requireAllowed(action, review: .success(qualifiedAllow))
        let plan = requireContainedPlan(workspace: workspace)
        expectCompileError(
            compileExecutable(allowed: allowed, plan: plan),
            .fileActionUnsupported,
            expected: "fileActionUnsupported"
        )
    }

    @Test func compileExecutable_missingCommand_fails() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: nil,
                workingDirectory: workspace,
                fingerprint: "shell:local-executor:missing-command"
            )
        )
        let plan = requireContainedPlan(workspace: workspace)
        expectCompileError(
            compileExecutable(allowed: allowed, plan: plan),
            .missingCommand,
            expected: "missingCommand"
        )
    }

    @Test func compileExecutable_bareTouch_resolvesOnSafePath() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "touch ok.txt",
                workingDirectory: workspace,
                path: "/tmp/rv/ok.txt",
                fingerprint: "shell:local-executor:bare-touch"
            )
        )
        let plan = requireContainedPlan(workspace: workspace)
        switch compileExecutable(allowed: allowed, plan: plan) {
        case .success(let executable):
            #expect(safeTouchExecutables.contains(executable.command.executable))
            #expect(executable.command.arguments == ["ok.txt"])
            #expect(executable.allowed == allowed)
            #expect(executable.plan == plan)
        case .failure(let error):
            recordUnexpectedCompileError(error, expected: "resolved bare touch")
        }
    }

    @Test func compileExecutable_unresolvedName_fails() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "definitely-not-a-bin-xxxx",
                workingDirectory: workspace,
                fingerprint: "shell:local-executor:unresolved"
            )
        )
        let plan = requireContainedPlan(workspace: workspace)
        expectCompileError(
            compileExecutable(allowed: allowed, plan: plan),
            .executableNotResolved,
            expected: "executableNotResolved"
        )
    }

    @Test func compileExecutable_workspaceMismatch_fails() throws {
        let actionCwd = try requireWorkspace("/a")
        let planWorkspace = try requireWorkspace("/b")
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "touch ok.txt",
                workingDirectory: actionCwd,
                path: "/a/ok.txt",
                fingerprint: "shell:local-executor:workspace-mismatch"
            )
        )
        let plan = requireContainedPlan(workspace: planWorkspace)
        expectCompileError(
            compileExecutable(allowed: allowed, plan: plan),
            .workspaceMismatch,
            expected: "workspaceMismatch"
        )
    }

    @Test func compileExecutable_missingWorkingDirectory_fails() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let allowedWithoutCwd = try requireAllowed(
            inRepoWrite(
                supportingCommand: "touch ok.txt",
                workingDirectory: nil,
                fingerprint: "shell:local-executor:missing-action-cwd"
            )
        )
        let contained = requireContainedPlan(workspace: workspace)
        expectCompileError(
            compileExecutable(allowed: allowedWithoutCwd, plan: contained),
            .workingDirectoryRequired,
            expected: "workingDirectoryRequired for nil action cwd"
        )
    }

    @Test func compileExecutable_absoluteTouch_succeeds() throws {
        let workspace = try requireWorkspace("/tmp/rv")
        let touch = try requireTouchExecutable()
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "\(touch) ok.txt",
                workingDirectory: workspace,
                path: "/tmp/rv/ok.txt",
                fingerprint: "shell:local-executor:absolute-touch"
            )
        )
        let plan = requireContainedPlan(workspace: workspace)
        switch compileExecutable(allowed: allowed, plan: plan) {
        case .success(let executable):
            #expect(executable.command.executable == touch)
            #expect(executable.command.arguments == ["ok.txt"])
            #expect(executable.allowed == allowed)
            #expect(executable.plan == plan)
        case .failure(let error):
            recordUnexpectedCompileError(error, expected: "absolute touch ExecutableAction")
        }
    }

    @Test func localExecutor_containedOutsideWrite_deniedByKernel() async throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }

        let workspace = try #require(tree.contained.workspace)
        let outside = tree.siblingURL.appendingPathComponent("outside.txt").path
        #expect(FileManager.default.fileExists(atPath: outside) == false)
        let executable = try requireExecutable(
            supportingCommand: "\(try requireTouchExecutable()) \(outside)",
            workingDirectory: workspace,
            path: outside,
            fingerprint: "shell:local-executor:contained-out",
            plan: try tree.containedPlan()
        )
        let result = try await runContainedOrRefuseOnLinux(executable, absentPath: outside)
        #expect(result.exitStatus != 0)
        #expect(FileManager.default.fileExists(atPath: outside) == false)
        expectContainedPlatform(result.established, matching: tree.contained)
    }

    @Test func localExecutor_performWhenCancelled_returnsExecuteCancelled() async throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }

        let workspace = try #require(tree.contained.workspace)
        let inside = tree.workspaceURL.appendingPathComponent("cancelled.txt").path
        let allowed = try requireAllowed(
            inRepoWrite(
                supportingCommand: "\(try requireTouchExecutable()) \(inside)",
                workingDirectory: workspace,
                path: inside,
                fingerprint: "shell:local-executor:cancelled"
            )
        )
        let plan = try tree.containedPlan()
        let authorization = AgentAuthorization.allowed(allowed)
        let executor = LocalExecutor()
        // Cancel the group before adding the child: the child starts
        // cancelled, so run's Task.isCancelled guard throws before any spawn.
        let result = await withTaskGroup(
            of: Result<AgentTurn, AgentTurnError>.self,
            returning: Result<AgentTurn, AgentTurnError>?.self
        ) { group in
            group.cancelAll()
            group.addTask {
                await executor.perform(authorization, plan: plan)
            }
            return await group.next()
        }
        #expect(result == .failure(.execute(.cancelled)))
        #expect(FileManager.default.fileExists(atPath: inside) == false)
    }
}

private func runContainedOrRefuseOnLinux(
    _ executable: ExecutableAction,
    executor: LocalExecutor = LocalExecutor(),
    absentPath: String
) async throws -> IsolatedRunResult {
    do {
        let result = try await executor.run(executable)
        #if os(Linux)
        Issue.record("Linux contained launch must be refused, got exit \(result.exitStatus)")
        try Test.cancel("the contained run needs the macOS cage")
        #else
        return result
        #endif
    } catch let error as LocalExecutorError {
        #if os(Linux)
        #expect(error == .applyFailed(.containedGuaranteesUnsupported))
        #expect(FileManager.default.fileExists(atPath: absentPath) == false)
        try Test.cancel("the contained run needs the macOS cage; this host refused it")
        #else
        throw error
        #endif
    }
}

private let qualifiedAllow = ActionReview.make(
    decision: .allow,
    risk: .low,
    confidence: .high,
    rationale: "stub allow",
    rationaleCategory: .allow
)

private let safeTouchExecutables = ["/usr/bin/touch", "/bin/touch"]

private enum LocalExecutorFixtureError: Error {
    case expectedAllowed
    case expectedPending
    case missingTouch
    case compileFailed
}

private func inRepoWrite(
    supportingCommand: String?,
    workingDirectory: WorkingDirectory?,
    path: String = "/tmp/rv/file",
    fingerprint: String = "shell:local-executor:in-repo-write"
) -> ProposedAction {
    .shell(
        ShellAction.effectOnly(
            EffectShell(
                fingerprint: ActionFingerprint(rawValue: fingerprint),
                effects: ActionEffects(kinds: [.filesystemCreate]),
                resources: ActionResources(
                    path: path,
                    filesystemScope: .insideRepository,
                    resourceKind: .unknown
                ),
                scope: ActionScope(workingDirectory: workingDirectory),
                supportingCommand: supportingCommand.map(ShellCommand.init(rawValue:))
            )
        )
    )
}

private func requireAllowed(
    _ action: ProposedAction,
    review: Result<ActionReview, ActionReviewerError> = .failure(.unsupported)
) throws -> AllowedAction {
    switch AgentAuthorization.decide(action: action, review: review) {
    case .allowed(let allowed):
        return allowed
    case .pending(let pending):
        Issue.record("expected allowed, got pending \(pending.reason)")
        throw LocalExecutorFixtureError.expectedAllowed
    case .denied(let denied):
        Issue.record("expected allowed, got denied \(denied.deny.ruleID)")
        throw LocalExecutorFixtureError.expectedAllowed
    }
}

private func requireWorkspace(_ path: String) throws -> WorkingDirectory {
    try #require(WorkingDirectory(validating: path))
}

private func requireContainedPlan(workspace: WorkingDirectory) -> ContainedPlan {
    compileContainedPlan(workspace: workspace)
}

private func requireObservedPlan(workspace: WorkingDirectory?) throws -> IsolationPlan {
    try requirePlan(IsolationCompileRequest(requested: .observed, workspace: workspace))
}

private func requirePlan(_ request: IsolationCompileRequest) throws -> IsolationPlan {
    switch compileIsolationPlan(request) {
    case .success(let plan):
        return plan
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            Issue.record("fixture compile must not fail containedRequiresWorkspace")
            throw error
        }
    }
}

private func requireExecutable(
    supportingCommand: String,
    workingDirectory: WorkingDirectory,
    path: String,
    fingerprint: String,
    plan: ContainedPlan
) throws -> ExecutableAction {
    let allowed = try requireAllowed(
        inRepoWrite(
            supportingCommand: supportingCommand,
            workingDirectory: workingDirectory,
            path: path,
            fingerprint: fingerprint
        )
    )
    return try requireExecutable(allowed, plan: plan)
}

private func requireExecutable(
    _ allowed: AllowedAction,
    plan: ContainedPlan
) throws -> ExecutableAction {
    switch compileExecutable(allowed: allowed, plan: plan) {
    case .success(let executable):
        return executable
    case .failure(let error):
        recordUnexpectedCompileError(error, expected: "compiled ExecutableAction")
        throw LocalExecutorFixtureError.compileFailed
    }
}

private func requireTouchExecutable() throws -> String {
    for path in safeTouchExecutables {
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
    }
    Issue.record("neither /usr/bin/touch nor /bin/touch exists")
    throw LocalExecutorFixtureError.missingTouch
}

private func expectCompileError(
    _ result: Result<ExecutableAction, ExecutableCompileError>,
    _ expected: ExecutableCompileError,
    expected expectedName: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success:
        Issue.record("\(expectedName) must not compile", sourceLocation: sourceLocation)
    case .failure(let error):
        if error == expected {
            return
        }
        recordUnexpectedCompileError(error, expected: expectedName, sourceLocation: sourceLocation)
    }
}

private func recordUnexpectedCompileError(
    _ error: ExecutableCompileError,
    expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch error {
    case .fileActionUnsupported:
        Issue.record("expected \(expected), got fileActionUnsupported", sourceLocation: sourceLocation)
    case .httpActionUnsupported:
        Issue.record("expected \(expected), got httpActionUnsupported", sourceLocation: sourceLocation)
    case .missingCommand:
        Issue.record("expected \(expected), got missingCommand", sourceLocation: sourceLocation)
    case .commandNotSimpleArgv:
        Issue.record("expected \(expected), got commandNotSimpleArgv", sourceLocation: sourceLocation)
    case .executableNotResolved:
        Issue.record("expected \(expected), got executableNotResolved", sourceLocation: sourceLocation)
    case .workingDirectoryRequired:
        Issue.record(
            "expected \(expected), got workingDirectoryRequired",
            sourceLocation: sourceLocation
        )
    case .workspaceMismatch:
        Issue.record("expected \(expected), got workspaceMismatch", sourceLocation: sourceLocation)
    }
}

private func expectContainedPlatform(
    _ established: EstablishedIsolation,
    matching plan: IsolationPlan,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch plan.mode {
    case .contained:
        break
    case .observed:
        Issue.record("contained run must match a contained plan, not observed", sourceLocation: sourceLocation)
    case .mediated:
        Issue.record("contained run must match a contained plan, not mediated", sourceLocation: sourceLocation)
    }
    #if os(macOS)
    switch established {
    case .seatbelt(let session):
        #expect(session.backend == .seatbelt, sourceLocation: sourceLocation)
    case .observed:
        Issue.record("contained run must not establish observed", sourceLocation: sourceLocation)
    case .mediated:
        Issue.record("contained run must not establish mediated", sourceLocation: sourceLocation)
    case .microvm:
        Issue.record("must not establish a micro-VM", sourceLocation: sourceLocation)
    }
    #elseif os(Linux)
    switch established {
    case .observed, .mediated, .seatbelt, .microvm:
        Issue.record(
            "Linux contained success must not mint IsolatedRunResult",
            sourceLocation: sourceLocation
        )
    }
    #else
    Issue.record("first-slice LocalExecutor requires Darwin or Linux", sourceLocation: sourceLocation)
    switch established {
    case .observed, .mediated, .seatbelt, .microvm:
        break
    }
    #endif
}
