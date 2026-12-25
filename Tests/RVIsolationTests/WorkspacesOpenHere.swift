import Testing

/// Whether rv opens a workspace on this system. On Linux it makes no
/// private copy of a project yet, so `WorkspaceSessionSupervisor.open`
/// refuses there and a test that opens one has nothing to look at.
#if os(macOS)
private let workspacesOpenHere = true
#else
private let workspacesOpenHere = false
#endif

extension Trait where Self == ConditionTrait {
    static var opensAWorkspace: Self {
        .enabled(if: workspacesOpenHere, "rv opens no workspace on this system yet")
    }
}
