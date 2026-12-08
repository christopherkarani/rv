## What and why

<!-- What changed, and why. Link the issue if there is one. -->

## How it was tested

<!-- Commands you ran (e.g. Scripts/gate.sh, swift test --filter ...) and on which platform. -->

## Proof

<!-- See VERIFY.md. Skip this section only for tier T0 (docs, copy, no behaviour change). -->

- Tier: <!-- T0 | T1 | T2 | T3 -->
- Ledger rows: <!-- e.g. BOX-01, STOP-01 (add a row for a new promise) -->
- `Scripts/verify.py run ...` result and transcripts: <!-- paste the summary, link the transcript or CI artifact -->
- Verifier: <!-- who or which session (not the author), and PASS / FAIL / CAN'T VERIFY -->
- Not verified: <!-- required; "nothing" if so -->

## Checklist

- [ ] Title follows conventional commits (`feat(scope): …`, `fix(scope): …`, `docs: …`)
- [ ] Fails closed: no new path returns `allow` on error, timeout, or ambiguous input
- [ ] Bug fixes start with a failing test; gate changes add corpus cases
- [ ] Behaviour changes have a ledger row with a passing proof, and a verifier who did not write the change (VERIFY.md)
- [ ] User-visible changes have a line under `## [Unreleased]` in `CHANGELOG.md`
