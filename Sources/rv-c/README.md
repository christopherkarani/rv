# rv-c — C front door

`rv` (the installed front door) is C, not Swift. It locates and execs the
installed `rv-cli` sibling for operator commands. Authority-bearing hooks
verify the daemon before any reply field is consumed (`daemon_trust.{h,c}`):
Darwin checks every XPC reply's sender against the root trust manifest's
`.service` role, or — with no manifest installed — pins it to the exact
sibling `rvd` bytes; Linux requires a same-uid `SO_PEERCRED` peer whose
`/proc/<pid>/exe` is the sibling `rvd`, verified before sending. Manifest
entries with a role this build does not know (written by a newer RV) are
skipped; known roles keep every check. Operator/help commands still
execute the installed sibling CLI.

## When rvd gives no verdict

Budgets: each Hello exchange 3000 ms (covers a launchd cold spawn), the
hookEvaluate exchange 8000 ms (rvd enforces its own shorter deadline).
A transient failure before the hookEvaluate request is sent (timeout, XPC
connection invalid/interrupted, `ENOENT`/`ECONNREFUSED` on Linux, or a
failed daemon identity check) retries the whole sequence once after 200 ms;
the request itself is never resent.

Every failure is classified and rendered by `hook_fallback.{h,c}` with a
distinct, actionable message. Nothing ever replays to `rv-cli`.

| Class | Cause | Rendering |
|---|---|---|
| `input` | stdin unreadable, over 1 MiB, NUL, invalid UTF-8, request build failure | host deny, always |
| `unreachable` | rvd positively absent before anything was sent: Darwin discovery connection invalid (service not registered); Linux `ENOENT`/`ECONNREFUSED` on the uid-derived socket (`/run/user/<uid>/rv/evaluate.sock`, i.e. `XDG_RUNTIME_DIR` unset or exactly that dir) | per `RV_HOOK_WHEN_DOWN`: allow + miss note by default; under `ask`, the owner's observe mode (config.json) steps aside only while the rvd state marker (`rvd_state.h`) is absent or announces a restart, otherwise `stopped` |
| `timeout` | an exchange exceeded its budget | deny + miss note in every mode: rvd is running but did not answer |
| `connection` | any other connection failure: dropped after send or after rvd was verified, interrupted discovery, a miss under any other `XDG_RUNTIME_DIR` (agents can set it), empty or over-long `XDG_RUNTIME_DIR`, other errnos; also a retry that finds no daemon after the first attempt reached one | deny + miss note in every mode: nothing proves rvd absent |
| `untrusted` | daemon identity check failed, HelloAck not ok / skew (retried once before send: a stale rvd exits after answering) | host deny, always (an impostor is not "rvd down") |
| `protocol` | bad reply JSON, id mismatch, version skew | host deny, always (a garbled reply is not "rvd down") |
| `stopped` | `unreachable` under owner observe mode and `RV_HOOK_WHEN_DOWN=ask`, but the rvd state marker (`~/.config/rv/rvd-state`) says rvd ran and was stopped or crashed: `armed`, an expired or far-future `restarting`, or a file that fails the ownership, mode, size or no-symlink checks | per `RV_HOOK_WHEN_DOWN` (deny under `ask`), never the observe step-aside |

rvd not running (`unreachable`, `stopped`) is not a stop-list rule (SPEC
build 29, "Packs are the stop list"): by default the hook writes the host's allow wire (exit 0) with a one-line
stderr notice, then appends a miss note (`~/.config/rv/hook-misses.jsonl`:
time, agent, `rv.hook/<class>`; never the request), whatever `guard.mode`
is, so rv can later show how long it wasn't checking. rv doctor's proof
call (top-level `rv_proof`) keeps guarding: it still gets the deny shape,
as under `rv observe on`. Before any of this, the hook-local door
(`local_eval.h`) still decides what rvd's own code can decide without rvd.

rvd running but not answering (`timeout`, `connection`) is a stop in
every mode (review of build 29): a command padded to be slow to read
made rvd late on purpose, and the down allow ran it. rvd answers every
hook call within its 7 s budget (`HookDeadline`; a command it is still
reading gets a stop), so a timeout here means rvd is stuck, not that the
command is unread.

`RV_HOOK_WHEN_DOWN` (read from the hook's environment; applies only to
`unreachable`, `timeout`, `connection` and `stopped`) only ever makes the
fallback stricter:

- unset, empty or any unrecognized value (`allow`, `ASK`, `observe`, ...):
  the default above (allow + miss note for `unreachable` and `stopped`,
  deny for `timeout` and `connection`).
- `ask` (opt-in): for `unreachable` only, Claude, Cursor, Pi and OpenCode
  get their native ask wire (exit 0) so the human decides in the host
  (Pi with no screen and OpenCode 1 block on it);
  every other class and hosts without an ask primitive get their deny
  shape. The owner's observe mode may step aside here (table above).
- `deny` (opt-in): the host's deny shape and deny exit code (Codex:
  `decision: block` + stderr + exit 2; Pi/OpenCode/OpenClaw/Hermes exit 1;
  others 0); observe never steps aside.

The variable can reach the hook from project-scoped host config that an
agent can write, and a same-user agent can make rvd unreachable on
purpose. Neither gains anything: the default is already the loosest
rendering, so no value an agent writes can loosen the hook further, and
`input`, `untrusted` and `protocol` deny whatever it says.

The agent wrappers (`Sources/RVHooks/Resources/hosts/rv-guard-*`, the Pi
package) run a call only when rv answers allow: a missing rv binary, an
rv that cannot be started, an rv past their own timeout, garbled host
input, rv output they cannot read and adapter errors block. They need no
down path of their own: an rvd that is not running is allowed inside rv
(above), so rv answers them allow.

Claude's hook command asks rv before it starts Python:

    rv hook --host claude --adapter <python> <adapter> || <python> -I -S <adapter> "$?"

A plain allow (exit 0, nothing to print, input that is one strict JSON
object) ends in rv: Claude reads silence as "run the tool", and starting
Python cost more than the check. For everything else rv becomes the adapter:
the host's input on stdin, `--answered <exit code>`, and rv's output on fd 3.
The session hello and input over 1 MB go to the adapter unanswered. The part
after `||` runs only when rv ended with neither (missing, crashed, past its
15 s alarm); the adapter then stops the call and says why.

The Swift hook path (`RVCLI/Service/HookDaemonFallback.swift`, used for
hosts not piped here) mirrors the classes, messages and modes.

Parity gap, by design: the C fallback reads only the stored
`guard.mode` / `guard.hosts.<host>` from config.json and ignores
`guard.temporary_blocks.<host>` (an agent's one-hour block, F3). Under
`RV_HOOK_WHEN_DOWN=ask` with rvd down, a host an agent blocked over a
stored `observe` still steps aside here, while the Swift path enforces it.
This errs toward the owner's stored mode, never toward a lockout. It ignores
`guard.timed_watches.<host>` (`rv hooks <agent> watch 30m`) too.

Not an SPM target by design (plain `clang -std=c11`). Constraints, all
enforced by `tests/run.sh`:

- Apple Silicon + macOS 15 floor, or Linux aarch64/x86_64.
- `-Wall` clean. No Foundation/CFNetwork linkage (Darwin).
- `is_valid_host` must accept exactly the `HookHost` cases (derived from
  `RVDomain/HookHost.swift`, not hard-coded) or a missing host silently
  misses as operator.

## Swift mirrors — change both, or change the vectors

| C | Swift | Contract |
|---|---|---|
| `evaluation_route.h` (`rv_semver_major`, `rv_should_miss_replay`) | `RVIPC/EvaluationRoute.swift` + `ProtocolVersion.major(of:)` | `tests/evaluation_route_vectors.tsv` drives BOTH harnesses. Add cases there; never fork per-side cases. |
| `json_reply.{h,c}` (hook-reply decode, recursion-capped) | `RVIPC/IPCEvaluate.swift` (`EvaluateReply`: `via` must be `"xpc"`) | Same wire rule: unexpected shape, `result.error`, missing `via`, or `via != "xpc"` is MISS. |
| `json_escape.{h,c}` (request JSON building) | `RVIPC/IPCJSON.swift` + hook request encoders | Byte-level JSON escaping; covered by `json_escape_test.c`. |
| `hook_fallback.{h,c}` (daemon-miss rendering) | `RVCLI/Service/HookDaemonFallback.swift` | Same messages, including the down-allow notice (`HookDaemonFallbackTests` reads `hook_fallback.c`), same `RV_HOOK_WHEN_DOWN` modes (allow by default for `unreachable` and `stopped` only); Swift allow and deny reuse the host codecs. |
| `daemon_trust.{h,c}` (daemon-identity verification) | `RVXPC/XPCEvaluateClient.swift` + `RVIsolation/WorkspacePeerAuthenticator.swift` (`MacOSPeerCodeVerifier`, `ProtectedPeerTrustConfiguration.hookTrustSource`) | Same trust decision: valid manifest requires `.service`; missing manifest pins sibling `rvd` (hook consult only); invalid manifest fails closed; unknown-role entries are skipped (`tests/daemon_trust_test.c` ↔ `PeerTrustManifestParseTests`). Linux has no Swift transport; C is the reference. |

## Test entry points

- `tests/run.sh` — C unit tests + process proofs (argv forging, host-compatible no-replay denials,
  bounded stdin, broken sibling, SIGPIPE, daemon-down `RV_HOOK_WHEN_DOWN` rendering). Runs in PR
  CI on Linux and macOS.
- `Scripts/c-hook-proof.sh` + `Tests/RVCLITests/CHookPipeTests.swift` —
  end-to-end proof against staged release binaries.
- `Tests/RVIPCTests/EvaluationRouteTests.sharedVectorsMatchCImplementation` —
  Swift side of the shared-vectors parity lock.
