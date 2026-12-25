# Verifying a change

A change is **done** when the real rv binary has been driven the way a user
drives it, on the platform it ships on, by someone who did not write it, and
the transcript is attached to the PR. Unit tests are necessary and never
enough on their own.

This exists because green CI has hidden broken features before: `rv box`
refused every launch for two months while the tests skipped the launch step
and the real launch test ran only in an optional nightly job. And a stop
rule blocked a plain `mkdir` in the home folder on a real Mac. Nothing proved
the promise, and nothing proved the absence of a false stop.

## The rules

1. **A skip is a failure.** A proof that skips or cannot test a check fails,
   unless the ledger row lists that check under `allowed_gaps` with a reason
   and the place it is tracked. `KNOWN-GAP` records must name where they are
   tracked.
2. **Every promise has a proof, or it shows as unproved.** Each behaviour an
   agreed design promises gets a row in [`verify/ledger.json`](verify/ledger.json).
   A row with `"proof": null` is a promise nobody has proved, and says why.
3. **The author never marks their own work verified.** An independent
   verifier (a person, or an agent that did not write the code) runs the
   proof and drives the feature, and its verdict goes on the PR.
4. **Timing flakes warn, they never block.** Wall-clock tests live in
   `Scripts/ci-timing-tests.txt` (see CONTRIBUTING). Proofs assert on
   behaviour, not on how fast a shared runner happens to be.
5. **Nightly is not proof for a PR.** If a row's only proof runs nightly or
   by hand, a PR that touches it runs the proof itself (on a Mac if needed)
   or gets the verifier's run.

## Levels and tiers

| Level | Meaning |
|---|---|
| L0 | Builds |
| L1 | Unit and corpus tests pass |
| L2 | A proof script drives the real CLI (a built or installed binary, throwaway `HOME`) and asserts on what the user sees and on the side effect |
| L3 | The same proof on the platform that ships it: macOS for Darwin paths, a real Apple silicon Mac for the micro-VM, Touch ID and the menu bar |
| L4 | An independent verifier drives the feature from the design, not from the code, and returns PASS, FAIL or CAN'T VERIFY with a transcript |
| L5 | The owner runs one command and watches it work (launch-critical journeys only) |

| Tier | What changed | Must reach |
|---|---|---|
| T0 | Docs, copy, a refactor with no behaviour change | L1 |
| T1 | A new or changed command or output | L2 + L4 (L3 if Darwin-specific) |
| T2 | Anything that stops or allows a command, installs, holds keys, or runs the box | L2 + L3 + L4 |
| T3 | Launch-critical journeys: install, first stop, `rv claude`, uninstall | L2 + L3 + L4 + L5 |

## Running proofs

```sh
Scripts/verify.py list                    # every row, its proof, where it runs
Scripts/verify.py run STOP-01 KEYS-01     # those rows, against .build/debug
Scripts/verify.py run --changed           # rows whose paths this branch touches
Scripts/verify.py run --changed --bin .build/release
```

Each row writes a transcript to `verify/out/<time>/<ID>.txt` (git-ignored)
and a `results.json`. Results: **PROVED**, **FAILED**, **CANT-VERIFY** (the
row needs another platform, and says which) and **UNPROVED** (no proof yet).
Exit 0 only when every requested row is PROVED.

On a real Mac set `RV_VERIFY_MAC_LOCAL=1` to run the `mac-local` rows (micro-VM,
signed install). Run them as a separate macOS test user, never in the
owner's account: `rv box` reads the passwd home, so proofs there would write
into the real `~/.config/rv`.

## Writing a proof

Copy the shape of `Scripts/box-door-proof.py`:

- Drive the real binary: `rv ...` exactly as a user types it. Never call
  library code.
- Use a throwaway `HOME` (or the test user). Never the real `~/.config/rv`.
- Assert on visible output **and** on the effect: the file exists, the
  process ran, the key did not leak, the command was not stopped.
- Print one JSON line per check: `{"check": "...", "status": "PASS"}`.
  Statuses: `PASS`, `FAIL`, `KNOWN-GAP` (with `"tracked"`), `NOT-TESTED`,
  `BENCH`. Exit non-zero on any `FAIL`.
- Keep it under a minute where you can, so it runs on every PR.

Then add or update the ledger row: `id`, `tier`, the `promise` in the
design's own words, the `artifact` it comes from, the `paths` that should
trigger it, and `proof.run` / `platforms` / `ci`. Every `Sources` module must match some row's
`paths` or be listed under `unledgered` (kind `gap`, a promise nobody has
written down, or `test-only`, not shipped) with why. `run --changed` exits
3 when a `gap` module changed, since nothing can prove it.
`Scripts/verify.py check`
(run by preflight) validates the file. `ci` is `<workflow file> / <job name>`,
and the check fails when that job doesn't run the proof, can skip it by runner
or repo variable, or isn't started by a path the row covers. Where CI runs the
proof as part of a bigger script, `ci_script` names that one.

## Claiming done

Every PR that changes behaviour fills in the **Proof** section of the PR
template. Agents post the same block when they say a feature is done:

```
DONE  BOX-01 rv box runs a command in the box        PR #NNN · <sha>
  L2 linux proof ........... PASS   verify/out/…/BOX-01.txt
  L3 macOS (hosted, cage) .. PASS   14 pass, 2 known gaps (tracked)
  L3 Mac micro-VM .......... NOT RUN  needs a real Apple silicon Mac
  L4 verifier .............. PASS   3 off-path variants, words match the design
  Not verified: micro-VM wall
```

"Not verified" is required, even when it is "nothing".

## The verifier

The verifier is a fresh reviewer, a person or an agent session, that did not
write the change. For agents: a new session (Opus-class at high effort for
T2–T3, medium for T1), never the session that wrote the code. It gets:

- the design section the feature promises, the PR's DONE block and ledger IDs;
- the built binary and a clean `HOME` (or the Mac test user);
- the diff only after its first pass.

It must:

1. write its own user journey from the design, before reading the code;
2. drive the happy path and at least three off-path variants (a typo, the
   wrong folder, no network, a second run);
3. check that the words on screen match the design;
4. for anything that can stop a command, run the never-stop rows;
5. read the diff last, looking for paths the proofs skip;
6. post **PASS** (with transcript), **FAIL** (with the exact repro) or
   **CAN'T VERIFY** (naming what is missing, such as a real Mac) on the PR.
