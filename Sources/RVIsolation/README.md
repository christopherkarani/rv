# RVIsolation

The cage around a coding agent: the walls that stop it reaching outside the
project, the private copy of the project it works on, the guarded doors for
network, secrets and "may I run this?" requests, and the cleanup that
publishes its work back. Vocabulary is in [`CONTEXT.md`](../../CONTEXT.md);
the security contract and its limits are in
[`docs/security/runtime-boundary.md`](../../docs/security/runtime-boundary.md).

This file is a map. It says where things live and which places must change
together. Keep it short and update it in the same PR as a move.

It is four modules, and imports only go down: `RVIsolationCore` (process and
socket primitives) at the bottom, then `RVSecrets` (the store and the gateway),
`RVEgress` (the proxy), and `RVIsolation` on top. A type in a lower module that
an upper one needs is `package`. Tests for all four are in
`Tests/RVIsolationTests`.

## How a launch flows

```text
rv workspace / rv opencode (RVCLI)
  └─ WorkspaceClient ── control frames ──▶ rv-workspace-host (WorkspaceHostProcess.run)
       WorkspaceControlProtocol/Payloads      ├─ WorkspaceSessionSupervisor.open
                                              │    WorkspaceRecovery.admit → WorkspaceBoundary (the private copy)
                                              └─ WorkspaceHostServer.start(supervisor:)
                                                   WorkspaceOperationAuthorization.permits, per op
                                                   launch: prepareSeatbelt | prepareMicroVM → spawn
                                                           SecretLaunchBroker, EgressProxy, RuntimeAdmissionSession
                                                   close:  publish → detach → restore, lifecycle log
```

`WorkspaceOperationAuthorization.permits` gates every control op. `hello`,
`capabilities` and `ping` pass for any peer with a component role.
`describeWorkspace` and `listRuntimes` pass for the CLI, the service or a
workspace host. The box-session ops (legacy launch, ensure, cancel, detach
and the terminal ops) and `closeWorkspace` pass for the pinned CLI only.
The identity-launch ops pass for nobody: they go through prepare, permit,
redeem. A second fence refuses every op that names a permit-launched
runtime. The table and its reasoning are in
[`docs/security/box-permits.md`](../../docs/security/box-permits.md).

The CLI never owns a workspace (`Tests/RVCLITests/WorkspaceOwnershipTests`
enforces it). `IsolationBackends.apply` / `LocalExecutor` are a separate,
one-shot door used by tests and the executor.

## Areas

| Area | Files | What it owns |
|---|---|---|
| Plans and backends | `IsolationApply` (`IsolationBackendFamily`), `SeatbeltProfile`, `SealedSeatbeltProfile` (what a launch accepts: the profile with the control-path deny last), `LandlockApply`, `LandlockRuleset`, `landlock_apply.c`, `landlock_confine.c`, `socket_filter.c`, `proxy_connector.c` (the MCP server cage, compiled into `rv-isolation-exec`), `MicroVMLaunch` (`MicroVMGuest`), `MicroVMPlaceholders` (`MicroVMControlLayout`), `ProtectedWorkspacePaths` (the protected workspace path catalog, symlinked into `Packages/rv-microvm`) | Turning an `IsolationPlan` (RVDomain) into OS rules and starting the process. Landlock compiles but Linux launches refuse before exec. |
| Linux box | `LinuxWallChoice` (pure: facts to wall), `LinuxHostProbe` (KVM, Landlock ABI, user namespaces), `LinuxAgentCage` (pure: the agent profile of the `--confine` cage), `AgentCageLaunch` (`AgentCageEnd`), `AgentCageTools`, `AgentCageHome`, `box_cage.c` | Which wall a Linux machine gets (`rv doctor`'s Box line) and the wall of the lighter box, where it has no KVM ([`linux-lighter-box.md`](../../docs/security/linux-lighter-box.md)). The one with KVM is the `RVFirecracker` module. `LinuxAgentCageLaunch` starts the cage alone, for tests. |
| Process primitives (`Sources/RVIsolationCore`) | `SpawnPrimitives`, `OwnedDescriptor`, `ProcessGroupRecovery` (`PidFD`), `ProcessTable` (`LibprocProcessTable`, `ListedPIDs`, `ProcFSProcessTable`, pure `ProcFSParse`), `GatewayPeer`, `SecretGatewayBinary`, `ActionApprovalAsk`, `FileDigest`, `DirectHTTP`, `StderrWriter`, `LoopbackProbe`, `EgressStartError`, `GitConfigEscape` | A module of its own under the other three; it imports none of them. Descriptor and spawn helpers, process-group cleanup, and kernel process reads for group recovery and the gateway's peer check: libproc on macOS, `/proc` on Linux. Also which client holds a gateway connection, the approval interface a caged process's request goes through, digests, and `DirectHTTP`, which sends one synchronous request with no cookies, cache or redirects, and returns the first status (audit forwarding, OAuth). |
| Spawning | `LaunchSpec` (pure: one launch, decided), `SessionSupervisor` (free functions, not a type), `RuntimeTerminal`, `LocalTerminalMode`, `TerminalStream` | `posix_spawn` under Seatbelt, ending the run's process group, ptys, the contained environment. |
| Workspace session | `WorkspaceSessionSupervisor`, `WorkspaceCloseState`, `WorkspaceSessionLifecycle`, `WorkspaceLifecycleLog`, `WorkspaceOwnerLock`, `PreparedWorkspaceLaunch`, `WorkspaceTerminalSession` | One open workspace: runtimes in it, close, abandon. |
| Private copy | `WorkspaceBoundary` (what a session asks of either), `WorkspaceInodeStamp` | One door, `establishWorkspaceBoundary`, with a system's own copy behind it. |
| Private copy (macOS) | `WorkspaceInodeBoundary`, `WorkspaceBoundaryEstablish`, `WorkspaceTreeCopy`, `WorkspacePublishPlan`, `DiskHold`, `DiskImage*`, `WorkspaceDisk*`, `WorkspaceMountFacts`, `WorkspaceFilesystemMetadata` | The disk-image volume the agent writes to, and publishing it back. |
| Private copy (Linux) | `ProjectCopyBoundary`, `ProjectCopyPlan` (pure: what may land), `ProjectCopying`, `ProjectTree`, `ProjectCopyLook`, `ProjectCopyPublish`, `ProjectRollback`, `ProjectLandingRecord`, `ProjectLandingUndo`, `ProjectCopySnapshot` | A folder in `~/.config/rv/boxes`. The project stays in use beside it, so publishing compares three trees and never writes over your edits. |
| Box review (L5) | `BoxHomecoming` (pure: classify, group, plan), `BoxLineDiff`, `BoxHomecomingScan`, `BoxHomecomingApply`, `BoxHomecomingSource`, `BoxTrash.makeEntry` | `rv box done`: the saved tree against the volume, in numbers, and the edits a keep/pick/drop choice makes to the volume before close publishes it. Portable; tested on Linux with plain folders. |
| Box micro-VM (M1) | `BoxIdentityWall` (pure: which wall an approved launch runs behind), `BoxAgentImage` (the agent image manifest; equals `Packages/rv-microvm/image/agent-image.json`), `BoxProjectVM` (pure, symlinked into `Packages/rv-microvm`: per-project disks, guest mount plan, warm lifecycle, agent seats, port grants), `BoxPreflight` (the one line before the first start) | Running agents in rv's Linux micro-VM. The image recipe and guest init (`rv-box-init`) live in `Packages/rv-microvm/image/`. |
| Recovery | `WorkspaceRecovery` (`+Mac`, `+Linux`), `WorkspaceRecoveryPlan`, `ProjectCopyRecovery`, `WorkspaceAbandon`, `WorkspaceLeftovers` | After a crash: the Mac finishes the close; Linux takes a half-done landing back and keeps the copy. Listing leftover images. |
| Host process and wire | `WorkspaceHostServer`, `WorkspaceHostClient`, `WorkspaceHost*Handler`, `WorkspaceHostProcess`, `WorkspaceHostEndpoint`, `WorkspaceControl*` | The `rv-workspace-host` daemon and its RPC. |
| Admission | `RuntimeAdmission`, `RuntimeAdmissionSpawn`, `ExecutableAction`, `LocalExecutor` | A caged process asking rv to run one command or one HTTPS GET. Pure gate: `RuntimeAdmissionGate` in RVDomain. |
| Egress (`Sources/RVEgress`) | `EgressProxy`, `EgressWire`, `EgressAdmission`, `EgressBinaryPinCache`, `NetworkReviewQueue`, `TransparentHTTPS`, `HTTPDirectConnector`, `ProjectUploadMeter`, `EgressAllowedAudit`, `ModelHosts` | A module of its own; it knows nothing about cages, boxes or workspaces. The per-runtime loopback proxy every outbound request goes through. `EgressProxy` does the I/O. Pure parsing (CONNECT targets, ClientHello SNI, host names, public addresses): `EgressWire`. Pure policy: `EgressAdmission.decide`, and `EgressHostPolicy` in RVDomain (`EgressPolicy.swift`). Refusal bytes (status, `Proxy-Status`, `rv.egress.denied.v1` body, oracle collapse): `EgressDenialResponse`. Allowlist audit mode (pass and record a would-be block, deny if the record fails): `EgressAuditMode`. |
| Secrets (`Sources/RVSecrets`) | `Secret*`, `SecretGateway*`, `SecretLaunchBroker`, `OwnedKeychain`, `SecretsConfiguration`, `VarlockSchema`, `EnvSpec`, `KeychainReader`, `KnownSecretDefaults`, `ProviderProfile` (`ProviderCatalog`, `Resources/providers`), `ProviderExpansion` | A module of its own; it knows nothing about cages, boxes or workspaces. Releasing secrets and swapping placeholders for real values on the way out. Every read of a user secret goes through `SecretRelease.release(_:to:)`; rv's own Keychain items (the MCP OAuth token store) are read through `OwnedKeychain`. Box edge rules (GitHub, publish, AWS verdicts; pure tables in RVDomain): `SecretGatewayEdge`. Still in RVIsolation, because they start a process: `SecretRun*` (`rv run`), `SecretGitHook`, `SecretPlaceholderLaunch`. |
| Box logins (M3) | `AgentLogin` (`BoxAgentLogin`, `AgentLoginRecipe`, `BoxLoginStage`), `CodexChatGPTLogin`; in RVSecrets: `CodexGrant`, `BoxGitAccess` (`GitHubRemote`), `BoxGitHubAPI`, `BoxGitHubRelay` | Agent logins rv holds: each recipe's own sign-in, provider profile, value check and allow rules; the box files that point a CLI at the gateway; git in the box scoped to the project's GitHub remote. Pure. Research: `docs/plans/box-logins-spike.md`. |
| Box agent launch (6.1, 6.2) | `BoxAgentLaunchPlan` (pure: lease names, git narrowing, box home from the lease's placeholders), `BoxAgentMode` (no-prompt flags), `BoxAgentHeldLogin`, `BoxAgentLaunchStaging` (I/O: which agent, `.git/config`, write the home), `BoxAgentPreflight` (facts for `BoxPreflight`) | What a box launch of Claude, Codex, Antigravity or OpenCode adds: the cage supervisor narrows the git secret at lease and writes the home into the private home; the VM runner calls the same two. OpenCode 2 (`BoxOpenCodeHome`, pure): a stand-in for every model key rv holds that OpenCode can use (`OpenCodeProviderKey`) in `~/.config/opencode/opencode.json`, rv's plugin (RVHooks' `rv-guard.js`, baked with an rv path that never exists so it runs in box mode) at `plugins/rv/` with `rv-context.json` beside it (turn hooks, MCP stand-ins, run receipts at `/rv/project/.rv-runs` in the Linux box). |
| Peer identity | `WorkspaceHostPeer` (the check a host and its client make of each other), `WorkspacePeerAuthenticator` and `MacOSPeerAuthenticator` (code signing), `LinuxPeerIdentity` (the file the peer runs), `AuthenticatedPeer`, `WorkspacePrincipalAuthority`, `DaemonTrustVerdict` | Who is on the other end of a socket. |
| Agent identity | `AgentInstanceRegistry`, `AgentInstanceJournal`, `AgentTurn` | Per-agent instances and their journal. |
| Developer home | `WorkspaceDeveloperHome`, `BoxHomeStaging` | The per-workspace `$HOME`, cache and `$TMPDIR` under `~/.config/rv/workspaces/<identity>`, outside the project. Created owner-only before spawn. Seeds only a commit-identity `.gitconfig`; no host dotfiles. `BoxHomeStaging` plans the box home for an agent: an allowlist of settings, memory files, skills and MCP config, credential entries dropped, any file with a secret-shaped value left out. |
| Shared plumbing | `RuntimeSessionLog`, `RuntimeResource*`, `ContainedEnvironmentPolicy` | Resource grants, the contained environment. |

About a quarter of the files are wrapped whole in `#if os(macOS)`: the
disk image, the Seatbelt spawn, the host server and client, and peer
identity. More files guard only some parts. Pure files should not be
wrapped: a pure file that compiles on Linux has its tests run by the Linux
CI gate.

## Common changes

**Change what a cage may read or write.** Per project, no code: add a
profile to `~/.config/rv/runtime-resources.json` (`RuntimeResourcePolicy`,
loaded and validated by `RuntimeResourcePolicyStore` in RVPolicy). A
profile applies only to the absolute paths in its `projects`. Its grants
are `executableLinks`, `readFiles`, `readTrees`, `writeTrees`,
`credentials`, `environment`, `keychain` and `secrets`. For everyone: the
Seatbelt base profile in `SeatbeltProfile.swift` (the `(deny default)`
source literal).
Micro-VM launches refuse host-path grants (`MicroVMLaunch.prepareMicroVM`).
Update the grants paragraph in `runtime-boundary.md`.

**Give a launch something new.** A fact decided before the launch is a
field of `LaunchSpec`, or a payload of its `Wall` or `Provenance` case when
it only makes sense there (a deadline exists only behind Seatbelt). A value
minted for one runtime (port, credential, leased secrets) goes in
`LaunchBindings`. Do not add a parameter to `spawn` or
`spawnSeatbeltProcess`. A new Seatbelt grant is another `allowing…` step
before `denyingWorkspaceControlPaths()` in `compileSeatbeltRequest`.

**Protect another workspace path a host tool runs later** (a new agent's
hook file). Add it to `runLaterFiles` or `runLaterTrees` (and
`runLaterPinnedDirectories` for a new parent folder) in
`ProtectedWorkspacePaths.swift`. That one catalog feeds every backend: the
Seatbelt rules (also the macOS guest's), the micro-VM placeholders, the
transfer check and, through a symlink, the Linux guest's mounts in
`Packages/rv-microvm`. `WorkspaceControlParityTests` (and
`WorkspaceControlLayoutParityTests` in the guest package) check that each
backend's form covers every catalog path.

**Add a network rule or denial reason.** Policy is pure: `EgressHostPolicy`
(RVDomain) and `EgressAdmission.decide`. Parsing is pure too: `EgressWire`.
`EgressProxy` only gathers inputs and carries out the verdict.
Owner-set private ranges (`allowed_ips`) are `EgressAllowedIPs` (RVDomain),
keyed per allowlisted host in `EgressHostPolicy`; the verdict carries them and
`EgressProxy.externalAnswerAdmitted` judges the one resolved answer set.

**Open a file, folder or socket.** Wrap the call in `OwnedDescriptor` at
once and unwrap it with `guard let`; it closes when its scope ends, on every
path, and closing never changes `errno`. Pass `.raw` to a call, never store it.
Return the `OwnedDescriptor` itself when the caller keeps it, `close()` when a
writer must know its bytes landed, and `release()` only for something that
takes the number over (`fdopendir`, a spawn). Under the cancel clock use
`diskImageOpenPathWithinCopyClock` or `openatOutcomeWithinCopyClock`: their
`ClockedOpen` keeps "failed" apart from "may still open". A body that gets a
duplicate (`duplicating:`) borrows it and closes nothing. Preflight's
`raw-descriptors` counts the closes still written by hand; the count only goes
down.

**Change when the next disk image may attach.** `DiskHold` (is one waited
for), `DiskListing` (what `hdiutil info` said) and `ParkedPath.mayClear` (the
rule). They are pure; `DiskHoldTests` has a row for every input, so add or
change the row first. `DiskImageToolSerialization` owns the live hold and
`runTool` is the only caller that starts an attach, a create or a mount.
`DiskHelperRetry` says when one that failed runs again.

**Add a secret source or delivery.** `SecretsConfiguration` (decoding),
`SecretProviders` (reads), `SecretRelease` (the one release path),
`SecretGateway*` (substitution on the wire).

**Add a check to a gateway request.** `SecretGatewayStages`: `admit`,
`approve`, `forward`. `admit` returns a `GatewayAdmitted`, `approve` turns it
into a `GatewayApproved`, and that is all `forward` takes, so put the check in
the stage that has what it needs and throw a `GatewayStop`. After anything that
waits, call `current`, which makes the whole value again from the entry; never
patch one field of it.

**Add a control RPC.** `WorkspaceControlProtocol` (op and codec),
`WorkspaceControlPayloads`, a case in `WorkspaceHostServer.operation`,
the client call in `WorkspaceHostClient`, and a case in
`WorkspaceOperationAuthorization.operationClass`. Give a new op a class
there, a row in `docs/security/box-permits.md`, and a line in
`WorkspaceOperationAuthorizationTests`. A payload struct's properties are
the wire keys. A new field goes in that struct and, with its limit, in
`WorkspaceControlEnvelope`, or every frame that carries it is refused; add
its row to `WorkspaceControlFieldTests`. If clients need to
know the host supports it, add a name to `WorkspaceControlFeature`
(`WorkspaceControlProtocol.swift`) and advertise it.

## Kept in sync

These pairs have no shared code. Change both sides in one PR.

| This | Must match | Why |
|---|---|---|
| `MicroVMLaunchOptions` bounds, `MicroVMHelper.guestProfileVariable`, the forwarded-environment prefix (`MicroVMLaunch`) | `RunOptions`, `MacVMRunner.profileVariable`, `GuestEnvironment.forwardedPrefix` in `Packages/rv-microvm` | The helper is a separate binary; argv and environment are the only contract. |
| `LandlockAccessFS` bits (`LandlockRuleset`) | `landlock_apply.c` | Swift compiles the ruleset; C applies it. |
| `BoxAgentImage.current` | `Packages/rv-microvm/image/agent-image.json` (read by `build.sh`) | The host binds what the build installs. `BoxAgentImageTests` compares them. |
| `BoxGuestStep.line` (`BoxProjectVM`) | `Packages/rv-microvm/image/guest-init/rv-box-init` | The host writes the plan; the guest init runs it. `guest-init/test.sh` pins the verbs (run by the `preflight` job in `pr.yml`). |

## Testing

- Pure decision code has tests that run anywhere: `WorkspaceSessionLifecycleTests`,
  `WorkspaceCloseStateTests`, `EgressAdmissionTests`, `WorkspaceRecoveryPlanTests`,
  `WorkspaceControlParityTests`, `DiskHoldTests`. `RuntimeAdmissionTests` runs on Linux too,
  but some of its tests are macOS-only.
- Disk-image, Seatbelt and host-server tests need macOS; CI shards them
  (`.github/workflows/pr.yml`). Many `WorkspaceHostTests` are gated on
  `peerTrustCI`.
- The Linux copy's tests run on whatever holds the temporary folder;
  `Scripts/linux-project-copy-e2e.sh` runs them on ext4, btrfs, XFS and tmpfs.
- `Scripts/gate.sh` picks test filters from your diff.
- Tests must not touch the real `~/.config/rv`.
