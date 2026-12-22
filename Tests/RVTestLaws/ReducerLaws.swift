/// Laws for the pure state a lock guards. A class that owns a `Mutex`
/// should hold one value type whose `mutating` methods are the whole
/// logic, so the lock body is one call (`state.withLock { $0.record(…) }`)
/// and the logic can be driven here without threads, clocks or a lock.
///
/// Drive the reducer with a seeded random script of actions and check that
/// every invariant holds after every step:
///
///     var generator = SplitMix64(seed: 7)
///     let script = (0..<500).map { _ in Action.random(using: &generator) }
///     #expect(reducerInvariantViolations(
///         from: StopStreaks(), actions: script, step: { $0.apply($1) },
///         invariants: [("bounded", { $0.streaks.count <= StopStreaks.maximumKeys })]) == [])
///
/// `step` may also check a per-step law (what one action returned) and
/// report it by returning a message; nil means it held.
///
/// Pure Swift (no `import Testing`), so any test target can depend on it.
public func reducerInvariantViolations<State, Action>(
    from initial: State,
    actions: [Action],
    step: (inout State, Action) -> String?,
    invariants: [(name: String, holds: (State) -> Bool)]
) -> [String] {
    var state = initial
    var found: [String] = []
    for (index, action) in actions.enumerated() {
        if let broken = step(&state, action) {
            found.append("step \(index) \(action): \(broken)")
        }
        for invariant in invariants where invariant.holds(state) == false {
            found.append("step \(index) \(action): \(invariant.name) broken")
        }
        if found.count >= 20 { break }
    }
    return found
}
