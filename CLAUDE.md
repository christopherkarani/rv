# rv — agent notes

Only what the checks cannot catch. `Scripts/preflight.sh` enforces the
mechanical rules (value types, purity, module imports, file size, landmine
corpus rows, dead references); run it and
`Scripts/swift-6.4 test --filter <Target>Tests` before claiming done. Done claims follow VERIFY.md when it exists.

On a Mac, build and test through `Scripts/swift-6.4` or `Scripts/gate.sh`, not
bare `swift`: builds from every worktree then share a few slots instead of
exhausting its memory. "build-slot: waiting" means a queue, not a hang. Use
`--filter`; the full suite runs in CI.

## Judgment the checks can't make

- The engine reports honestly: errors, timeouts and what it can't read end
  in deny or indeterminate, never allow, and a false-positive fix must not
  add a happy-path-only allow there. On the host's lean route only
  stop-list rules stop (`HostStopList`); the rest run and are logged.
- An unknown command (scan finished, nothing hit) is allow. Oversize input,
  missing core packs or a spent budget is indeterminate, not deny.
- Fix the matcher, never the expectation: do not rewrite a corpus
  `expected`, delete a corpus row, or "simplify" an extracted regex or
  walker to turn a test green.
- Prove allow/deny in RVEngineTests / RVCorpusTests, not through a TTY.
- Hook code switches on `Decision`; never infer allow from missing deny text.
  A missing rv binary and a down rvd are different holes; handle both.
- A host on observe (`rv host mode <host> observe`) never relaxes rv's
  self-protection, rv's config dir, known secret files, or the commit check.
  `rv observe on` has no floor, on purpose: nothing stops while it is on.
- A type two modules need belongs in the lower module (usually RVDomain).
- `description` is diagnostic text for logs and test failures. Text a person
  reads goes through RVPresentation or `DisplayedText` (RVDomain), not a
  `description`.
- Never wipe `.build` or run `swift package clean` to prove a compile.
- Every target treats warnings as errors. Fix the warning; when it must stay,
  put `@diagnose(Group, as: warning, reason: "...")` on that one declaration
  (it does not reach code inside `#expect`), never a module-wide flag.
- Spec-named symbols are constraints: report a bad name, don't rename it.

## Swift 6.4

House rules with rv examples: `docs/swift.md`. Preflight checks most of
them and its failure message links to the section. Judgment left over:

- In the decision core, throw a typed error and switch over every verdict
  case; a `try?` or `default:` there must not be able to reach allow.
- Shared state is `Mutex<State>` or an actor. Cleanup that must finish
  (a permit burn, an unmount) runs inside `withTaskCancellationShield`,
  behind `if #available(macOS 27, *)` in code that ships on macOS.
- Do not enable default `MainActor` isolation or nonsending-by-default:
  rvd moves work off actors on purpose.
- A test that cannot run here uses `.enabled(if:)` or `try Test.cancel(...)`,
  never a bare `return`.

Vocabulary: `CONTEXT.md` (one meaning per term).
