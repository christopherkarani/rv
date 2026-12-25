import Testing
@testable import RVDomain

/// Isolation compile edges this suite encodes before / with production code:
/// 1. `.contained` + nil workspace → `.failure(.containedRequiresWorkspace)`
/// 2. `.contained` + `RepositoryRoot` only (workspace nil) → same failure
/// 3. `.observed` + workspace `/repo` → `.observed`, workspace recorded, not `.contained`
/// 4. `.mediated` + workspace `/repo` → `.mediated`, not `.contained`
/// 5. `.contained` + workspace `/repo` → workspaceScoped(`/repo`), descent `.inherited`,
///    network `.denied`, process `.hostSignalsDenied`, `plan.workspace == /repo`
/// 6. `.contained` + workspace `/ws` + repositoryRoot `/repo` → write limit is `/ws`
/// 7. Empty-string workspace is unrepresentable as `WorkingDirectory` (no String bypass)
/// 8. Observed / mediated never carry `IsolationGuarantees` on `EnforcementMode`
/// 9. Contained first-slice must not use `filesystem == .unrestricted` or
///    `descent == .notInherited`
@Suite("IsolationPlan")
struct IsolationPlanTests {
    @Test func contained_withoutWorkspace_failsContainedRequiresWorkspace() {
        let result = compileIsolationPlan(
            IsolationCompileRequest(requested: .contained)
        )
        expectContainedRequiresWorkspace(result)
    }

    @Test func contained_repositoryRootOnly_failsContainedRequiresWorkspace() throws {
        let root = try requireRepositoryRoot("/repo")
        let result = compileIsolationPlan(
            IsolationCompileRequest(
                requested: .contained,
                workspace: nil,
                repositoryRoot: root
            )
        )
        expectContainedRequiresWorkspace(result)
    }

    @Test func observed_withoutWorkspace_returnsObserved() {
        let result = compileIsolationPlan(
            IsolationCompileRequest(requested: .observed)
        )
        expectObserved(
            result,
            workspace: nil,
            repositoryRoot: nil
        )
    }

    @Test func observed_withWorkspace_returnsObservedNotContained() throws {
        let workspace = try requireWorkspace("/repo")
        let result = compileIsolationPlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        expectObserved(
            result,
            workspace: workspace,
            repositoryRoot: nil
        )
    }

    @Test func mediated_withWorkspace_returnsMediatedNotContained() throws {
        let workspace = try requireWorkspace("/repo")
        let result = compileIsolationPlan(
            IsolationCompileRequest(requested: .mediated, workspace: workspace)
        )
        expectMediated(
            result,
            workspace: workspace,
            repositoryRoot: nil
        )
    }

    @Test func contained_withWorkspace_isWorkspaceScopedDeniedNetwork() throws {
        let workspace = try requireWorkspace("/repo")
        let result = compileIsolationPlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        expectContainedFirstSlice(
            result,
            workspace: workspace,
            repositoryRoot: nil
        )
    }

    @Test func contained_differingRepositoryRoot_limitsWritesToWorkspace() throws {
        let workspace = try requireWorkspace("/ws")
        let root = try requireRepositoryRoot("/repo")
        let result = compileIsolationPlan(
            IsolationCompileRequest(
                requested: .contained,
                workspace: workspace,
                repositoryRoot: root
            )
        )
        expectContainedFirstSlice(
            result,
            workspace: workspace,
            repositoryRoot: root
        )
    }

    @Test func compileContainedPlan_isFirstSliceAndNotObserved() throws {
        let workspace = try requireWorkspace("/ws")
        let root = try requireRepositoryRoot("/repo")
        let contained = compileContainedPlan(workspace: workspace, repositoryRoot: root)
        #expect(contained.workspace == workspace)
        #expect(contained.repositoryRoot == root)
        #expect(contained.guarantees == IsolationGuarantees.firstSliceContained(workspace: workspace))
        #expect(compileContainedPlan(workspace: workspace).repositoryRoot == nil)

        let compiled = compileIsolationPlan(
            IsolationCompileRequest(
                requested: .contained,
                workspace: workspace,
                repositoryRoot: root
            )
        )
        switch compiled {
        case .success(let plan):
            #expect(contained.isolationPlan() == plan)
        case .failure(let error):
            switch error {
            case .containedRequiresWorkspace:
                Issue.record("contained compile with workspace must succeed")
            }
        }

        let observed = compileIsolationPlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        switch observed {
        case .success(let plan):
            #expect(plan.requested == .observed)
            #expect(plan != contained.isolationPlan())
        case .failure(let error):
            switch error {
            case .containedRequiresWorkspace:
                Issue.record("observed compile must succeed")
            }
        }
    }
}

private func requireWorkspace(_ path: String) throws -> WorkingDirectory {
    try #require(WorkingDirectory(validating: path))
}

private func requireRepositoryRoot(_ path: String) throws -> RepositoryRoot {
    try #require(RepositoryRoot(validating: path))
}

private func expectContainedRequiresWorkspace(
    _ result: Result<IsolationPlan, IsolationCompileError>,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success(let plan):
        Issue.record(
            "contained without workspace must fail closed, got mode \(describeMode(plan.mode))",
            sourceLocation: sourceLocation
        )
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            break
        }
    }
}

private func expectObserved(
    _ result: Result<IsolationPlan, IsolationCompileError>,
    workspace: WorkingDirectory?,
    repositoryRoot: RepositoryRoot?,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success(let plan):
        #expect(plan.requested == .observed, sourceLocation: sourceLocation)
        #expect(plan.workspace == workspace, sourceLocation: sourceLocation)
        #expect(plan.repositoryRoot == repositoryRoot, sourceLocation: sourceLocation)
        switch plan.mode {
        case .observed:
            break
        case .mediated:
            Issue.record("observed compile must not be mediated", sourceLocation: sourceLocation)
        case .contained:
            Issue.record(
                "observed compile must not be contained",
                sourceLocation: sourceLocation
            )
        }
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            Issue.record(
                "observed compile must not fail containedRequiresWorkspace",
                sourceLocation: sourceLocation
            )
        }
    }
}

private func expectMediated(
    _ result: Result<IsolationPlan, IsolationCompileError>,
    workspace: WorkingDirectory?,
    repositoryRoot: RepositoryRoot?,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success(let plan):
        #expect(plan.requested == .mediated, sourceLocation: sourceLocation)
        #expect(plan.workspace == workspace, sourceLocation: sourceLocation)
        #expect(plan.repositoryRoot == repositoryRoot, sourceLocation: sourceLocation)
        switch plan.mode {
        case .mediated:
            break
        case .observed:
            Issue.record("mediated compile must not be observed", sourceLocation: sourceLocation)
        case .contained:
            Issue.record(
                "mediated compile must not be contained",
                sourceLocation: sourceLocation
            )
        }
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            Issue.record(
                "mediated compile must not fail containedRequiresWorkspace",
                sourceLocation: sourceLocation
            )
        }
    }
}

private func expectContainedFirstSlice(
    _ result: Result<IsolationPlan, IsolationCompileError>,
    workspace: WorkingDirectory,
    repositoryRoot: RepositoryRoot?,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success(let plan):
        #expect(plan.requested == .contained, sourceLocation: sourceLocation)
        #expect(plan.workspace == workspace, sourceLocation: sourceLocation)
        #expect(plan.repositoryRoot == repositoryRoot, sourceLocation: sourceLocation)
        switch plan.mode {
        case .observed:
            Issue.record("contained compile must not be observed", sourceLocation: sourceLocation)
        case .mediated:
            Issue.record("contained compile must not be mediated", sourceLocation: sourceLocation)
        case .contained(let guarantees):
            switch guarantees.filesystem {
            case .workspaceScoped(let limitedTo):
                #expect(limitedTo == workspace, sourceLocation: sourceLocation)
                #expect(plan.workspace == limitedTo, sourceLocation: sourceLocation)
            case .unrestricted:
                Issue.record(
                    "contained first-slice must not use unrestricted filesystem",
                    sourceLocation: sourceLocation
                )
            }
            switch guarantees.descent {
            case .inherited:
                break
            case .notInherited:
                Issue.record(
                    "contained first-slice must not use notInherited descent",
                    sourceLocation: sourceLocation
                )
            }
            switch guarantees.network {
            case .denied:
                break
            case .unrestricted:
                Issue.record(
                    "contained first-slice must not use unrestricted network",
                    sourceLocation: sourceLocation
                )
            }
            switch guarantees.process {
            case .hostSignalsDenied:
                break
            case .unrestricted:
                Issue.record(
                    "contained first-slice must not use unrestricted process interaction",
                    sourceLocation: sourceLocation
                )
            }
        }
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            Issue.record(
                "contained with workspace must not fail containedRequiresWorkspace",
                sourceLocation: sourceLocation
            )
        }
    }
}

private func describeMode(_ mode: EnforcementMode) -> String {
    switch mode {
    case .observed:
        return "observed"
    case .mediated:
        return "mediated"
    case .contained:
        return "contained"
    }
}
