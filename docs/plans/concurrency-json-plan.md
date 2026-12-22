# rv: one concurrency style and one typed JSON (migration plan)

Status: approved 2026-12-12 with every recommendation in §8. Stage 0 (C0 + J0 ratchets) is implemented by `Scripts/agent-rules.py` checks `concurrency-style`, `unsafe-kept`, `untyped-json` and `one-json-type`. Stage C1 is implemented: `DiskImageResultSlot` and the `diskImageValue…` helpers in `DiskImageClockedSyscalls.swift` removed 30 holders (96 → 66). Five holders in the C1 files wrap handles that are not Sendable (`DIR*` in `DiskImageDirectoryEnumeration`, the `FileManager` enumerator in `IsolationApply`) and move to C2. Stage C2 is implemented: `RVDomain/SharedState.swift` adds `Locked<Value>` (a shared `Mutex`) and `OneShot<Value>` (first value wins, waited on with a deadline); preflight's `value-types` and `core-imports` list them (Chris chose RVDomain over an `RVSync` target, 13 Dec 2026). The 17 remaining holders are gone (66 → 48 with the park helper below): the `DIR*` crosses the clocked worker as its address, like a descriptor number; the alias walk makes and uses its enumerator on the worker, so `diskImageRetainAcrossPark` and `DiskImageParkedObject` had no production caller left and were deleted; rvd's re-arm timer is held by its own handler; `Process` is `Sendable` and is held directly. `box-class` is at 0, so the ratchet is now a ban. J1 has started: `JSONSpellingParser`, `JSONSpellingValue` and `JSONExactInteger` moved from RVPolicy to RVDomain (13 Dec 2026), so `one-json-type` is at 1 (RVMCP's ordered `JSONValue`). The rest of J1, merging RVMCP's ordered tree into `RVDomain.JSONValue` with `.number` keeping its spelling, changes the RVScan `Codable` output and every `.number(Double)` reader, so it stays its own PR. Two small differences from main, both benign: `diskImageSameDevice` no longer runs the second `stat` when the first fails or stops (the answer was already `false`), and a value stored just before a stop goes to `abandoned` on a background queue instead of a holder's `deinit` on the worker. Counts were taken with grep from the repo at `56652b9` (main, 12 Dec 2026, one merge after the review commit `6bbb6cf`). Anything marked *(inferred)* was not checked by running code. Swift was not built for this plan. Every `@unchecked Sendable` site is classified in [`concurrency-json-sites.tsv`](concurrency-json-sites.tsv).

## 1. Where we are

### 1.1 Concurrency: three styles at once

| Style | Count in `Sources/` | Where most of them are |
|---|---|---|
| `Mutex<…>` (Synchronization) | 117 | RVIsolation 45, RVService 29, RVMCP 8 |
| `Atomic<…>` | 7 | |
| `actor` declarations | 20 | RVService 13, RVPolicy 3 |
| `NSLock()` | 35 | RVIsolation 20, RVWorkspaceTUI 5 |
| `NSCondition` | 7 | RVMCP outbox, RuntimeTerminal, EventBoard, streaming exchange |
| `DispatchQueue` | 55 | RVIsolation, RVService, RVCLI, RVJudgePool |
| `DispatchSemaphore` / `DispatchSource` | 48 / 31 | |
| `@unchecked Sendable` | **96** | RVIsolation 65, RVMCP 8, RVService 6 |
| `nonisolated(unsafe)` | 17 | 14 are signal-handler statics; 3 in `SetupFlow` |
| `@preconcurrency` | 16 | 15 are `@preconcurrency import XPC` |

The 96 `@unchecked Sendable` sites fall into five groups:

| Group | Sites | What it is | Example |
|---|---|---|---|
| **A. Out-parameter holders** | 46 | A class whose only job is to carry a result out of a `@Sendable` closure that runs on a worker thread. 27 are declared inside a function, 19 at file scope. **35 of them are in 12 files that wrap a syscall in the disk-image clock** (`diskImagePerformWithinCopyClock` / `…CancelClock` / `diskImageWaitForStat`), which only accept `() -> Bool`. | `DiskImageClockedSyscalls.swift:196` `final class Box { var status = stat(); var found = false }` |
| **B. Lock-guarded state** | 28 | A long-lived class whose mutable fields are guarded by `NSLock`, a serial `DispatchQueue`, or an existing `Mutex` next to other `var`s. | `SecretLaunchBroker`, `EgressProxy`, `MCPGatewayRuntime`, `WorkspaceTUIModel`, `URLSessionStreamingBudget` |
| **C. Blocking condition waits** | 5 | Producer/consumer with `NSCondition.wait`, called from synchronous code. | `MCPOutbox`, `MCPBacklog`, `EventBoard`, `RuntimeTerminal`, `URLSessionStreamingExchange` |
| **D. Objective-C delegates** | 6 | `NSObject` subclasses that `URLSession` or `UNUserNotificationCenter` call back on their own queues. | `NoRedirects` ×2, `URLSessionStreamingDelegate`, `MCPRemoteUpstream`, `MCPBoundedOneShot`, `UnlockBannerRouter` |
| **E. Needed, keep with a reason** | 11 | Wrappers around OS handles the SDK does not mark `Sendable`. | 4 `xpc_object_t` holders, `ICUCompiledPattern`, `ProfileCompiler`, `DiskImageParkedObject` (deleted in C2), 2 `ReadSource`, 2 `MLModel` judges |

Preflight already has the machinery to hold the line: `Scripts/agent-rules.py` `unsafe-concurrency` (every hatch needs an invariant comment) and `unsafe-total` (caps per kind: `unchecked-sendable 96`, `nonisolated-unsafe 17`, `preconcurrency 16`, only goes down). Nothing yet stops a new `NSLock` or a new `DispatchQueue` used as a lock.

RVIPC itself has no `@unchecked Sendable` and no `[String: Any]`.

### 1.2 JSON: three value types and 218 untyped sites

There is not one typed JSON type today. There are three:

| Type | Module | Numbers | Object order | Duplicate keys | Writer |
|---|---|---|---|---|---|
| `JSONValue` | RVDomain (156 lines) | `Double`; integers above 2^53 decode as `.string` | lost (`[String: JSONValue]`) | `JSONDecoder` rules | `Codable` |
| `JSONSpellingValue` + `JSONSpellingParser` | RVPolicy (327 lines) | source spelling kept | kept | rejected | none |
| `JSONValue` + `JSONObject` | RVMCP (213 lines) | source spelling kept | kept | rejected (wraps the RVPolicy parser) | compact and pretty, lenient JSONC parse |

The RVMCP one is the one the rest of the codebase needed: it was built for rewriting host configs in place. It is stuck in RVMCP, which RVIsolation does not depend on, so RVIsolation's box-home code fell back to `JSONSerialization`.

`[String: Any]` sites (218 in 47 files, plus 75 `JSONSerialization` uses in 43 files) fall into four groups. Per-file counts were summed by hand from grep.

| Group | Sites | Files | What it is |
|---|---|---|---|
| **H. Host config rewrites** | 88 | `BoxOpenCodeHome` 29, `BoxHomeStaging` 18, `BoxPluginMarketplaces` 9, `BoxMCPBridge` 8, `BoxPiHome` 8, `BoxTurnHooks` 6, `BoxAgentLaunchPlan` 5, `BoxMCPStandIns` 4, `BoxHomeSecretMask` 1 | rv reads an agent's own config (OpenCode, Pi, Claude settings, MCP servers) and writes a staged copy into the box. Unknown keys must survive. |
| **O. rv-owned documents** | 50 | `SecretStore` 12, `AuditOCSF` 9, `CustomPack` 4, `EgressCommand` 4, `PacksCommand` 3, `FineTunedConfig` 3, `AuditLedger` 3, `JudgeGate` 2, `rv-judge` 2, and 1 each in 8 more | Files and lines rv itself writes and reads. Fixed schemas. |
| **T. Third-party reads** | 36 | `CodexChatGPTLogin` 9, `SecretProviders` 5, `HookProofWire` 4, `LayaTokenizer` 4, `OpenCodeRunReceipt` 4, `SecretOAuth` 3, `LoginPiSignIn` 2, and 1 each in 5 more | Token responses, auth files, hook outputs, `package.json`. Read-only, tolerant. |
| **P. Apple-framework dictionaries** | 43 | `ApprovalKeychain` 22, `WorkspaceLeftovers` 5, `KeychainReader` 3, `DoctorInstallProbes` 3, `SecretStore` 2, `DoctorMoreProbes` 2, `WorkspaceTidyScan` 2, `WorkspacePeerAuthenticator` 2, `ConnectCommand` 1, `AuditForwardInstall` 1 | Keychain queries, `SecCode` info, property lists (`hdiutil`, launchd). Not JSON. |
| | 1 | `RVDomain/JSONValue.swift` | A doc comment. |

Two findings came out of the inventory:

- **Darwin and Linux read the same JSON differently.** `RVDomain/JSONDuplicateKeys.swift` already documents it: Darwin `JSONSerialization` keeps the first duplicate key and swift-corelibs keeps the last. Every `JSONSerialization` read of a file a user or agent controls can therefore see a different value on the two platforms. The spelling parser rejects duplicates on both.
- **A config that fails to parse becomes `{}`.** Six box-home reads do `(try? JSONSerialization.jsonObject(…)) as? [String: Any] ?? [:]` (`BoxAgentLaunchPlan:346`, `BoxPiHome:97`, `BoxOpenCodeHome:257`, `BoxMCPStandIns:49,58`, `BoxTurnHooks:26`). A JSONC file with a comment, or a duplicate key on Linux, is read as an empty config. Whether that is the right outcome is a separate question for Chris. The migration keeps today's behaviour but makes it an explicit, named branch, so it can be found and changed in its own PR.

## 2. Target patterns (Swift 6.4)

All of these are already in the toolchain the repo pins (`swift-tools-version: 6.4`, `swiftLanguageModes: [.v6]`, `Mutex` is used 117 times).

**P1. Return the value, don't box it.** A `@Sendable` closure that produces a result returns it. The clocked-syscall helpers become generic:

```swift
// before: 35 boxes ride on this signature
func diskImagePerformWithinCopyClock(_ body: @escaping @Sendable () -> Bool) -> Bool?

// after: nil still means "the clock stopped first"
func diskImagePerformWithinCopyClock<T: Sendable>(
    _ body: @escaping @Sendable () -> T,
    abandoned: @escaping @Sendable (T) -> Void = { _ in }   // runs if the result arrives after the caller left, e.g. close(fd)
) -> T?
```

`DiskImageSyscallPool` keeps the late result in its own `Mutex` slot and runs `abandoned` on it. That replaces the hand-written `DiskImageOpenedFD` / `DiskImageReadBox` lock dance. `stat`, `Int32`, `[UInt8]` and `String` are already `Sendable`.

**P2. `Mutex<State>` for synchronous shared state.** One `Mutex` around one `State` struct, stored as `let`. Then the class is a checked `Sendable`, with no `@unchecked`:

```swift
// before (RVIsolation/GatewayOutsiderAudit.swift:16, abridged)
final class GatewayOutsiderAudit: @unchecked Sendable {
    private let lock = NSLock()
    private var written: DispatchTime?
    private var leftOut = 0
    private var last: SecretUseRecord?
    private var gap = GatewayOutsiderAudit.interval
    private var drained = false
    func admit(_ record: SecretUseRecord, at now: DispatchTime = .now()) -> SecretUseRecord? {
        lock.withLock { … }
    }
}
// after
final class GatewayOutsiderAudit: Sendable {
    private struct State {
        var written: DispatchTime?
        var leftOut = 0
        var last: SecretUseRecord?
        var gap = GatewayOutsiderAudit.interval
        var drained = false
    }
    private let state = Mutex(State())
    func admit(_ record: SecretUseRecord, at now: DispatchTime = .now()) -> SecretUseRecord? {
        state.withLock { s in … }   // same body, fields read through `s`
    }
}
```

**P3. `Atomic` for flags and counters**, including signal-handler flags (`Atomic<Int32>` is lock-free, which is what a signal handler needs; `sig_atomic_t` statics can move to it).

**P4. `actor` only where the state is owned by async code.** In rv, most callers of the B-group classes are synchronous: syscall workers, XPC handlers and PTY loops. Turning those into actors would push `await` and hops into blocking paths. An actor is right only when every caller already awaits. Candidates *(inferred)*: `MCPGatewayRuntime`, `EgressBinaryPinCache`. Everything else uses P2.

**P5. `sending` instead of `nonisolated(unsafe) let`.** Region-based isolation lets a non-`Sendable` value move into a task once. `SetupFlow.swift:121-123` captures `self`, `env` and `clock` as `nonisolated(unsafe)`; a `sending` parameter, or a `Sendable` `SetupFlow`, removes all three.

**P6. One audited blocking primitive.** `Synchronization` has no condition variable. The five `NSCondition` classes become one small type, `BlockingMailbox<Element: Sendable>` (`put`, `take(until:)`, `close`). It is the only place `NSCondition` remains, and it carries the one `@unchecked Sendable` that the C-group needs, with its invariant written next to it. Where the consumer is already async, use `AsyncStream` instead.

**P7. Objective-C delegates are checked too.** A `final class X: NSObject, URLSessionDataDelegate, Sendable` compiles when every stored property is a `let` of a `Sendable` type. Put the mutable part in a `Mutex`. `NoRedirects` has no state at all and needs nothing else.

**P8. One JSON tree, three ways to use it.**
- *Editing a document rv does not own* (H): parse into the ordered, spelling-preserving `JSONValue`, change the keys rv owns, write it back. Unknown keys, order and number spelling survive.
- *Documents rv owns* (O): `Codable` structs with explicit `CodingKeys`, written through one encoder factory, the same way `IPCJSON` already does it for the wire.
- *Reading a third party* (T): `Decodable` structs that ignore unknown keys, or `JSONValue` lookups when the shape varies.
- *Apple APIs* (P): property lists go through `PropertyListDecoder` into `Decodable` structs. Keychain and `SecCode` dictionaries stay `[String: Any]` because the API is `CFDictionary`, but they are built in one `KeychainQuery` type instead of 30 literals.

Swift 6.4 additions worth using as code is touched, not as their own stage: `async` work in `defer` for teardown in async code, and explicit non-`Sendable` (`~Sendable`) to state that a handle such as an open file descriptor holder must not cross threads (see Kodeco's [What's new in Swift 6.4](https://www.kodeco.com/53754585-what-s-new-in-swift-6-4) and Apple's [What's new in Swift](https://developer.apple.com/wwdc26/guides/swift/)).

## 3. Stages

Each stage is one PR (C3 and J2 may each be two). Concurrency and JSON can run in parallel because they touch different files, except where noted. Every stage keeps the verdict and wire tripwires green: `RVIPCTests` (IPC golden frames, vocabulary goldens, `SDKVectorTests`), `sdk/python/tests/test_vectors.py`, `Sources/rv-c/tests/evaluation_route_vectors.tsv`, `RVScanTests/ScanGoldenTests`, and `RVCorpusTests`.

### Concurrency

| Stage | Sites | `@unchecked` after | What changes | Risk | CI enforcement |
|---|---|---|---|---|---|
| **C0. Guardrails** | 0 | 96 | Add `Scripts/agent-rules/unsafe-kept.txt`: each of the 11 E-group sites with its reason. Add ratchets `nslock` (NSLock + NSCondition + NSRecursiveLock, cap 42), `dispatch-as-lock` (`queue.sync {` touching stored state, cap = today's count *(to measure)*), and `box-class` (a class named `*Box`/`*Holder` with `@unchecked`, cap 46). Add a nightly `swift test --sanitize=thread` job for RVIsolationTests, RVMCPTests and RVServiceTests (never a PR gate, like the mutation job). | None. No source change. TSan may report existing races; those get issues, not suppressions. | New rules in `agent-rules.py`, run by `preflight.sh`. |
| **C1. Clocked syscalls return values** | 35 A-group sites in 12 files (DiskImage*, Workspace*, IsolationApply, SeatbeltProfile) | 61 | P1. Make the clock helpers and `DiskImageSyscallPool.submit` generic over `T: Sendable` with an `abandoned` cleanup. Delete the local boxes. | **Fail-closed timing.** `nil` must still mean "stopped", a late fd must still be closed, and a quarantined worker must still not get new work. Add tests: late fd is closed exactly once; a stopped call never reads a half-written `stat`. This is T2 territory (the box), so L3 on a Mac. | `box-class` cap 46→11. `unsafe-total` lowered with `--rebaseline`. |
| **C2. Remaining holders** | 11 A-group (`GatewaySlot`, `TimerSlot`, `ResultBox`, `Collector`, `WalkErrors`, `WalkFailure`, `PendingCaptureBox`, `LockedData`, `Held`, `PasteboardStamp`, `XattrCopyTrace`) | 50 | Return values from enumerator callbacks; `Mutex` for the rest; a tiny `OneShot<T>` (a `Mutex<T?>` plus a `DispatchSemaphore`, checked `Sendable`) for the three one-shot slots. | Low. `TimerSlot` is in rvd's process loop; keep its cancel order. | `box-class` cap → 0 and the rule becomes a hard ban. |
| **C3. State classes on `Mutex`** | 28 B-group | 22 | P2 for 26 of them, P4 (actor) for at most 2 after checking callers. Removes about 27 `NSLock`s and the serial queues used as locks. | **Lock order and re-entrancy.** `NSLock` is not re-entrant either, so behaviour should match, but a `withLock` body must not call out to code that takes another lock. Review each class for callbacks under the lock. RVWorkspaceTUI and RVMCP classes are user-visible (TTY, MCP), so T1 proof. | `nslock` cap → 15 (the C and D groups). `dispatch-as-lock` → 0. |
| **C4. Conditions and delegates** | 5 C-group, 6 D-group | 12 | P6: `BlockingMailbox` replaces the 5 `NSCondition` classes (1 audited `@unchecked` inside it). P7 for the 6 delegates. | **Shutdown.** `MCPOutbox`/`MCPBacklog` drain on close; `close` must wake every waiter. `RuntimeTerminal` is the box PTY. Covered by RVMCPTests' shutdown suites and the `LiveEventFeed` time limits *(inferred)*. | `nslock` cap → 1 (inside `BlockingMailbox`). |
| **C5. Keep list and leftovers** | 11 E-group, 17 `nonisolated(unsafe)`, 16 `@preconcurrency` | 12 or fewer | Fold the 4 `xpc_object_t` holders into `RVXPC.XPCHeld` where the module graph allows. P5 for `SetupFlow` (−3 `nonisolated(unsafe)`), P3 for the two `sig_atomic_t` flags (−2). Every remaining hatch is listed in `unsafe-kept.txt` and the `unsafe-concurrency` rule rejects any hatch not listed there. | Low. | `unsafe-total`: unchecked-sendable ≤ 12, nonisolated-unsafe ≤ 12, preconcurrency 16 (until the XPC SDK is annotated). |

**Sites that stay, with their reasons** (written next to each site in C5):

| Site | Reason |
|---|---|
| `RVXPC/XPCHeld`, `JudgePoolHeld`, `CustodianHeld`, `CustodianXPCHeld` | `xpc_object_t` is reference-counted and thread-safe, but the SDK does not mark it `Sendable`. Same reason as the 15 `@preconcurrency import XPC`. Aim to fold into one. |
| `RVEngine/ICUCompiledPattern` | Wraps an immutable `NSRegularExpression`, which Apple documents as safe to share. swift-corelibs on Linux does not mark it `Sendable`. RVEngine is in the shell-parse thread's area, so this plan does not touch it. |
| `RVMCP/MCPSandbox.ProfileCompiler` | Two `@convention(c)` function pointers loaded once by `dlsym`. Already has its invariant comment. |
| ~~`DiskImageParkedObject`~~ | Deleted in C2: once the alias walk kept its enumerator on the worker, nothing parked objects any more. |
| `UnixSocketListener.ReadSource`, `UnixFrameTransport.ReadSource` | `DispatchSourceRead` is a thread-safe handle and is only used under the owner's `Mutex`. |
| `LayaCoreMLJudge`, `FineTunedJudge` | `MLModel` is not marked `Sendable`; the judges load once and predict from one worker *(inferred; check before C5)*. If predictions can overlap, wrap the model in a `Mutex` instead. |
| `BlockingMailbox` (new) | The one place `NSCondition` is used; the invariant is that every field is touched only while the condition's lock is held. |
| 14 signal-handler statics in `HiddenLinePrompt` and `LocalTerminalMode` (`nonisolated(unsafe)`) | A signal handler cannot take a lock. Only the two `sig_atomic_t` flags can move to `Atomic`; the saved `termios` and `sigaction` values stay. |

### JSON

| Stage | Sites | `[String: Any]` after | What changes | Risk | CI enforcement |
|---|---|---|---|---|---|
| **J0. Goldens first** | 0 | 218 | Snapshot the bytes every changed emitter writes today, on macOS and Linux: `AuditOCSF.jsonLine`, `JudgeGate` config write, the `SecretStore` document, `HostAdapterString.escape`, and each box-home staged config for a set of fixture inputs (including JSONC, duplicate keys, a number above 2^53, non-ASCII keys). Where the two platforms already differ, the golden records both. Add ratchet `untyped-json` (per file: `[String: Any]`, `[[String: Any]]`, `JSONSerialization`, `as? [Any]`; only goes down) and `one-json-type` (no `enum JSONValue`/`JSONSpellingValue` outside RVDomain; starts with 2 allowed). | None. | `agent-rules.py`, run by `preflight.sh`. |
| **J1. One JSON tree in RVDomain** | 0 call sites; 3 types → 1 | 218 | Move `JSONSpellingParser` (imports only Foundation and RVDomain, so `core-purity` allows it) and RVMCP's ordered `JSONValue`, `JSONObject` and writer down into RVDomain. Merge with `RVDomain.JSONValue`: `.number` keeps its spelling, objects keep order, and the existing accessors (`.int`, `.double`, `.string`, `subscript`) keep their names so the 7 modules that read it still compile. RVMCP and RVPolicy drop their copies. | **Public API and scan output.** `RVScan` encodes `JSONValue` into scan JSON (11 uses), so `Codable` output must stay byte-identical (`ScanGoldenTests`, `scan-golden.json`). The documented 2^53 fallback changes from `.string("…")` to `.number("…")`; every `.string` read of a numeric field must be checked. **Collision:** the shell-parse thread adds `Sources/RVDomain/ShellSyntax/`. No shared files, but both land in RVDomain; keep J1 out of the same week as its S0/S1, or rebase. | `one-json-type` cap → 0. |
| **J2. Host config rewrites** | 88 H-group, 9 files | 130 | P8 "editing". Parse with `JSONValue.parse(lenient:)` (JSONC where the host allows it, such as OpenCode), edit keys through the ordered tree, write with the shared writer. The six `?? [:]` reads become an explicit `.unreadable` branch that keeps today's outcome. | **The box's view of the agent's config.** Hooks, MCP servers and secret masks are staged from these files, so a misread changes what runs in the box (T2). Behaviour changes on purpose in three places, each called out in the PR: key order is now kept, duplicate keys are refused on both platforms instead of first-wins/last-wins, and JSONC comments now parse instead of reading as `{}`. Fixture goldens from J0 show each diff. | `untyped-json` lowered per file. |
| **J3. rv-owned documents** | 50 O-group | 80 | P8 "owned": `Codable` structs, one encoder factory per format (sorted keys where the file used `.sortedKeys` today). | **Byte compatibility of persisted and exported data.** `AuditOCSF.jsonLine` goes to a SIEM and must stay identical (the OCSF `uid` already hashes `JSONEncoder` output and does not change). `SecretStore` and custom packs must still read files written by older versions; add round-trip tests from real older files. The audit hash chain (`AuditChain`) hashes raw line bytes, not re-serialized objects, so re-encoding is not involved. | `untyped-json` lowered. |
| **J4. Third-party reads** | 36 T-group | 44 | `Decodable` structs that ignore unknown keys, or `JSONValue` lookups. | A missing or mistyped field must land on the same error branch as today (fail closed for tokens and hook outputs). `HookProofWire` and `HostAdapterString` are hook-facing; `StopShapeGoldenTests` and `HostAdapterResourcesTests` must stay green. **Collision:** `PackageScriptGate.swift:801` is in the shell-parse plan's stage 7 area; change only the one `package.json` read, or leave it to that thread. | `untyped-json` lowered. |
| **J5. Apple dictionaries** | 43 P-group | about 28 | Property lists (`hdiutil` info, launchd, `ConnectCommand`, Doctor probes, about 15 sites) go through `PropertyListDecoder`. Keychain and `SecCode` dictionaries move behind one `KeychainQuery` type. | Keychain attribute spelling (`kSec…` constants) must not change; a wrong attribute makes an item invisible, not an error. macOS only (L3). | `untyped-json` frozen at the `KeychainQuery`/`SecCode` files, listed with a reason. `JSONSerialization` cap 0. |

## 4. Count bars (end of each stage)

| After | `@unchecked Sendable` | `NSLock` + `NSCondition` | `nonisolated(unsafe)` | `[String: Any]` | `JSONSerialization` | JSON value types |
|---|---|---|---|---|---|---|
| Today | 96 | 42 | 17 | 218 | 75 | 3 |
| C1 / J1 | 61 | 42 | 17 | 218 | 75 | 1 |
| C2 / J2 | 50 | 40 *(inferred)* | 17 | 130 | about 55 | 1 |
| C3 / J3 | 22 | 15 | 17 | 80 | about 30 | 1 |
| C4 / J4 | 12 | 1 | 17 | 44 | about 10 | 1 |
| C5 / J5 | ≤ 12 | 1 | ≤ 12 | about 28 | 0 | 1 |

The `JSONSerialization` column per stage is estimated from which files each stage covers.

## 5. Wire compatibility

- **IPC frames and SDK vectors are not on the path of any site in this plan.** RVIPC has no `[String: Any]` and no `@unchecked Sendable`; it encodes through `IPCJSON` (`JSONEncoder` with `.sortedKeys`). The two `ReadSource` wrappers in RVService's socket transport are on the keep list and do not change. The golden-frame and vector suites run in every stage as tripwires, not as things expected to move.
- **XPC wire** keeps `@preconcurrency import XPC` and its `xpc_object_t` holders.
- **Outputs that are not wire but are still compared bytewise** are the real risk: OCSF lines, staged host configs, hook adapter strings, scan JSON. J0 snapshots them before anything moves.

## 6. Risks

1. **Timeout races in C1.** The current boxes let a worker write after the caller gave up; the reader never looks, so it is benign but invisible. The generic version moves that into the pool, where `abandoned` must run exactly once. This is the highest-value and highest-risk stage. Land it alone.
2. **Behaviour change hiding in a refactor (J2).** Kept order, refused duplicates and JSONC parsing are deliberate improvements, but they change what the box sees. Each is called out in the PR, shown in a fixture diff, and verified at L3/L4 per VERIFY.md (box = T2).
3. **Actors in blocking paths.** Converting a B-group class to an actor when its callers are synchronous adds hops on syscall and PTY paths. The plan defaults to `Mutex` and needs a reason for each actor.
4. **Cross-platform drift.** `JSONSerialization` behaves differently on Darwin and Linux today; moving to one parser makes the platforms agree, which is a change on at least one of them. J0 records both.
5. **Collisions with the shell-parse work.** RVDomain (J1) and `PackageScriptGate` (J4). RVEngine is not touched beyond the comment on `ICUCompiledPattern`.

## 7. What does not change

- `Decision` / `EvaluationOutcome`, corpus rows and expected values, pack JSON.
- IPC frame bytes, SDK vectors, XPC message shapes.
- `MatchingView` bytes and grant keys (shell-parse thread owns those).
- The `unsafe-concurrency` invariant-comment rule; it only gets stricter.
- Fail-closed outcomes: a stopped syscall is still `nil`/indeterminate, an unreadable token or hook output still lands on its existing error branch.

## 8. Decisions (approved 2026-12-12)

1. **One `JSONValue` or two.** Recommended: one ordered, spelling-preserving `RVDomain.JSONValue` (J1). The alternative keeps the current Double-based `JSONValue` for readers and adds the ordered one under a new name, which leaves two types to choose between.
2. **Where the shared primitives live** (`OneShot`, `BlockingMailbox`, `KeychainQuery`). Recommended: RVDomain for the first two (RVIsolation, RVService and RVMCP all need them, and CLAUDE.md puts shared types in the lower module), RVIsolation for `KeychainQuery`. The alternative is a new small `RVSync` target. Note found while implementing: preflight's `value-types` check allows no `class` in RVDomain, so the stage that adds them (C2) either lists the two classes there with a reason or falls back to `RVSync`.
3. **The `?? [:]` reads.** The plan keeps today's "unreadable config reads as empty" during J2. Whether that should become a refusal is its own change.
