# Swift 6.4 in rv

How rv code uses the language. Each section is one rule, why it matters
here, and a before/after taken from rv. Sections marked **checked** are
enforced by `Scripts/preflight.sh` (via `Scripts/agent-rules.py`); the
failure message links back here. The rest is judgment.

Baselines in `Scripts/agent-rules/` only go down. When you fix a listed
site, run `python3 Scripts/agent-rules.py <check> --rebaseline` in the same
PR. Never raise a cap to land a change.

## typed-throws

**Checked** (`typed-throws`, per file in RVDomain, RVEngine, RVHooks,
RVPolicy, RVPacks; a new file there has no untyped `throws`).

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

The shape to copy: `Sources/RVEngine/PatternEngine.swift`
(`compile(_:) throws(PatternCompileError)`). A closure parameter takes a
generic error, so the caller's type flows through:
`func mapAll<E: Error>(_ f: (String) throws(E) -> Int) throws(E)`.
Codable's `init(from:)` and `encode(to:)` are exempt; they must match the
protocol.

## no-swallowed-errors

**Checked** (`swallowed-errors`, per file in RVDomain, RVEngine, RVHooks,
RVPolicy, RVPacks; a new file there has no `try?`).

`try?` turns a failure into `nil`. In the decision core, `nil` must never
reach allow (CLAUDE.md: fail closed). Catch the typed error and end in deny
or indeterminate, or keep the error next to the value.

```swift
// Good: the nil branch is the closed one. Sources/RVHooks/CodexHostCodec.swift
guard let data = StrictHookJSON.screenedData(stdin),
      let envelope = try? JSONDecoder().decode(CodexEnvelope.self, from: data)
else { return .malformed(.unreadable) }

// Good: the error is kept beside the value. Sources/RVEngine/ShellPipeline/Pipeline.swift
unwrapped: try? unwrapped.get(),
segments: (try? segments.get()) ?? [],
error: error            // the stage error travels with the result

// Bad: the failure disappears and "no segments" reads as "nothing to stop"
let segments = (try? parseStage(tokens).get()) ?? []
```

The listed sites predate the rule and were not each audited. When you
touch one, check where its `nil` goes; a new site is not admitted.

## exhaustive-verdicts

**Checked** (`verdict-default`: `default:` arms in switches whose other
arms name `.allow`, `.deny`, `.ask` or `.indeterminate`, total only goes
down).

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

// After
case .allow, .indeterminate:
    return self
```

Do not add `@unknown default` to rv's own enums; they are not resilient and
the compiler already proves exhaustiveness.

## idioms

**Checked** (`modern-idioms`, totals over Sources and Tests).

| Kind | Instead of | Write | Why |
|---|---|---|---|
| `filter-count` | `xs.filter { $0.event == .ran }.count` | `xs.count { $0.event == .ran }` (SE-0220) | no throwaway array, says what it means |
| `expect-any-error` | `#expect(throws: (any Error).self) { … }` | `#expect(throws: ManagedPolicyError.self)` or `#expect(throws: ParseError.empty)` | a test that accepts any error passes when the code fails for the wrong reason |

`#expect(throws:)` returns the error (ST-0006), so check its payload:
`let e = #expect(throws: ParseError.self) { … }; #expect(e == .empty)`.

## Compiler settings

Set in `Package.swift`; the compiler is the check.

- Swift 6 language mode everywhere (`swiftLanguageModes: [.v6]`): full
  data-race checking.
- `MemberImportVisibility` (SE-0444) on every target: a file sees only
  members of modules it imports itself. Without it a file compiles because
  some other file in the module imported Foundation, and moving that file
  breaks the build somewhere unrelated. If the compiler says *"not available
  due to missing import of defining module"*, add the import to that file.
  On Linux, `FoundationEssentials` members come in with `import Foundation`.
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
  it holds a file descriptor, a pty or a pointer and is a struct or enum the
  compiler would otherwise infer `Sendable`. It states the intent and stops a
  later change from sending it across tasks.
- **Cleanup that must run even when the task is cancelled** goes in
  `withTaskCancellationShield { … }` (SE-0504, 6.4). A cancelled task makes
  cancellation-aware cleanup bail early; for rv that can leave a permit, a
  mount or a lease behind. Candidate: the permit burn after a failed consume
  in `Sources/RVService/WorkspaceOperatorCeremony.swift`.
- **Async cleanup can be a `defer`** (SE-0493, 6.4):
  `defer { await workspace.close() }` instead of repeating the close in
  every `catch`.
- **`Task { … }` result is discardable** (SE-0520, 6.4). Don't write
  `_ = Task { … }`. Prefer structured `async let` / task groups; an
  unstructured task loses cancellation and must be justified.
- **Do not turn on default `MainActor` isolation or
  `NonisolatedNonsendingByDefault`.** rvd moves work off actors on purpose
  (decided 2026-12; see the Swift features proposal). Mark a single function
  `nonisolated(nonsending)` where staying on the caller's actor is the point.

## Testing (judgment)

All tests are Swift Testing (`no-xctest`).

- `let x = try #require(optional)` instead of `x!` (checked:
  `test-force-unwrap`).
- A test that cannot run here calls `try Test.cancel("needs a Mac")`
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
  `withUnsafeBufferPointer`. Strict memory safety is being staged module by
  module; don't add new `unsafe` pointer code to a module that has reached
  zero.
- `@diagnose(<Group>, as: ignored, reason: "…")` (SE-0522, 6.4) silences one
  warning on one declaration, with a reason. Use it instead of loosening a
  module's warning settings.
- Optional existentials need no parentheses: `any Pack?` (SE-0521, 6.4).
- `"\(budget, default: "none")"` (SE-0477) for an optional in text.
