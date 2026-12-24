# Mutation testing

Green tests prove the tests pass, not that they would notice a broken
matcher. `Scripts/mutate.py` checks the second thing: it plants one small
bug at a time in a decision-core module, rebuilds, and runs that module's
filtered tests. A bug no test notices is a **survivor**: code that nothing
pins down.

It runs nightly in `.github/workflows/mutation.yml` and on demand
(Actions → mutation → Run workflow, or locally).

## Pull requests: changed lines only

A pull request that changes RVEngine or RVPacks Swift runs
`.github/workflows/mutation-pr.yml`: the four fail-closed operators on the
lines it changed (`--changed-since HEAD^1` on the merge commit), in one job
per module (more shards would take runner slots other PRs queue for). It ends
in one check, **mutation verdict**:

| Verdict | When |
|---|---|
| success | every mutant on the changed lines was judged, and no new one survived |
| failure | a **new survivor**: an `::error` annotation marks its line |
| neutral | some mutants have no result (time cap, or they did not compile), or a survivor was on main already and nightly never judged it |

The title says how many of the planned mutants were judged. Neutral is not a
pass: it does not block, and nobody has checked those lines. Judge them with
`Scripts/mutate.py run --changed-since origin/main --operators deny-to-allow,indeterminate-to-allow,drop-early-return,negate-guard`.

A survivor is **new** when the PR adds its text: the module's changed files
hold more copies of it than they did on the base. A second copy of a guard
that already survives is new; a guard that was moved or reformatted is not.
For one that is not new, the last fourteen nightly reports from main (one full
round of slices, see below) decide,
newest first, red runs included. Listed as a survivor there: **known** (each
listed survivor excuses one mutant). Killed there, but surviving now: new.
Never judged there: **unknown**, a warning. Without any nightly report the
check still works; old gaps just show as unknown.

It never lengthens a PR's wall clock: it needs nothing from `pr.yml`, runs
beside it, and each shard starts no mutant it expects to finish more than
20 minutes after the shard started (`--stop-at`), under the `swift test`
job's ~23 minute median. Code the PR adds is judged before code it moved.
Tests on `Scripts/ci-timing-tests.txt` are skipped in every mutation run
(baseline and mutants): a wall-clock miss on a loaded runner is neither a red
baseline nor a kill.

## Operators

In priority order; a run with a time budget spends it top-down.

| Operator | Change |
|---|---|
| `deny-to-allow` | a `.deny(...)` verdict becomes `.allow` (or outcome `.plain`) |
| `indeterminate-to-allow` | an `.indeterminate(...)` verdict becomes an allow |
| `drop-early-return` | a one-line `if C { return ... }` never fires; a non-binding `guard C else { return ... }` always passes |
| `negate-guard` | `guard C else` → `guard !(C) else` |
| `flip-bool-return` | `return true` ↔ `return false` |
| `negate-if` | `if C {` → `if !(C) {` |
| `and-or` | `&&` ↔ `\|\|` |
| `flip-equality` | `==` ↔ `!=` |

Comments and string literals are never mutated. A mutant that does not
compile is `unviable`: it does not count toward the score, and it counts as
not judged on a PR.

A line carrying `// mutate:skip: <reason>` is left alone. Use it for logging
and diagnostics, and for a mutant that behaves the same as the original (say
why: "the loop below returns nil for an empty list too"). Never use it to hide
a survivor that changes a verdict. Without a reason it does nothing, and it
never applies to `deny-to-allow` or `indeterminate-to-allow`. The PR's verdict
lists every skip on a changed line, so a reviewer sees it.

## Running it

```sh
Scripts/mutate.py list --module RVEngine                       # every mutant, no build
Scripts/mutate.py list --operators deny-to-allow,negate-guard
Scripts/mutate.py run --changed-since origin/main              # mutants on lines this branch touched
Scripts/mutate.py run --files 'Sources/RVEngine/SecretPath*' --budget-minutes 60
```

Modules and the tests that judge them live in `MODULES` at the top of the
script: RVEngine (RVEngineTests, RVCorpusTests), RVPacks (RVPacksTests,
RVCorpusTests), RVPolicy (RVPolicyTests). Adding a module is one entry.

Each mutant costs one incremental `swift build --build-tests` plus the
filtered tests, so a full RVEngine run (about 7,500 mutants) does not fit in
a night. Nightly runs the four fail-closed operators on three of RVEngine's
36 slices (about 140 of 1,600 mutants) and takes the next three the night
after, so twelve nights cover them all; RVPacks runs on Mondays. A mutant stays
in its slice while its own text stays the same. A slice whose night fails waits
twelve days, so use "Re-run failed jobs" on that run ("Re-run all jobs" picks
the slices of the day you press it). The other operators run on demand.

## Reading the report

`run` writes `.build/mutation/<module>.json` (CI: the `mutation-report`
artifact). Agents should read `survivors`: each has `file`, `line`,
`column`, `operator`, `original` and `mutated`.

- **A survivor on a deny or fail-closed path** is a real gap: rv could start
  allowing something and no test would fail. Add an RVEngineTests case or a
  corpus row that kills it (CLAUDE.md: prove allow/deny in RVEngineTests or
  RVCorpusTests). Never delete or weaken the mutated code to make it go away.
- **A survivor on an equivalent change** (the mutant behaves identically,
  e.g. a redundant guard) is a hint the code can be simplified; check before
  removing anything. To keep the guard, mark its line `mutate:skip` with the
  reason.
- `testsThatNeverKilled` lists tests that ran against every mutant and failed
  none. It is only filled when the run (or every merged shard) covered every
  selected mutant, since a sample cannot show it. Those tests are candidates
  for deletion or strengthening, not automatic deletes.
- `score` is killed / (killed + survived). Each night scores other
  slices, so compare a slice with itself twelve nights earlier. Do not chase
  the score with tests that assert implementation details.
