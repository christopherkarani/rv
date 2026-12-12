import RVDomain
import RVHistory
import RVHooks

extension LiveEvaluateWorld {
    /// `runFile`, on `JudgeOffload`'s queue instead of the caller's thread.
    ///
    /// The file door is synchronous and reads disk on every call (guard
    /// mode, secret allow-paths, the MCP gateway state) and then writes its
    /// rows (audit chain, denial ledger). On the Swift cooperative pool (one
    /// thread per core) a few slow Edit/Write checks parked every pool
    /// thread, and every other hook call waited for them. Here the awaiting
    /// task suspends instead.
    ///
    /// The hook deadline is task-local, and the door checks it before it
    /// asks for a denial row: it is rebound on the queue thread, so a check
    /// past the budget still trips it and `HookDoor` still answers the
    /// timeout deny. So are the hook session (the denial rows carry it),
    /// the agent's prompt and the proof gate; `JudgeOffload` rebinds the
    /// rest. The verdict is the one `runFile` returns.
    package func runFileOffloaded(
        action: FileToolAction,
        cwd: WorkingDirectory?,
        host: LedgerHost = .tty
    ) async -> EvaluationResult {
        let deadline = HookDeadline.current
        let session = HookSessionAttribution.current
        let prompt = AgentPromptContext.current
        let quiet = HookProofGate.quiet
        let world = self
        return await JudgeOffload.run {
            HookDeadline.$current.withValue(deadline) {
                HookSessionAttribution.$current.withValue(session) {
                    AgentPromptContext.$current.withValue(prompt) {
                        HookProofGate.$quiet.withValue(quiet) {
                            world.runFile(action: action, cwd: cwd, host: host)
                        }
                    }
                }
            }
        }
    }
}
