# Can rv become a recorder for production AI agents?

Viability study, 2026-12-08, against rv `main` at `5ae00c89`. No source
files were changed. Facts marked "checked" were read in the source;
everything else is inference and is listed as such in section 9.

## 1. Verdict

**Viable, but only as a separate product that shares rv's core, not as an
extension of the desktop guard.** Confidence: medium (about 65%).

The parts that matter for a recorder already exist and are good: an
open-vocabulary audit schema (`rv.audit.v1`) whose `kind` and `detail`
take new event types without a schema bump, a hash-chained append-only
writer with `fsync` and locking, an at-least-once forwarder that refuses
to forward past a chain break, OCSF export, and a framed local IPC that a
Node process in the same container can speak. About half of the six gaps
are small.

The other half is what makes it a different product. A server recorder
must log every event (the guard logs only exceptions), must get events
off an ephemeral disk within seconds (the guard keeps a local file and
forwards every five minutes from cron or launchd), must work across
several instances and restarts (the chain is one file on one machine),
and has no owner at a keyboard (the guard's trust model is "the owner
approves loosening"). Doing that inside the desktop rvd would bend four of
rv's promises at once. Doing it as an "rv recorder" build of the same
Swift core, with its own words and promises, bends none of them.

For Pantaa alone, the honest comparison is: one Postgres table is about a
day; the smallest rv-based path (milestone 1 below) is about two weeks and
buys tamper evidence plus a product you could sell. If tamper evidence is
not something clinics will ask for in the next few months, build the table
now, shape it like the event schema in section 4, and let rv write into
the same shape later.

### Corrections to the six points

- **Point 1 is right for the chained log, but there is a second log.**
  `audit.jsonl` records no plain allows (checked: audit-log.md and the
  writers). But rvd also writes a local decision log,
  `decisions/<day>.jsonl` (`Sources/RVHistory/DecisionLog.swift`,
  `Sources/RVService/DecisionLogRecorder.swift`), which records **every**
  hook decision including allows. It is not hash-chained, rows may be
  lost ("A lost row changes nothing"), and it is kept for 7 days. It is
  precedent that rv will log allows when asked.
- **Point 2 is right for `audit.jsonl`, not for the decision log.** The
  decision log keeps the command text after redaction (`DecisionRedaction`,
  `CommandLineRedaction`). Also, the MCP gateway's `mcp.call` record
  already carries tool name, argument **names**, `isError` and
  `durationMs` (`Sources/RVMCP/MCPGatewayCore.swift`, `MCPCallRecord`).
  That is almost exactly the `tool.call` record you want.
- **Point 3 is right about rvd, with two nuances.** rvd has no TCP or HTTP
  listener and WIRE.md says not to add one (checked, WIRE.md §1.3). But rv
  already sends events out over HTTPS (`rv audit forward`,
  `Sources/RVCLI/Commands/AuditForward.swift`), and rv's runtime already
  runs a loopback HTTP listener for the secret gateway
  (`http://127.0.0.1:<port>/s/<secret>`,
  `Sources/RVIsolation/SecretGateway.swift`), outside rvd. Also, WIRE.md's
  method count is stale: §0 says 13 methods, the table lists 17, and
  `Sources/RVIPC/IPCMethods.swift` has 22.
- **Point 4 is right.** There is no model, token, cost, prompt version,
  tenant or conversation concept. There is an agent session id and
  `durationMs` on MCP calls.
- **Point 5 is right**, and one detail helps: the config directory is
  always `$HOME/.config/rv` and never reads `XDG_CONFIG_HOME`
  (`Sources/RVPolicy/RVPolicyPaths.swift`), so pointing rvd's `HOME` at a
  mounted disk moves the log there. On Render, a disk forces a single
  instance and turns off zero-downtime deploys (Render docs), so that is
  not a real answer for Pantaa.
- **Point 6 is half right.** On Linux the owner check is the login
  password through pam_unix's helper (`Sources/RVService/OwnerPresence.swift`),
  not Touch ID, and it is needed only to **loosen** rules or approve
  proposals, not to run or to write the log. rvd can already be started
  without the installer and without systemd: `DirectRvd`
  (`Sources/RVCLI/Setup/DirectRvd.swift`) exists exactly for "containers,
  WSL, OpenRC/runit". The glibc 2.35 floor is real (release built on
  Ubuntu 22.04, links system glibc, libcurl, libsqlite3), so Alpine/musl
  Node images will not work; Debian-based Node images will.

## 2. The six gaps (answer to A)

| # | Gap | Size | Kind of change | Files and types | Risk |
|---|---|---|---|---|---|
| 1 | Plain allows not logged | **S** | Small extension. Nothing in the writer filters allows; it is each writer's choice. New `app.*` kinds would always be written. | `Sources/RVHistory/AuditEvent.swift` (`AuditEventKind`, `allCases`), `Sources/RVHistory/AuditLog.swift` (`append`), new handler in `Sources/RVService/` | Volume. Each append takes a flock and an `fsync` per line, and `audit.jsonl` is never rotated. Fine at Pantaa's scale (inferred), a problem at product scale without a batch append and rotation (M). |
| 2 | No content or arguments | **S** (fingerprint) / fights design (content) | A content fingerprint plus a message id in `detail` is small. Storing text in the chained log fights the stated design. | `AuditEvent.detail`, the keyed fingerprint pattern already used for secrets (`rv secrets check`), `DecisionRedaction` | A plain SHA-256 of short patient text ("yes", a phone number) can be guessed; the fingerprint must be keyed (HMAC). |
| 3 | Local socket only, Python only | **M** | A TypeScript SDK is real work but follows WIRE.md. The transport itself is not a gap: a Node process in the same container can use the Unix socket. A network transport into rvd would fight the design. | `sdk/WIRE.md`, `Sources/RVIPC/IPCMethods.swift`, `FrameCodec.swift`, `IPCEnvelope.swift`, `Sources/RVService/UnixFrameTransport.swift`, new `sdk/typescript/` | The SDK must never block a patient reply on rvd; it needs a bounded queue and drop counting. |
| 4 | No tokens, cost, latency, model, prompt version, tenant, conversation | **S** to record, **M** to query | Small extension. `detail` is `[String: String]` and kinds are open, so these are new keys. MCP calls already put `durationMs` in `detail` as a string. | `AuditEvent.swift`, `Sources/RVHistory/AuditOCSF.swift` and the OCSF fixtures (`AuditOCSFSchemaTests` requires one per new kind), `rv audit --kind` filters | Numbers as strings make "sum tokens per clinic" a job for the sink (Postgres), not for rv. Acceptable. |
| 5 | Log is a file in `~/.config/rv`, ephemeral disk, several instances | **L** | Real work, and partly fights the design: one local chain per machine, forwarded every five minutes by cron/launchd. | `RVPolicyPaths.configDirectory`, `AuditLog`, `AuditChain`, `AuditCursor`, `AuditForward*.swift`, `AuditForwardInstall.swift` (launchd plist or a printed crontab line only) | Events written in the last minutes before a deploy are lost unless forwarding is continuous and drains on SIGTERM. Each restart starts a new chain from 64 zeros, which off-box looks the same as a truncation unless the chain is anchored. |
| 6 | Installer, systemd, owner at the keyboard | **M** | Mostly works today (DirectRvd, `HOME`/`XDG_RUNTIME_DIR` rules). Needs a documented container recipe and a "no owner" stance. | `Sources/rvd/main.swift`, `Sources/RVService/RVDLaunch.swift`, `Sources/RVService/UnixSocketPath.swift`, `DirectRvd.swift`, `OwnerPresence.swift`, `install.sh` (glibc floor) | rvd's handshake fails with `core packs unavailable` if the shell-command packs bundle is missing (`ServiceRuntime.acknowledge`), so a recorder would depend on unrelated shell rules loading. Loosening is impossible at runtime with no owner, which is fine: config is baked into the image. |

## 3. Smallest change set for a Node server (answer to B)

### IPC

Add one method, additive under `sdk/VERSIONING.md` (new method plus a
capability token, service minor bump, IPC major unchanged):

- `record` with `RecordParams{events: [AppEvent]}` (1 to 100 events per
  frame, well under the 1 MiB frame cap) and
  `RecordReply{accepted: int, chainHead: string}`.
- Same-UID socket peers only (the socket's `0600` mode already enforces
  this on Linux). Implicit hello not allowed; hello first.
- rvd fills `time`, `source: "app"`, `schema` and `prev`; the client
  never sets them. rvd validates kind, key names and value lengths and
  refuses anything else (no free-form keys, so no text sneaks in).
- The handler lives beside `GatedEvaluate` in `Sources/RVService/`,
  appends through `AuditLog.append`, and ideally through a new
  batch append (one lock, one `fsync`, N chained lines).

### Audit schema: stays `rv.audit.v1`

Kinds are open vocabulary and `detail` is a string map, so nothing in v1
needs to change for old readers (checked: `AuditEventKind` and its
comment "Open vocabulary so newer writers never break older readers").
A v2 is only worth it later if you want typed numbers or a top-level
tenant field.

One naming trap: **do not use `agent.outcome`**. `agent.*` is already an
open family for agent lifecycle (`AuditEventKind.agent(_:)`) and the OCSF
export gives `agent.*` denials the code `rv.agent.refused`. Use a new
prefix:

| Kind | `subject` | `detail` keys |
|---|---|---|
| `app.model.call` | `provider/model` | `provider`, `model`, `fallback` (`true`/`false`), `input_tokens`, `output_tokens`, `ms`, `prompt_version`, `tenant`, `conversation`, `turn`, optional `content_hmac`, `message_id` |
| `app.tool.call` | tool name | `tool`, `ok`, `argument_keys` (names only, as `mcp.call` does), `ms`, `tenant`, `conversation`, `turn` |
| `app.outcome` | `replied` / `handed_off` / `opted_out` / ... | `outcome`, `reason` (a code, not text), `tenant`, `conversation`, `turn` |
| `app.gap` | `sdk` | `lost` (events the SDK dropped), like today's `audit.gap` |

`decision` is `info` for normal events and `failed` for an errored call.
Each new kind needs an OCSF mapping and a fixture (API Activity is the
natural class) because `AuditOCSFSchemaTests` checks every kind.

### TypeScript SDK (`sdk/typescript/`)

A sibling of `sdk/python/` (about 2,800 lines there, much of it methods a
recorder does not need). The recorder subset is small:

- Socket path resolution exactly as WIRE.md §1.1, mode checks, 4-byte
  big-endian framing, hello/ack with major gating, id echo checks.
- `recorder.modelCall({...})`, `toolCall({...})`, `outcome({...})`:
  synchronous to the caller, queued in memory, flushed in batches every
  few hundred milliseconds. Bounded queue; overflow increments a counter
  sent as `app.gap`. Never throws into the app's request path.
- Golden-vector tests shared with Swift (WIRE.md §8).
- No policy, no evaluate, no approvals in v1.

## 4. Content (answer to C)

| Option | Fits rv's promises? | Debugging | Patient-data fit | Verdict |
|---|---|---|---|---|
| A. rv stores a keyed fingerprint and the message id; the app keeps text in its own database | Yes. "No content in the log" stays true. | Join `message_id` to the app's table; `content_hmac` proves the stored text is the text that was recorded. | Best. Deleting a patient's messages from the app's table (an erasure request) leaves the chain intact; the HMAC is useless without the key. | **Pick this.** |
| B. rv stores encrypted content the app can read back | No. Breaks "no content in the log" and adds key management to rv. | Easiest to read in one place. | Erasure needs per-tenant keys and crypto-shredding; the append-only chain cannot delete. | Not now. |
| C. rv stores redacted content | Partly. rv's redactors (`CommandLineRedaction`) are built for shell credentials, not for names, phone numbers or symptoms. | Partial text. | Worst: redaction of free-form patient text is never complete, and a miss is in a log that cannot be edited. | No. |

Notes for A: the HMAC key should be per tenant and held by the app (or by
rvd's secret store), so rv's log cannot be brute-forced and a tenant's key
can be destroyed. Fingerprints of personal data are still pseudonymous
personal data, so the log is in scope for data-protection reviews, just a
much smaller one.

## 5. Deployment (answer to D)

**Can rvd run as a second process in the Node container?** Yes, with a
recipe, no installer and no owner (inferred from the source, not run):

- Debian-based image (glibc 2.35+, libcurl, libsqlite3). Copy `rvd` and
  its resource bundle (the packs) from the Linux release tarball.
- Run both processes as the same non-root user. Set `HOME` to a directory
  that user owns (for example `/var/lib/rv`), and set `XDG_RUNTIME_DIR` to
  a `0700` directory such as `/tmp/rv-run`, because `/run/user/<uid>`
  usually cannot be created in a container (rvd refuses with a clear
  message, checked in `Sources/rvd/main.swift`). Path must stay under 108
  bytes.
- Start with `rvd --socket --idle-exit-seconds=31536000` (the arguments
  `DirectRvd` uses) under a tiny supervisor (tini, s6, or a Node parent
  that restarts it).
- Bake config (`guard.mode`, packs) into the image. Anything needing the
  owner's password will be refused, which is the right failure.

**What breaks:**

- `rv audit forward --install` only writes a launchd plist or prints a
  crontab line. A container has neither, so you need a loop.
- Five-minute batches lose up to five minutes of events at every deploy.
- A Node app and rvd as the same user means a compromised app can rewrite
  `audit.jsonl` and recompute the unkeyed chain before it is forwarded
  (the guide says so for the desktop case). Running rvd as a different
  user would need the socket's owner-only mode relaxed, which fights the
  design. The real protection is forwarding quickly and keeping heads off
  the box.
- The handshake depends on core shell packs loading (see gap 6).

**Is `rv audit forward` enough?** For an HTTPS endpoint, almost: it is
at-least-once, batches up to 5,000, advances its cursor only on a 2xx,
refuses to forward past a chain break, and in `rv` format each event
carries `chainHead` so the receiver can check each `prev` (checked in
`AuditForward.swift`, `AuditEvent.chainHead`). It does not write to
Postgres directly. Two ways in: a route in the SvelteKit app itself
(plain `http://` to localhost is allowed, so rvd can post to
`http://127.0.0.1:<port>/internal/rv-audit` and the app inserts rows), or
a Supabase Edge Function over HTTPS. The receiver must dedupe on the line
hash, since retries resend.

What is missing is continuous delivery: forwarding inside rvd (push
after each append, or every second), a drain on SIGTERM so a deploy
flushes before exit, and a status the app can read.

**The hash chain across restarts and instances.** Each instance writes
its own chain into its own ephemeral file, and every deploy starts a new
chain at 64 zeros. Off the box, a fresh chain is indistinguishable from a
truncated one. The fix is an epoch: on start, rvd writes a
`chain.start` record carrying an instance id, a fresh epoch id and the
last head the sink acknowledged for that instance (fetched from the sink,
or passed in by the supervisor). The sink then stores one chain per
`(instance, epoch)` and checks that each epoch links to the last
acknowledged head of the one before. Events written but not forwarded
before a crash show up as a gap between the last acknowledged head and
the new epoch's anchor: detected, not prevented. Several instances simply
mean several chains; nothing needs merging.

## 6. OpenTelemetry GenAI input (answer to E)

Yes, but as an **exporter inside the TypeScript SDK**, not as a receiver
inside rvd. An `RvSpanExporter` registered with the app's OTel tracer
provider would map `gen_ai.*` spans (operation name, provider, request
and response model, input and output tokens, conversation id, tool name,
duration) to `app.model.call` and `app.tool.call` and send them over the
Unix socket. That keeps the no-network-transport rule intact, because
nothing listens on a port.

If a loopback OTLP receiver is ever needed (for a non-Node agent), put it
in a separate process, like the secret gateway or `rv mcp serve`, bound
to `127.0.0.1` and relaying to the socket. Never in rvd.

Two cautions. The GenAI semantic conventions are still at Development
stability and moved to their own repository in 2026, so attribute names
can still change; the mapping should be a versioned table. And message
content in OTel travels as opt-in events; the exporter must drop it and
keep only the HMAC (option A). Whether LiveKit Agents for Node and the
Vercel AI SDK emit the `gen_ai.*` names (rather than their own prefixes)
was not verified here.

## 7. Runtime policy for app tools (answer to F)

Not with `evaluate`: its request is a shell command string matched by
regex packs (`EvaluationRequest{command, enabledPacks}`). The closer seed
is the MCP gateway's tool policy (`MCPToolPolicy`, `ToolArgumentRule`):
allow/ask/deny globs plus argument rules (`==`, `!=`, `<`, `>`, `in`,
`glob` on JSON pointers), strictest wins. "book_appointment is denied
while the clinic is in review mode" needs facts the app supplies (clinic
state), which turns it into an authorization engine (OPA or Cedar
territory). A small `checkTool{tool, argumentKeys, context}` method
reusing `ToolArgumentRule` is possible later, but it is a different
product promise. Keep it out of the recorder.

## 8. What happens to rv's promises (answer to G)

| Promise | Recorder impact | Rewording needed |
|---|---|---|
| Fail closed | A recorder that blocks a patient's reply because the log is slow is worse than useless. App events must be best-effort with counted gaps (`app.gap`), the way hook-local spooling already counts `audit.gap`. An optional "required" mode could block a write tool (booking) if it cannot be recorded. | Yes: "A stop is a floor. Recording never blocks a reply unless you ask it to, and every lost record is counted." |
| Nothing leaves the machine | A server recorder only works if events leave the box within seconds. Forwarding exists today as opt-in. | Yes: "Nothing leaves unless you point it somewhere, and content never does." |
| No content in the log | Kept with option A. | No, if A is chosen. Add a line that fingerprints are keyed. |
| The agent can't approve itself | In production the agent and the app are one process, and the app writes its own record. The chain proves records were not changed after writing, not that the app told the truth. No owner exists to approve loosening, so config is fixed at build time. | Yes, for the recorder: "rv attests what the app reported and when, not that it is true." |
| Tamper evidence | The chain is unkeyed and rvd shares a user with the app. | Already worded honestly in audit-log.md; repeat it for servers: heads must be kept off the box. |

## 9. Milestone plan

1. **Pantaa in production (about 2 weeks).** `record` IPC method and
   `app.*` kinds in `rv.audit.v1` with OCSF fixtures; minimal
   `sdk/typescript` recorder (queue, batch, gap count); container recipe
   (Dockerfile stage, `HOME`, `XDG_RUNTIME_DIR`, supervisor); a forward
   loop every 5 to 10 seconds with a final run on SIGTERM; a SvelteKit
   receiver route that inserts into one Postgres table and dedupes on line
   hash. Option A for content.
2. **Durable and multi-instance (2 to 3 weeks).** Forwarding inside rvd
   with drain on shutdown; `chain.start` epochs and anchors; batch append
   (one `fsync` per batch); log rotation; a verifier that checks chains in
   Postgres and alerts on gaps.
3. **Zero-code inputs (about 2 weeks).** OTel `RvSpanExporter` in the TS
   SDK with a versioned `gen_ai.*` mapping; checked against the Vercel AI
   SDK and LiveKit Agents for Node; per-tenant HMAC keys.
4. **Product (4 to 6 weeks).** A recorder build of rvd that does not need
   the shell packs; console views per tenant (model, fallback rate,
   latency, tokens, cost); retention and erasure guidance; recorder
   promises page; pricing.

## 10. Biggest risks, and when to stop

1. **It is a different product wearing rv's name.** Server recording,
   per-tenant analytics and multi-instance chains pull the desktop guard's
   code and words in new directions while the box-first plan and launch
   are in flight. Splitting attention is the largest risk.
2. **Competition is strong and free.** Langfuse, Helicone, Datadog LLM
   Observability and OTel-native backends already record model and tool
   calls. rv's only edge is tamper evidence and "who saw what" for
   regulated data; if buyers do not pay for that, there is no product.
3. **The integrity claim is weaker on a server than it sounds.** Same-user
   app and rvd, an unkeyed chain and ephemeral disks mean the guarantee
   rests entirely on fast off-box forwarding and anchored heads. Sold
   carelessly, it is a claim a clinic's auditor can break.

Say stop if: two or three clinics do not ask for tamper-evident records
when shown them; milestone 1 takes more than three weeks; or making the
recorder work requires a TCP listener in rvd or content in the chained
log.

## 11. Checked in the source versus inferred

**Checked in the source or repo docs**

- `AuditEventKind` is open vocabulary; `AuditEvent.detail` is
  `[String: String]`; schema string `rv.audit.v1`; `agent.*` family exists
  (`Sources/RVHistory/AuditEvent.swift`).
- Append takes in-process and `flock` locks with a 2-second default
  budget and `fsync`s each line; no rotation found
  (`Sources/RVHistory/AuditLog.swift`).
- Forwarder: https anywhere, http only to localhost, batches 1 to 5,000,
  cursor on 2xx, refuses past a chain break, `--install` is launchd plist
  or a printed crontab line every five minutes
  (`AuditForward.swift`, `AuditForwardInstall.swift`).
- Decision log records allows with redacted commands, unchained, lossy
  (`DecisionLog.swift`, `DecisionLogRecorder.swift`, `LogSources.swift`).
- `mcp.call` carries argument names and `durationMs` (`MCPGatewayCore.swift`).
- 22 IPC method cases (`IPCMethods.swift`); WIRE.md says 13 and lists 17.
- No TCP listener in rvd; WIRE.md forbids adding network transports;
  secret gateway listens on 127.0.0.1 (`SecretGateway.swift`).
- rvd needs `HOME`; socket under `XDG_RUNTIME_DIR` or `/run/user/<uid>`,
  modes enforced, no `/tmp` fallback; `DirectRvd` for containers
  (`Sources/rvd/main.swift`, `DirectRvd.swift`, WIRE.md §1.1).
- Hello fails with `core packs unavailable` when packs did not load
  (`ServiceRuntime.swift`).
- Linux owner check is the login password via pam_unix's helper
  (`OwnerPresence.swift`).
- Config directory is `$HOME/.config/rv`, never `XDG_CONFIG_HOME`
  (`RVPolicyPaths.swift`).
- Release binaries built on Ubuntu 22.04, link glibc, libcurl, libsqlite3
  (`.github/workflows/release.yml`, `install.sh`).
- MCP tool policy with argument rules (`MCPConfiguration.swift`,
  `docs/guides/mcp-gateway.md`); `EvaluationRequest` is a shell string
  (WIRE.md §5.1).
- Render: a disk prevents multiple instances and zero-downtime deploys;
  the rest of the filesystem is lost on redeploy (Render disks docs).
- OTel GenAI conventions still at Development stability, moved to their
  own repository in 2026; content travels as opt-in events (OTel and
  Dash0 pages, September 2026).

**Inferred, not run or not verified**

- That rvd starts and serves in a Debian Node container with the recipe
  in section 5 (nothing was run).
- Per-event `fsync` cost being acceptable at Pantaa's volume.
- Effort estimates.
- Whether LiveKit Agents for Node and the Vercel AI SDK emit `gen_ai.*`
  attribute names.
- The `chain.start` epoch design and the `record` method shape (proposals).
- Market and competitor judgements in section 10.
