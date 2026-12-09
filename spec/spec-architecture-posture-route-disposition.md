---
title: rvd posture as a pure route and one Disposition enum
version: 1.0
date_created: 2026-12-10
owner: rv architecture run ad8a835f (candidate 02)
tags: [architecture, gate, rvd, functional-core, type-system]
---

# Introduction

`Sources/RVService/GatedEvaluate.swift` is the most-changed file in rv (69 non-merge commits since 2026-10-20). Every new guard mode, judge mode or stop list adds a branch to `posture(...)` (G:864-967) and another flag to the values `decideVerdict` (G:572) returns. Two changes, with verdicts unchanged:

1. Pull the tier choice out of `posture` into a pure, total `PostureRoute`.
2. Replace the flag set `(guardMode, wouldBe?, observeOnlyStop)` with one `Disposition` enum, inside RVService and inside `GatedVerdict`.

This spec changes no verdict. Any change in allow/deny/ask/indeterminate output, in effect rows or in their order is a defect.

## 1. Purpose & Scope

In scope:
- **`PostureRoute`**: an internal enum and a pure `of(...)` function that picks the tier from values. `posture(...)` switches on it. The judge, the script screen and lean confirmation stay as effectful steps in the shell.
- **`Disposition`**: replaces the tuple fields `guardMode` and `observeOnlyStop` returned by `decideVerdict`, and the stored fields `wouldBe`, `guardMode` and `observeOnlyStop` of `GatedVerdict`. `GatedVerdict` keeps its computed API (`guardMode`, `wouldBe`, `observeOnlyStop`, `stoppedInObserve`, `stoppedInEveryMode`, `shown`, `observeOverrode`) and its `init(result:)`, so RVCLI does not change.
- **Bool fields inside `Posture`**: `floorsWouldBe` and `floorRaised` become named enums.

Out of scope:
- **Merging `perform` (G:1498) and `performBounded` (G:1569)**. Research found real behavioural differences: audit-first two-pass ordering, a mid-way early return on escalation, overrides never written, `keepCopy` dropped, and Bool vs `BoundedRecord` results. They stay separate.
- **The Policy gate, grant spending, `policyFinish`, `askRanWithWayBack` and `HookDeadline` checks**. They stay where they are, on the task.
- **`JudgeGate.swift` internals.**

Audience: implementer and reviewer agents.

## 2. Definitions

- **Configured mode**: `gathered.guardMode`, the guard mode the inputs read.
- **Effective mode**: the configured mode, except that it becomes `.enforce` when `ObserveFloor.rule` returns `.enforce` under a configured `.observe`.
- **Door**: `private enum Door` (G:805): `.file(FileToolAction)` or `.shell(EvaluationRequest, inputs:, isPeek:)`.
- **Stop list**: `inputs.stops`, `.lean` or `.full` (EvaluationInputs.swift:83).
- **Lean candidate**: a shell door under configured `.enforce` with `.lean` stops. It becomes the lean tier only if `leanWatched` confirms it, which needs the script screen and the judge.
- **Floor raise**: the observe floor turned an allow into a non-allow: `evaluated.decision == .allow && floored.decision != .allow` (G:883).
- **Packs-only would-be**: `floorsWouldBe == true` today. The would-be is the answer enforce gives without the judge.

## 3. Requirements, Constraints & Guidelines

- **REQ-001**: Add an internal `enum PostureRoute` with exactly these tiers:
  - `fileObserve`
  - `fileEnforce`
  - `shellObservePacksOnly` (judge disabled)
  - `shellObserveShadow`
  - `shellObserveJudge`
  - `shellLeanCandidate`
  - `shellEnforce`
- **REQ-002**: Add `static func of(configured: GuardMode, effective: GuardMode, door: DoorKind, judgeEnabled: Bool, judgeShadow: Bool, stops: StopList) -> PostureRoute`. It is pure and total over its inputs: no I/O, no task-locals, no clock. `DoorKind` is `.file` / `.shell`. The lean candidate is chosen only when `configured == .enforce` (not `effective`), as G:940 does today. Under observe with a floor raise, lean must not apply.
- **REQ-003**: `posture(...)` keeps its current order:
  1. Observe floor.
  2. `stopTierSegment` substitution and its early return under effective enforce.
  3. Route.
  4. Per-route shell steps.

  For `shellLeanCandidate` it calls `leanWatched`. If that returns nil, it continues exactly as `shellEnforce` does. The judge-log append that `leanWatched` makes before returning nil must still happen; it happens today.
- **REQ-004**: In `Posture`, replace `floorsWouldBe: Bool` with `enum WouldBeBasis { case judged, packsOnly }`, and replace `floorRaised: Bool` with `enum FloorEffect { case none, raised }`. Field semantics are unchanged.
- **REQ-005**: Add `package enum Disposition: Sendable, Equatable`:
  - `.enforced`: the configured mode was enforce.
  - `.observed(wouldBe: GatedVerdict.WouldBe?)`: the configured mode was observe, and the observe branch decided. `wouldBe` is nil when no preview ran.
  - `.observeFloored(FloorEffect)`: the configured mode was observe, but the enforce branch decided. `.raised` maps today's `observeOnlyStop == true`.
  - `.leanWatched(wouldBe: GatedVerdict.WouldBe?)`: the configured mode was enforce, but a confirmed lean cut (`leanWatched`) returned the observe-shaped posture. It reads back as `guardMode .enforce`, `wouldBe` = payload, `observeOnlyStop` false. Added 2026-12-10 during T2: the three cases above cannot carry `(enforce, wouldBe, false)`, which `decideVerdict` produces today (LeanStopsTests.cutRuns pins it). `FloorEffect` is `package` because `Disposition` carries it. Types may live in a new `Sources/RVService/Disposition.swift` (file-lines ratchet).
- **REQ-006**: `decideVerdict` returns a struct `Decided { result, effects, disposition }` in place of the 5-field tuple. Every early return maps to the disposition the old tuple meant:
  - The observe returns at G:672 and G:688 become `.observed`.
  - The ask-ran return becomes `.observeFloored(.none)` under configured observe, otherwise `.enforced`.
  - The final return at G:737 becomes `.observeFloored(observeOnlyStop ? .raised : .none)` under configured observe, otherwise `.enforced`.
- **REQ-007**: `GatedVerdict` stores `result` and `disposition`. Its computed properties return exactly what the stored fields returned before:
  - `guardMode`: `.enforce` for `.enforced`, `.observe` otherwise.
  - `wouldBe`: the payload of `.observed`, nil otherwise.
  - `observeOnlyStop`: true only for `.observeFloored(.raised)`.

  `init(result:)` defaults to `.enforced`. The existing 4-argument init is replaced by `init(result:disposition:)`. RVCLI only uses `init(result:)` (CommandRun.swift:196); confirm this before removing the old init.
- **SEC-001**: No verdict changes. A deny becoming an allow is a blocking defect. Run the main-vs-head differential verdict check (see Section 6) before the T2 PR is marked ready.
- **SEC-002**: These must not move:
  - The order constraints documented at G:603-613 (script and judge before the Policy gate; the gate and every `HookDeadline` check stay on the task, outside `JudgeOffload.run`).
  - The inline grant spend.
  - Effect order in `[GatedEffect]`.
- **CON-001**: Swift 6.4. All new types are internal to RVService, except `Disposition`, which is `package` because `GatedVerdict` is `package`. No public API change.
- **CON-002**: Spec-named symbols (`PostureRoute`, `Disposition`, `Decided`, `WouldBeBasis`, `FloorEffect`, `DoorKind`) are constraints. Report a bad name; don't silently rename it.
- **CON-003**: Do not touch the gate files unless a ticket names them. Land in a window with no other open PR on `GatedEvaluate.swift`, `JudgeGate.swift` or `ObserveFloor.swift`. Check `gh pr list` before starting each ticket.
- **GUD-001**: Put `PostureRoute` in its own file (`Sources/RVService/PostureRoute.swift`), so `GatedEvaluate.swift` shrinks rather than grows.
- **PAT-001**: Route-table tests use Swift Testing `@Test(arguments:)` over every combination of inputs, with the expected tier spelled out in the test table, not computed.

## 4. Interfaces & Data Contracts

```swift
// Sources/RVService/PostureRoute.swift (new, internal)
enum DoorKind: Sendable, CaseIterable { case file, shell }

enum PostureRoute: Sendable, Equatable {
    case fileObserve, fileEnforce
    case shellObservePacksOnly, shellObserveShadow, shellObserveJudge
    case shellLeanCandidate, shellEnforce

    static func of(
        configured: GuardMode, effective: GuardMode, door: DoorKind,
        judgeEnabled: Bool, judgeShadow: Bool, stops: StopList
    ) -> PostureRoute
}

// Sources/RVService/GatedEvaluate.swift
enum WouldBeBasis: Sendable { case judged, packsOnly }
package enum FloorEffect: Sendable { case none, raised }

private enum Posture {
    case observed(EvaluationResult, wouldBe: EvaluationResult, basis: WouldBeBasis)
    case enforced(EvaluationResult, floor: FloorEffect = .none)
}

package enum Disposition: Sendable, Equatable {
    case enforced
    case observed(wouldBe: GatedVerdict.WouldBe?)
    case leanWatched(wouldBe: GatedVerdict.WouldBe?)
    case observeFloored(FloorEffect)
}

struct Decided { let result: EvaluationResult; let effects: [GatedEffect]; let disposition: Disposition }
```

Expected route table. The shell observe rows assume the effective mode is observe; the judge flags matter only there.

| configured | effective | door | judge enabled | shadow | stops | route |
|---|---|---|---|---|---|---|
| observe | observe | file | any | any | any | fileObserve |
| any | enforce | file | any | any | any | fileEnforce |
| observe | observe | shell | false | any | any | shellObservePacksOnly |
| observe | observe | shell | true | true | any | shellObserveShadow |
| observe | observe | shell | true | false | any | shellObserveJudge |
| enforce | enforce | shell | any | any | lean | shellLeanCandidate |
| enforce | enforce | shell | any | any | full | shellEnforce |
| observe | enforce (floor) | shell | any | any | any | shellEnforce |

`configured == .enforce, effective == .observe` cannot happen. `of` maps it to the enforce side (the fail-closed reading). A test pins this.

Callers to update for `Decided`:
- `gatedVerdict` (G:512)
- `decide(...)` (G:549)
- `LocalHookDecider.swift:269`
- `StopVoiceLive.swift:89` (reads `wouldBe?.result.decision`)
- `Tests/RVServiceTests/SaferCommandModeTests.swift:92`

## 5. Acceptance Criteria

- **AC-001**: Given every combination of `PostureRoute.of` inputs, when it is evaluated, then it returns the tier in the table above (exhaustive `@Test(arguments:)`, 2×2×2×2×2×2 = 64 cases, impossible ones included).
- **AC-002**: Given configured observe with a floor raise on a shell door with lean stops, when routed, then the route is `shellEnforce`, never `shellLeanCandidate`.
- **AC-003**: Given the existing RVServiceTests suites, when run on T1 and T2, then they pass with no expectation edited. Watch these suites in particular: GatedEvaluateTests, GatedEffectTests, GateAuditTests, LeanStopsTests, Observe*, EvaluationInputsTests, SaferCommandModeTests, UndoHookPointTests, LocalHook*, JudgeGateTests. Known local baseline: the whole-target run can die with SIGPIPE on this Mac. Run the suites with `--filter` per suite.
- **AC-004**: Given each value combination of the old `(guardMode, wouldBe, observeOnlyStop)` that `decideVerdict` can produce, when mapped to `Disposition` and read back through `GatedVerdict`'s computed properties, then every property, including `stoppedInObserve`, `stoppedInEveryMode`, `shown` and `observeOverrode`, equals the old value (table test).
- **AC-005**: Given the differential harness over about 1000 everyday commands, in repo and no-repo modes, under both observe and enforce configurations, when main and the T2 head are compared, then verdicts and `GatedVerdict` dispositions are identical (zero diffs of any kind).
- **AC-006**: RVCLI compiles and its CheckCommand, TryCommand and CommandRun tests pass unchanged.

## 5b. Tickets (task graph)

| id | title | depends-on | exclusive-writes | acceptance | review-hint |
|---|---|---|---|---|---|
| T1 | Extract `PostureRoute` and route `posture(...)` through it | none | `Sources/RVService/PostureRoute.swift` (new), `Sources/RVService/GatedEvaluate.swift` (`posture`, `leanWatched` call site only), `Tests/RVServiceTests/PostureRouteTests.swift` (new) | AC-001, AC-002, AC-003 | ≥1500 (GatedEvaluate.swift) |
| T2 | `Disposition` replaces the decideVerdict tuple and `GatedVerdict`'s flags; Posture bools become enums | T1 | `Sources/RVService/GatedEvaluate.swift`, `Sources/RVService/LocalHookDecider.swift`, `Sources/RVService/StopVoiceLive.swift`, `Tests/RVServiceTests/SaferCommandModeTests.swift`, `Tests/RVServiceTests/DispositionTests.swift` (new) | AC-003, AC-004, AC-005, AC-006 | ≥1500 |

The tickets are serialized because both edit `GatedEvaluate.swift`. Reviews route to `swift-adversarial-pr-review` (largest changed file ≥1500 LOC), with a gate-composition pass: check each fail-closed path on main against the head, not only within the diff.

## 6. Test Automation Strategy

- **Test Levels**:
  - Unit: the route table and the disposition mapping.
  - Existing suite: RVServiceTests suites listed in AC-003.
  - Differential: a throwaway harness, never committed, that runs both trees over the same command list.
- **Frameworks**: Swift Testing.
- **Differential harness**:
  - Build origin/main and the T2 head in separate worktrees, one after the other (disk and CPU limits on this Mac).
  - Add a throwaway test that runs `GatedEvaluate.peekVerdict` (shell door) over about 1000 everyday dev commands, in repo and no-repo cwd. Run it once under observe and once under enforce guard config, with the judge disabled for determinism.
  - Emit `(command, mode, decision, disposition-derived fields)` as JSON lines and diff them.
  - Run it with one Sonnet agent at high effort.
- **Test Data Management**: fixed `now`, no home (`EvaluationInputs` with `store: .gather(home: nil, cwd: nil)`), as GatedEvaluateTests already does.
- **CI/CD Integration**: existing macOS and Linux gates. Linux CI timing flakes listed in project memory are baseline.
- **Coverage Requirements**: every `PostureRoute` case is reached by an existing behavioural test, not only by the table. Name one per case in the PR body.

## 7. Rationale & Context

- The tier choice depends only on values, but today it is braided with judge inference and the script screen. A pure route makes the mode × door × judge × stops matrix a table that can be read, tested and extended. A new tier becomes a new case that the compiler forces every switch to handle.
- Lean cannot be a pure tier: it needs the script screen and judge outcome (`leanWatched`, G:1002-1029). Hence the two-stage shape, a pure "lean candidate" followed by an effectful confirmation.
- The flag set `(guardMode, wouldBe?, observeOnlyStop)` allows combinations the code never produces, such as `.enforce` with `observeOnlyStop == true`, or a `wouldBe` alongside `observeOnlyStop`. Making `Disposition` the stored field removes them, while computed properties keep RVCLI unchanged.
- Merging `perform` and `performBounded` was dropped after research: their ordering and drop policies differ on purpose (the bounded one runs when rvd is unreachable from the hook-local path).

## 8. Dependencies & External Integrations

### Technology Platform Dependencies
- **PLT-001**: Swift 6.4 toolchain, macOS and Linux.

### Infrastructure Dependencies
- **INF-001**: The judge (`any JudgePort`) and its process-global `JudgeRuntime` statics. Unchanged; the differential run disables the judge.

## 9. Examples & Edge Cases

```swift
// Floor raise under observe: lean never applies.
#expect(PostureRoute.of(configured: .observe, effective: .enforce, door: .shell,
                        judgeEnabled: true, judgeShadow: false, stops: .lean) == .shellEnforce)

// Judge flags are irrelevant on the file door.
#expect(PostureRoute.of(configured: .observe, effective: .observe, door: .file,
                        judgeEnabled: true, judgeShadow: true, stops: .lean) == .fileObserve)

// Disposition mapping keeps the RVCLI-visible properties.
let v = GatedVerdict(result: denyResult, disposition: .observeFloored(.raised))
#expect(v.guardMode == .observe && v.wouldBe == nil && v.observeOnlyStop)
#expect(v.stoppedInObserve && !v.stoppedInEveryMode)
```

Edge cases:
- Under effective enforce, `stopTierSegment` returns early as `.enforced(stop, floor:)`, before the route is consulted. That must stay first.
- When `leanWatched` returns nil, it has already appended a judge log; the `shellEnforce` continuation must not drop or duplicate it.
- `decideFile` and `decideAgent` ignore the Posture fields; they keep compiling, with pattern updates only.

## 10. Validation Criteria

- AC-001 to AC-006 hold.
- `Scripts/preflight.sh` passes, including the file-size ratchet. `GatedEvaluate.swift` must not grow.
- The differential report (counts, zero diffs) is attached to the T2 PR body.

## 11. Related Specifications / Further Reading

- CONTEXT.md, "Guard" (Host mode, Observe floor, Observed block).
- CLAUDE.md, "Fail closed" and "Prove allow/deny in RVEngineTests / RVCorpusTests".
- Decision report: swift-functional-evolution-rv-20261209-234331.html (candidate 02).
- Companion spec: spec-architecture-admitted-secret-reads.md (no shared files).
