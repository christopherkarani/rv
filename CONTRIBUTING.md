# Contributing to rv

Thanks for helping. This file covers building, testing, and opening a PR.
For the domain vocabulary, read [`CONTEXT.md`](CONTEXT.md) first. Everyone
taking part agrees to the [Code of Conduct](CODE_OF_CONDUCT.md).

## Toolchain

- Swift 6.4 (pinned in [`.swift-version`](.swift-version)). The
  `Scripts/swift-6.4` wrapper finds the right toolchain; use it when your
  default `swift` is a different version.
- macOS 15+ on Apple Silicon, or Linux (aarch64/x86_64).
- `python3` for preflight checks and a few proof scripts.

## Build and test

```sh
swift build --build-tests      # or Scripts/swift-6.4 build --build-tests
Scripts/gate.sh                # preflight + tests for the modules you changed
swift test                     # full suite (what Linux CI runs)
```

`Scripts/gate.sh` infers test filters from your git changes, including
every test target that depends on a changed module. Pass `--filter NAME`
to choose the targets yourself. `Scripts/preflight.sh` runs the structural
checks (value types, evaluate purity, corpus) on its own.

Agents: run `Scripts/gate.sh --json`. Stdout is JSON lines only: one per
preflight check, one per test stage (failed tests with `file:line`, skips,
compile errors), the ledger rows your branch touches (not run), and a last
`{"verdict": ...}` line that says what level a pass reaches (L1) and what
was not run. Read the verdict line instead of scrolling the log.

Every file that writes an allow verdict is listed, with a reason, in
`Scripts/agent-rules/allow-sites.txt` (preflight `allow-sites`). Adding one
fails preflight until the reason is on record; never add one for an error,
a timeout or an unknown.

Other checks CI runs that you can run locally:

```sh
Scripts/shellcheck.sh                          # every tracked .sh, warning level
RV_C_SANITIZE=1 Sources/rv-c/tests/run.sh      # C hook units under ASan + UBSan (Linux)
(cd sdk/python && mypy)                        # SDK type check, strict
```

Tests must not touch your real `~/.config/rv`. CI checks this.

## Proving it works

Tests passing is not the same as the feature working. Read
[`VERIFY.md`](VERIFY.md): behaviour changes need a proof that drives the
real binary (`Scripts/verify.py run --changed`), a row in
[`verify/ledger.json`](verify/ledger.json), and a verifier who did not
write the change. A skipped check counts as a failure.

## Ground rules

- **Fail closed.** On parse failure, unreadable config, a timeout, or
  anything ambiguous, the gate returns `deny` or `indeterminate`, never
  `allow`. A fix for a false positive must not add an allow path that only
  holds on the happy path.
- **Test first.** A bug fix starts with a failing test. Gate changes should
  add cases to the corpora under `Tests/RVCorpusTests` or
  `Tests/RVEngineTests/Fixtures/corpus`.
- **Keep changes small.** One concern per PR. Don't reformat or refactor
  code next to your change.

## Pull requests

- Branch from `main`.
- Title in conventional-commit form: `feat(scope): …`, `fix(scope): …`,
  `refactor: …`, `docs: …`, `test: …`, `chore: …`, `ci: …`.
- Say what changed and why, and how you tested it. Fill in the Proof
  section of the PR template (VERIFY.md).
- Add a line under `## [Unreleased]` in [`CHANGELOG.md`](CHANGELOG.md) for
  user-visible changes.
- PR CI ([`.github/workflows/pr.yml`](.github/workflows/pr.yml)) runs the
  full suite on Linux, the Linux root end-to-end checks, and one macOS job
  ("macos essentials": the service and CLI suites; PRs only, not on
  merges to main, and skipped when a PR changes only docs, the SDK, fuzz
  harnesses or other workflows). The whole macOS grade
  (isolation, MCP, release-staged hook grade, macOS 15 smoke, micro-VM)
  is [`.github/workflows/macos-full.yml`](.github/workflows/macos-full.yml):
  nightly on main, by hand, or once on a PR when the `ci:full` label is
  added (pushes alone do not re-run it; remove and add the label again to
  grade a newer push). It also starts on its own, once, when a PR that
  changes Darwin isolation, MCP sandboxing, the C hook, the micro-VM or
  release staging is opened or marked ready for review, with only the jobs
  for the paths it touches.
- PR runs start from the build of the last merge to main.
  [`Scripts/ci-source-mtimes.py`](Scripts/ci-source-mtimes.py) gives each
  file main already built its old time back, so only what the PR changed is
  compiled. Main itself compiles everything. The Linux test jobs build the
  modules a verdict runs through with `-O` (`RV_OPTIMIZE_DECISIONS=1`); set
  it locally too when you run the corpus suites.
- On a PR the Linux suite runs as shards side by side (`swift test (cli)`,
  ...), each compiling only its own test targets. `testShards` in
  [`Package.swift`](Package.swift) names them, and `rest` takes every target
  it does not name, so a new test target needs no CI change. To run one
  locally: `RV_TEST_SHARD=cli swift test`. `swift test` is green only when
  every shard is. Main runs the whole suite in one job.
- A failed test in the blocking Swift runs gets one more run alone
  ([`Scripts/ci-retry-failed.py`](Scripts/ci-retry-failed.py)). If it
  passes then, the check stays green with a "flaky test" warning naming
  it; a test that fails twice fails the check. A crash, a watchdog kill,
  more than 8 failures, or a failed verdict test get no second run: a
  verdict that flips is a bug. Verdict tests are everything in the modules
  `NO_RETRY_MODULES` lists in that script (engine, packs, policy, corpus,
  service, domain and hooks), except the suites in `RETRY_SUITES`.
- [`Scripts/good-tests.txt`](Scripts/good-tests.txt) names tests that caught
  a real mistake in a PR. `preflight` fails if one disappears; add yours
  when it earns it.
- To re-run a PR's failed checks without the Actions page (agents get 403
  there), add the `ci:retry` label. [`ci-retry.yml`](.github/workflows/ci-retry.yml)
  re-runs the failed jobs of the PR head's latest failed run of each
  workflow and takes the label off.
- Required checks: `preflight`, `swift test`, `linux root e2e` and
  `macos essentials`. Everything else (fuzz, SDK, macos full) informs but
  does not block a merge.
- `swift test (isolation)` ends with six real agents (Claude Code, Codex, Hermes,
  OpenClaw, Pi, OpenCode) against the rv it built, with a stand-in for the
  model: no account, no key ([`Scripts/real-agents-proof.py`](Scripts/real-agents-proof.py),
  `AGENT-01`). Their versions are pinned there.
  [`agents-latest.yml`](.github/workflows/agents-latest.yml) runs the same
  proof every day with the newest ones. When it fails, an agent changed how
  it calls its hook: fix rv, then move the pin. On Linux, after `swift build`:
  `python3 Scripts/real-agents-proof.py .build/debug codex`.
- Timing-sensitive tests (a wall-clock or CPU budget, or a race window,
  that a loaded shared runner can miss) are listed in
  [`Scripts/ci-timing-tests.txt`](Scripts/ci-timing-tests.txt). The
  blocking runs skip them; a "Timing tests (non-blocking)" step runs them
  and turns a failure into a warning annotation. Don't chase those
  warnings in an unrelated PR. Take a test off the list once it is
  deterministic (a stopped clock, an injected budget, a count instead of a
  time); never add one to hide a failure that also happens on an idle
  machine.

## Security issues

Do not open public issues for vulnerabilities. See
[`SECURITY.md`](SECURITY.md).

## License

By contributing you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE).
