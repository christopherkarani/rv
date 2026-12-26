# Swift 6.4 in rv

How rv code uses the language. Each section is one rule, why it matters
here, and a before/after taken from rv. Sections marked **checked** are
enforced by `Scripts/preflight.sh` (via `Scripts/agent-rules.py`); the
failure message links back here. The rest is judgment.

Checked rules count sites per module, and each module's count only goes
down (`Scripts/agent-rules/<check>.baseline`). Code may move between files,
so splitting a long file is fine. A failure lists the file:line of each site
in the files your branch changed. When a count drops, run
`python3 Scripts/agent-rules.py <check> --rebaseline` in the same PR; it
writes the lower cap and prints anything still over. Never raise a cap to
land a change.

## typed-throws

**Checked** (`typed-throws`: untyped `throws` in RVDomain, RVEngine,
RVHooks, RVPolicy, RVPacks; `throws(Error)` and `throws(any Error)` count as
untyped).

Declare what a function throws (SE-0413). An untyped `throws` is
`throws(any Error)`: the caller cannot switch over the failures, so it
writes `catch { … }`, and a new failure kind lands in that catch-all
without a compile error. In the decision core a catch-all is where an
error quietly becomes allow.

```swift
// Before: Sources/RVDomain/HTTPCanonical.swift
private struct HostParseError: Error {}
private func parseHost(_ authority: String) throws -> ParsedHost

// After
private func parseHost(_ authority: String) throws(HostParseError) -> ParsedHost
```

**Checked** too (`result-returns`: functions returning `Result` in
RVIsolation and the modules under it). `Result` there costs every caller a
switch whose only job is to pass the error up; `throws(E)` is one `try`, and
the catch is as exhaustive. Keep `Result` for an outcome that is stored or
handed to a closure, and turn it into a throw where it is read:

```swift
// Before: Sources/RVIsolation/BoxHomecomingScan.swift
let live: [String: BoxInodeStamp]
switch stamps(savedRoot) {
case .failure(let failure): return .failure(failure)
case .success(let value): live = value
}

// After
let live = try stamps(savedRoot)
// A Result from below, its error reworded for this caller:
let relayPorts = try BoxRelayPlan.ports(services: ports, grants: grants).mapError(Refusal.relay).get()
```

The shape to copy: `Sources/RVEngine/PatternEngine.swift`
(`compile(_:) throws(PatternCompileError)`). A closure parameter takes a
generic error, so the caller's type flows through:
`func mapAll<E: Error>(_ f: (String) throws(E) -> Int) throws(E)`.
Codable's `init(from: Decoder)` and `encode(to: Encoder)` are exempt; they
must match the protocol.

## no-swallowed-errors

**Checked** (`swallowed-errors`: `try?`, `catch { }` and
`catch { return nil }` in the same five modules, a catch that names its
error included).

`try?` turns a failure into `nil`. In the decision core, `nil` must never
reach allow (CLAUDE.md: fail closed). Catch the typed error and end in deny
or indeterminate, or keep the error next to the value. When `nil` really is
the closed answer, say why on the line or the line above with
`// swallow: <why nil is safe>`; that site is on record and not counted.
Rewriting `try?` as `do { … } catch { return nil }` does not dodge the check;
the same `// swallow:` note inside the catch puts it on record.

```swift
// Good: the nil branch is the closed one. Sources/RVHooks/CodexHostCodec.swift
guard let data = StrictHookJSON.screenedData(stdin),
      let envelope = try? JSONDecoder().decode(CodexEnvelope.self, from: data)
else { return .malformed(.unreadable) }

// Good: the error travels with the result. Sources/RVEngine/ShellPipeline/Pipeline.swift
return ParsedCommand(…, error: error)   // callers check `error` before reading segments

// Bad: the failure disappears and "no segments" reads as "nothing to stop"
let segments = (try? parseStage(tokens).get()) ?? []
```

RVEngine, RVPacks and RVPolicy are at zero: every site there was audited
and either throws its typed error, ends in the closed answer, or carries
its `// swallow:` reason. RVDomain and RVHooks still list unaudited sites.
When you touch one, check where its `nil` goes; a new site is not admitted.

## engine-regex

**Checked** (`engine-regex`: `NSRegularExpression(`, `.regularExpression`
and `try? Regex(` anywhere in the five modules, outside
`ICUPatternEngine.swift`; and every static or file-level `EngineRegex`
constant listed in `EngineRegex.catalog`).

`range(of:options: .regularExpression)` gives `nil` for a pattern that does
not compile, the same as for no match: with a typo in its pattern, the
interpreter scans' `matches(_:pattern:)` would have called a suspect program
clean. `try? NSRegularExpression(...)` leaves that reading to each caller.
Build rv's own patterns with `EngineRegex`: its queries throw
`PatternCompileError` or take the answer a broken pattern gives, and
`EngineRegexTests` compiles the catalog.

```swift
// Good: the caller names the closed answer. Sources/RVEngine/ShellPipeline/InterpreterMarkers.swift
EngineRegex(pattern).isMatched(in: code, whenBroken: true)   // "is this program suspect?"

// Good: a static pattern, compiled by EngineRegexTests via the catalog
static let shiftWord = EngineRegex(#"\bshift\b"#)

// Bad: a pattern typo reads as "not found"
text.range(of: pattern, options: .regularExpression) != nil
```

## exhaustive-verdicts

**Checked** (`verdict-default`: a `default:` arm in a switch whose cases
name `.allow`, `.deny`, `.ask` or `.indeterminate`, tuples included, in the
decision core, RVService, the isolation modules and RVMCP).

A switch over a verdict lists every case. `default:` decides today what the
*next* case means, without anyone seeing it. With every case listed, adding
a case to `Decision` is a compile error at each switch, which is the review
you want.

```swift
// Before: Sources/RVHooks/HostDenyText.swift
switch result.decision {
case .deny(let deny): …
case .indeterminate(.selfProtection): …
default:
    return self
}

// After: every remaining case, payloads included
case .allow,
     .indeterminate(.budgetExhausted), .indeterminate(.commandTooLarge), …,
     .indeterminate(.observeUnanalyzable):
    return self
```

`case .indeterminate:` with no payload pattern is still a catch-all for every
`IndeterminateReason`; spell the reasons out where a new one should be looked
at.

Do not add `@unknown default` to rv's own enums; they are not resilient and
the compiler already proves exhaustiveness.

## idioms

**Checked** (`modern-idioms`, per module over Sources and Tests).

| Kind | Instead of | Write | Why |
|---|---|---|---|
| `filter-count` | `xs.filter { $0.event == .ran }.count` | `xs.count { $0.event == .ran }` (SE-0220) | no throwaway array, says what it means |
| `expect-any-error` | `#expect(throws: (any Error).self) { … }` | `#expect(throws: ManagedPolicyError.self)` or `#expect(throws: PatternCompileError.invalidPattern(name: "x", message: m))` | a test that accepts any error passes when the code fails for the wrong reason |

`#expect(throws:)` returns the error (ST-0006), so check its payload:
`let e = #expect(throws: ManagedPolicyError.self) { … }`, then assert on `e`.

## Compiler settings

Set in `Package.swift`; the compiler is the check.

- Swift 6 language mode everywhere (`swiftLanguageModes: [.v6]`): full
  data-race checking.
- `MemberImportVisibility` (SE-0444) on every target of the root package
  (`Packages/` have their own manifests): a file sees only
  members of modules it imports itself. Without it a file compiles because
  some other file in the module imported Foundation, and moving that file
  breaks the build somewhere unrelated. If the compiler says *"not available
  due to missing import of defining module"*, add the import to that file.
  On Linux, `FoundationEssentials` members come in with `import Foundation`.
  Import a module your target lists in `dependencies`; a module that only
  arrives transitively compiles today and breaks when the graph changes.
  Two modules with the same type name (`RVMCP.JSONValue`,
  `RVDomain.JSONValue`): pick one with a module selector,
  `private typealias JSONValue = RVMCP::JSONValue` (SE-0491).
- Strict memory safety (SE-0458) on the decision core and the modules that
  were already clean (`memorySafe`, checked by `memory-safety`): an `unsafe`
  expression there needs `unsafe` and a reason.
- Warnings are errors in the decision core (`warningFree`). Silence one
  warning on one declaration with `@diagnose`, never with a module flag.
- Not yet: `ExistentialAny` (at least 230 sites in Sources need `any P`), and
  default `MainActor` / nonsending-by-default (see Concurrency).

## Concurrency (judgment)

- **Shared mutable state is `Mutex<State>`** (Synchronization), or an
  actor. Not `NSLock`, not a queue used as a lock, not an
  `@unchecked Sendable` box. Checked by `concurrency-style`,
  `unsafe-total` and `unsafe-kept`. Example:
  `Sources/RVJudgePool/ExecutableIdentity.swift`
  (`Mutex<[String: Entry]>`).
- **Return values from closures, not out-parameters.** `withLock { $0 += 1;
  return $0 }` instead of writing into a captured box.
- **Mark a type that must stay on one task `~Sendable`** (SE-0518, 6.4) when
  it is a non-public struct or enum of `Sendable` fields that the compiler
  would infer `Sendable`, such as one holding an `Int32` file descriptor or a
  pty number. It states the intent and stops a later change from sending it
  across tasks.
- **Cleanup that must run even when the task is cancelled** goes in
  `withTaskCancellationShield { … }` (SE-0504, 6.4). A cancelled task makes
  cancellation-aware cleanup bail early; for rv that can leave a permit, a
  mount or a lease behind. The shield is `@available(anyAppleOS 27.0, *)`
  and rv deploys to macOS 15, so code that ships on macOS needs
  `if #available(macOS 27, *) { await withTaskCancellationShield { … } } else { … }`,
  where the fallback does not check cancellation itself. Linux has it
  unconditionally, so a green Linux build does not prove the macOS one.
  Candidate: the permit burn after a failed consume in
  `Sources/RVService/WorkspaceOperatorCeremony.swift`.
- **Async cleanup can be a `defer`** (SE-0493, 6.4):
  `defer { await workspace.close() }` instead of repeating the close in
  every `catch`.
- **`Task { … }` result is discardable** (SE-0520, 6.4). Don't write
  `_ = Task { … }`. Prefer structured `async let` / task groups; an
  unstructured task loses cancellation and must be justified.
- **Do not turn on default `MainActor` isolation or
  `NonisolatedNonsendingByDefault`.** rvd moves work off actors on purpose
  (decided when the Swift 6.4 features were measured, December 2026). Mark a single function
  `nonisolated(nonsending)` where staying on the caller's actor is the point.

## Testing (judgment)

All tests are Swift Testing (`no-xctest`).

- `let x = try #require(optional)` instead of `x!` (checked inside an
  expectation: `test-force-unwrap`).
- A test that cannot run here says so. When the condition is known before
  the test starts, use a trait: `@Test(.enabled(if: isMac, "needs a Mac"))`.
  When it is found mid-test, call `try Test.cancel("needs a Mac")`
  (ST-0016, 6.3). A bare `return` reports a pass that proved nothing
  (VERIFY.md: a skip is a failure).
- Attach the evidence a failure needs: `Attachment.record(transcript,
  named: "BOX-01.txt")` (ST-0009).
- A path that must crash is proved with an exit test:
  `await #expect(processExitsWith: .failure) { … }` (ST-0008).
- Wall-clock limits go on the suite with `.timeLimit(.minutes(1))`, and
  timing-only tests go in `Scripts/ci-timing-tests.txt`.

## Names and memory (judgment)

- `ShellSyntax.Span` (RVDomain) shadows the standard library's `Span`
  inside `ShellSyntax`. Write `Swift::Span<UInt8>` there (module selectors,
  SE-0491, 6.3) rather than renaming either.
- New byte-scanning code reads a `Span` / `RawSpan` (`array.span`,
  `string.utf8.span`; SE-0447, SE-0456) instead of
  `withUnsafeBufferPointer`.
- `@diagnose(<Group>, as: ignored, reason: "…")` (SE-0522, 6.4) silences one
  warning on one declaration, with a reason. Use it instead of loosening a
  module's warning settings.
- Optional existentials need no parentheses: `any PatternEngine?` (SE-0521, 6.4).
- `"\(budget, default: "none")"` (SE-0477) for an optional in text.
