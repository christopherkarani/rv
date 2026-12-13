# rv — agent notes

Only what the checks cannot catch. `Scripts/preflight.sh` enforces the
mechanical rules (value types, purity, module imports, file size, landmine
corpus rows, dead references); run it and `swift test --filter <Target>Tests`
before claiming done. Done claims follow VERIFY.md when it exists.

## Judgment the checks can't make

- Fail closed. Errors, timeouts and ambiguity end in deny or indeterminate,
  never allow. A false-positive fix must not add a happy-path-only allow.
- An unknown command (scan finished, nothing hit) is allow. Oversize input,
  missing core packs or a spent budget is indeterminate, not deny.
- Fix the matcher, never the expectation: do not rewrite a corpus
  `expected`, delete a corpus row, or "simplify" an extracted regex or
  walker to turn a test green.
- Prove allow/deny in RVEngineTests / RVCorpusTests, not through a TTY.
- Hook code switches on `Decision`; never infer allow from missing deny text.
  A missing rv binary and a down rvd are different holes; handle both.
- Observe mode never relaxes rv's self-protection, rv's config dir, known
  secret files, or the commit check.
- A type two modules need belongs in the lower module (usually RVDomain).
- `description` is diagnostic text for logs and test failures. Text a person
  reads goes through RVPresentation or `DisplayedText` (RVDomain), not a
  `description`.
- Never wipe `.build` or run `swift package clean` to prove a compile.
- Every target treats warnings as errors. Fix the warning; when it must stay,
  put `@diagnose(Group, as: warning, reason: "...")` on that one declaration
  (it does not reach code inside `#expect`), never a module-wide flag.
- Spec-named symbols are constraints: report a bad name, don't rename it.

Vocabulary: `CONTEXT.md` (one meaning per term).
