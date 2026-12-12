import RVDomain

extension ServiceRuntime {
    /// The ready world for one hookEvaluate, built off the actor and off
    /// the cooperative pool.
    ///
    /// Building it reads the packs config, scans the custom packs folder
    /// (`CustomPackDirectory`: a `readdir` and an `lstat` per pack) and, when
    /// either changed, recompiles the door under `LiveCompileSet`'s lock.
    /// On the actor, every other hook call queued behind that work, and a
    /// recompile or a slow disk parked a pool thread for all of it
    /// (`HookTiming` `queue_ms` up to 1.5 s). On `JudgeOffload`'s queue the
    /// awaiting task suspends and frees both. Nothing about the world
    /// changes: the same reads, the same freshness rule.
    nonisolated func hookReadyWorld() async -> LiveEvaluateWorld {
        let compileSet = compileSet
        let home = configHome
        let store = allowOnce
        let grants = grants
        let clock = clock
        return await JudgeOffload.run {
            compileSet.readyWorld(
                wanted: EvaluationWorld.walkedPackIDs(home: home),
                store: store,
                grants: grants,
                clock: clock
            )
        }
    }
}
