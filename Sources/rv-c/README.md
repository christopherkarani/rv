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
| `unreachable` | rvd positively absent before anything was sent: Darwin discovery connection invalid (service not registered); Linux `ENOENT`/`ECONNREFUSED` on the uid-derived socket (`/run/user/<uid>/rv/evaluate.sock`, i.e. `XDG_RUNTIME_DIR` unset or exactly that dir) | per `RV_HOOK_WHEN_DOWN`; the owner's observe mode (config.json) steps aside unless it is `deny`, and only while the rvd state marker (`rvd_state.h`) is absent or announces a restart; otherwise `stopped` |
| `timeout` | an exchange exceeded its budget | per `RV_HOOK_WHEN_DOWN` |
| `connection` | any other connection failure: dropped after send or after rvd was verified, interrupted discovery, a miss under any other `XDG_RUNTIME_DIR` (agents can set it), empty or over-long `XDG_RUNTIME_DIR`, other errnos; also a retry that finds no daemon after the first attempt reached one | per `RV_HOOK_WHEN_DOWN` |
| `untrusted` | daemon identity check failed, HelloAck not ok / skew (retried once before send: a stale rvd exits after answering) | host deny, always |
| `protocol` | bad reply JSON, id mismatch, version skew | host deny, always |
| `stopped` | `unreachable` under owner observe mode, but the rvd state marker (`~/.config/rv/rvd-state`) says rvd ran and was stopped or crashed: `armed`, an expired or far-future `restarting`, or a file that fails the ownership, mode, size or no-symlink checks | per `RV_HOOK_WHEN_DOWN`, never the observe step-aside |

`RV_HOOK_WHEN_DOWN` (read from the hook's environment; applies only to
`unreachable`, `timeout`, `connection` and `stopped`):

- `stop` (default; also any unrecognized value): the host's deny shape and
  deny exit code (Codex: `decision: block` + stderr + exit 2;
  Pi/OpenCode/OpenClaw/Hermes exit 1; others 0).
- `ask`: only for `unreachable`, Claude, Cursor, Pi and OpenCode get their
  native ask wire (exit 0) so the human decides in the host. Pi with no
  screen and OpenCode 1 block on it. Every other host, and every other
  class, gets the deny shape.
- `deny`: as `stop`, and the owner's observe mode never steps aside.

There is deliberately no `allow`/bypass value (it parses as `stop`): the
variable can reach the hook from project-scoped host config that an agent
can write, and a same-user agent can make rvd unreachable on purpose.

The Swift hook path (`RVCLI/Service/HookDaemonFallback.swift`, used for
hosts not piped here) mirrors the classes, messages and modes.

Parity gap, by design: the C fallback reads only the stored
`guard.mode` / `guard.hosts.<host>` from config.json and ignores
`guard.temporary_blocks.<host>` (an agent's one-hour block, F3). With rvd
down, a host an agent blocked over a stored `observe` still steps aside
here, while the Swift path enforces it. This errs toward the owner's stored
mode, never toward a lockout.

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
| `hook_fallback.{h,c}` (daemon-miss rendering) | `RVCLI/Service/HookDaemonFallback.swift` | Same messages (`HookDaemonFallbackTests` reads `hook_fallback.c`), same `RV_HOOK_WHEN_DOWN` modes; Swift deny reuses the host codecs. |
| `daemon_trust.{h,c}` (daemon-identity verification) | `RVXPC/XPCEvaluateClient.swift` + `RVIsolation/WorkspacePeerAuthenticator.swift` (`MacOSPeerCodeVerifier`, `ProtectedPeerTrustConfiguration.hookTrustSource`) | Same trust decision: valid manifest requires `.service`; missing manifest pins sibling `rvd` (hook consult only); invalid manifest fails closed; unknown-role entries are skipped (`tests/daemon_trust_test.c` ↔ `PeerTrustManifestParseTests`). Linux has no Swift transport; C is the reference. |

## Test entry points

- `tests/run.sh` — C unit tests + process proofs (argv forging, host-compatible no-replay denials,
  bounded stdin, broken sibling, SIGPIPE, daemon-down `RV_HOOK_WHEN_DOWN` rendering). Runs in PR
  CI on Linux and macOS.
- `Scripts/c-hook-proof.sh` + `Tests/RVCLITests/CHookPipeTests.swift` —
  end-to-end proof against staged release binaries.
- `Tests/RVIPCTests/EvaluationRouteTests.sharedVectorsMatchCImplementation` —
  Swift side of the shared-vectors parity lock.
