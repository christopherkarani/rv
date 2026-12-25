# Box permits: who may send which control op

Last updated: 2026-12-08. Code: `Sources/RVIsolation/WorkspaceOperationAuthorization.swift`.
Tests: `Tests/RVIsolationTests/WorkspaceOperationAuthorizationTests.swift`.
Change this file, the code and the tests in one PR.

## What changed and why

From PR #370 (2026-10-08) until this change, a workspace host refused launch,
cancel, close, detach and every terminal op from every peer. The comment said
they waited for scoped operator permits. Nothing in the CLI could open, list,
attach to or close a box, so `rv box`, `rv workspace run` and `rv opencode`
could not work.

This change opens a narrow set of ops to the pinned CLI and leaves the rest
shut. It does not add a way for anyone to gain authority they did not have.

## The adversary

The same one as `docs/plans/owner-action-route/SPEC.md`, section 3: a coding
agent running as the owner's uid. It can run the genuine `rv` binary, allocate
a pseudo-terminal and type into it, and read and write every file the owner
can. It cannot touch hardware, answer a system-drawn authentication dialog, or
write root-owned paths.

So a component role proves one thing: this is genuine rv code. It never proves
that a human asked. The test for each row below is therefore:

> If the adversary runs the genuine CLI and sends this op, does it gain
> anything it could not already do as the owner's uid without rv?

If the answer is no, the pinned CLI may send it. If the answer is yes, the op
stays behind a ceremony that a non-interactive same-user process cannot finish
alone.

## The table

| Class | Ops | Who may send | Why |
|---|---|---|---|
| Handshake | `hello`, `capabilities`, `ping` | any component role | Unchanged. |
| Inspect | `describeWorkspace`, `listRuntimes` | CLI, service, workspace host | Shows a workspace id, a phase, a project path and runtime ids. The owner's uid can read all of it from rv's own state files. |
| Box session | `launchRuntime`, `ensureTerminalRuntime`, `cancelRuntime`, `detach`, `subscribeTerminal`, `unsubscribeTerminal`, `terminalInput`, `acquireTerminalInput`, `releaseTerminalInput`, `resizeTerminal` | CLI | Runs or drives a command inside the wall. That is less than the caller already has: it could run the same command with no wall. A legacy launch mints no `AgentInstance`. Secrets keep their own gate (see below). |
| Come home | `closeWorkspace` | CLI | Publishes the box's files into the project folder, which the owner's uid can already write. The review keypress in `rv box done` is for the human's benefit. It is not a proof of presence and this table does not treat it as one. |
| Identity launch | `launchAgentRuntime`, `launchCustomRuntime` | nobody | These mint an agent principal. They stay on prepare, permit, redeem, with the owner's review in between. The direct door still answers `requiresOperatorPermit`. |
| Host event | `workspaceClosed`, terminal and exit notices | nobody | The host sends these. A client that sends one is refused. |

### The second fence: runtimes that came through a permit

A runtime launched through the permit ceremony carries an `AgentInstance`. Its
permit authorized the initial IO mode and nothing more. So every op that names
a runtime (`cancelRuntime` and the six terminal ops) is checked again against
that runtime: if it carries an `AgentInstance`, the op is refused for every
peer, the pinned CLI included, with `requiresOperatorPermit`. The CLI can
drive only the runtimes it launched through the legacy door.

`closeWorkspace` ends every runtime in the workspace and publishes the volume.

Since 19 Dec 2026 the workspace host also closes its own box, with no
client, once every runtime has ended, no agent sits detached in the VM and
no client is connected for 12 s (`WorkspaceHostSelfEnd`). It lands the work
through the same `BoxLanding` the CLI uses, with nothing that would run on
the Mac let in (those files stay in rv's trash), and keeps the project's own
copies in the trash for `rv undo`. A micro-VM runtime nobody is attached to
gets SIGHUP after 6 s, as a closed terminal would send. This adds no new
power: the host already holds the volume and the owner's uid can write the
project.
While a permit-launched runtime still runs, the host refuses it the same way,
so the CLI cannot end a session the owner reviewed. Once that runtime has
exited, the CLI can bring the box home as usual. (The owner's uid can still
signal the host process; that is availability, not a way to publish.)

### Which wall an approved launch runs behind

An identity launch names a wall: the cage (the default, and the only shape
before plan piece 1.2) or `linuxVM`. The wall is part of the
`WorkspaceLaunchIntent`, so its digest, the description the owner reviews
and the permit all cover it: the same agent with the same argv in the cage
and in a VM are two different operations. A VM intent binds the image
reference and the executable inside the image (`WorkspaceLaunchVM`), both
resolved by the host from rv's agent image manifest (`BoxAgentImage`),
never taken from the proposal. rvd refuses a description whose wall is not
the one the CLI asked for.

`BoxIdentityWall.resolve` decides, before anything is retained:

- A custom executable stays in the cage. Its permit binds a content digest
  the host measures; the host cannot measure a binary inside the guest.
- A named agent goes into the VM only if the image carries an agent with
  the same program name, and only if its profile grants no host paths
  besides the agent's own executable link (which the guest binary replaces).
  Refusals answer `wallUnavailable`.
- A VM launch freezes no host environment (`guestProjectionV1`): the guest
  starts from the image's environment plus the per-runtime proxy binding and
  the profile's environment entries, forwarded by name.

The guest has no route to the runtime's admission channel. That is the
box-first design: inside the box the agent is free, and the checks happen at
rv's proxy and gateway for what leaves. The second fence above applies to a
VM runtime exactly as to a caged one.

## A caller inside a box

A boxed process never reaches this table.

- **Cage (Seatbelt).** The profile has no Unix-domain rule, by design
  (`SeatbeltProfile.swift`, "No Unix-domain rules by design"). Deny is the
  default, so a caged process cannot connect to the control socket, even if it
  runs the genuine CLI.
- **Micro-VM.** The guest has no network interface and no host socket. Only
  the workspace share and the listed loopback relays cross the wall
  (`Packages/rv-microvm/Sources/rv-microvm/Runner.swift`).

`Scripts/box-door-proof.py` (plan pieces 0.3 and 0.6) pins this from the
outside in. It drives the installed, pinned CLI, starts a box, and from inside
that box runs the same CLI again: `rv box -- ...` must not run its payload and
`rv workspace close` must leave the box open. It also tries a host Unix
socket, a write and a read outside the project, the files the Mac runs later
(`.git/hooks`, `.git/config`, `.envrc`), a signal to a host process, and a
read of a host process's arguments and environment (`KERN_PROCARGS2`; refused
on every wall since box-first 7.1, `SeatbeltProcessPrivacy.swift`, so a read
is a failure). The holes the cage still accepts (R2 loopback, R3 per-user
temp in `runtime-boundary.md`) are reported as known gaps on the cage and as
failures on a micro-VM. The script runs last in the `macos essentials` job
on every pull request.

## What did not change

- **Who gets a role.** `.cli` still comes only from the administrator-installed
  peer-trust manifest and a matching code signature. A same-user process that
  is not the genuine CLI has no role and fails `hello`.
- **Same uid.** The host still drops any peer whose effective uid is not its
  own before the first frame (`WorkspaceHostServer.swift`).
- **Secrets.** A launch names a resource profile from
  `~/.config/rv/runtime-resources.json`; the values are released by
  `SecretLaunchBroker` through the same path `rv run` uses, as placeholders
  swapped at the gateway. Opening the launch op adds no new way to a secret.
- **Asks from the box.** Every box runtime launched through the launch op,
  cage or micro-VM, carries the box runtime identity
  (`BoxRuntimeIdentity.swift`, plan piece 4.4): a reserved definition id
  (`rv-box`) with an empty authority ceiling and no credential bindings. It
  names who asked, so a gateway `approve` rule, an edge-rule ask (push to
  main, release tag, API merge) or the upload meter files an approval with
  the owner instead of ending `approvalUnavailable`. It grants nothing the
  launch op did not already allow, and it dies with the runtime.
- **git push from the box.** The box's git binding (`BoxGitAccess`) and the
  `github-push` preset allow `git-receive-pack`, which the gateway spends
  only under the GitHub edge rules (`GitHubEdgeRules`): a feature branch
  passes and is logged; a push to the default branch, a release-looking tag
  (`v*`, `release*`), an API merge or GraphQL `deleteRef` asks; other tags
  pass and are logged; deleting the default branch stops. A force-push to
  the default branch stays an ask, not a stop: the push body carries only
  old and new commit ids, never a force flag, and the gateway holds no
  object store to prove the new commit doesn't descend from the old one.
  Stopping on a guess would refuse ordinary fast-forward pushes to main, so
  the ask says rv can't tell whether it rewrites history.
- **Uploads to hosts rv hasn't seen.** Each runtime's egress proxy feeds the
  project's `ProjectUploadMeter` (plan piece 4.5): bytes relayed toward an
  external host outside `KnownDeveloperHosts` are counted without
  decryption. Small uploads pass and are logged; past 256 KB per project per
  host the write is held and asked about once through the same approval
  surface. Yes holds for the project; no refuses that host from then on.
- **Keys in the project's files.** When the cage's box copy is made, rv
  masks the keys `ProjectSecretMask` reads (`.env*`, `.npmrc`, `.netrc`,
  `.pypirc`, `.git/config` URL passwords and tokens) with placeholders
  (`BoxCopySecretMask.swift`, plan piece 5.3); the real values stay in the
  workspace host's memory. For names rv knows a provider for, the gateway
  swaps the placeholder back for one cage runtime at a time, and the
  provider's base-URL variable points at the gateway unless the launch
  already sets it. Before the box is published home the saved tree's real
  values are put back (reached without following links), and the review
  shows a file that differs only by its masked keys as unchanged. A
  micro-VM seed has the pure `BoxCopySecretMask.mask` to call (the runner
  does not call it yet).
- **Owner mutations.** Loosening policy, allow-once and `rv workspace abandon`
  stay on the owner action route with a presence proof.
- **Hooks.** `SelfProtectionGuard` still floors `rv box done` and
  `rv workspace close` when a hook-guarded agent types them.

## Residual risks, accepted

1. **A same-user process can bring a box's files home.** It runs the genuine
   CLI and types `y`. It could also copy the files itself. Decision 4 of the
   box-first plan (one keypress, not Touch ID) accepts this.
2. **A same-user process can type into your box's terminal.** It can already
   write the owner's other terminal devices.
3. **The first existing terminal is reused.** `ensureTerminalRuntime` returns a
   running terminal runtime if the workspace has one. If that runtime came
   through a permit, the CLI gets its id but every op on it is refused by the
   second fence. The CLI then reports the refusal; it does not attach.

## How the tests pin it

- `WorkspaceOperationAuthorizationTests`: every op has exactly one class;
  every class against every role; the second fence; which payloads name a
  runtime. A new op or role fails there until its row is decided.
- `HostRedemptionTests`, `WorkspaceLaunchIntentCouplingTests`,
  `WorkspaceOperatorAuthorizerTests`: the identity ops stay denied for every
  role, before and after a permit is issued and consumed, and a real
  permit-launched runtime carries the `AgentInstance` the second fence reads.
