# Phase verification logs

The raw test, gate and preflight logs under `docs/security/phase2*/verification/`
were removed on 2026-12-09. They were point-in-time output; the tests and
`Scripts/preflight.sh` are the source of truth. The phase write-ups still cite
them by path. To read one, open it at commit `0d2e6507`:
`git show 0d2e6507:docs/security/phase2a1/verification/<file>`.

## Run output (removed 2026-12-13)

The machine output that phase and acceptance write-ups cited (`.txt`, `.json`,
`.jsonl` files under `docs/security/evidence/` and `docs/security/phase2*/`)
was removed on 2026-12-13. Links in the write-ups now point at the last commit
that had them, `05996989`. To read one locally:
`git show 05996989:docs/security/evidence/<file>`.

Run output does not belong in the repository: attach it to the pull request
or CI run that produced it. `Scripts/preflight.sh --check no-run-output`
fails on a tracked `.log` anywhere, or a `.txt`/`.json`/`.jsonl` under `docs/`.
