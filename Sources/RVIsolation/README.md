# RVIsolation

The cage around a coding agent: the walls that stop it reaching outside the
project, the private copy of the project it works on, the guarded doors for
network, secrets and "may I run this?" requests, and the cleanup that
publishes its work back. Vocabulary is in [`CONTEXT.md`](../../CONTEXT.md);
the security contract and its limits are in
[`docs/security/runtime-boundary.md`](../../docs/security/runtime-boundary.md).

This file is a map. It says where things live and which places must change
together. Keep it short and update it in the same PR as a move.
`Scripts/preflight.sh --check isolation-areas` fails when a file is in no
area or in two, or when the Files column names something that is gone.

## How a launch flows

```text
rv workspace / rv opencode (RVCLI)
  └─ WorkspaceClient ── control frames ──▶ rv-workspace-host (WorkspaceHostProcess.run)
       WorkspaceControlProtocol/Payloads      ├─ WorkspaceSessionSupervisor.open
                                              │    WorkspaceRecovery.admit → WorkspaceInodeBoundary (disk image)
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
| Plans and backends | `IsolationApply` (`IsolationBackendFamily`), `SeatbeltProfile`, `LandlockApply`, `LandlockRuleset`, `landlock_apply.c`, `landlock_confine.c`, `socket_filter.c`, `proxy_connector.c` (the MCP server cage, compiled into `rv-isolation-exec`), `MicroVMLaunch` (`MicroVMGuest`), `MicroVMPlaceholders` (`MicroVMControlLayout`), `ProtectedWorkspacePaths` (the protected workspace path catalog, symlinked into `Packages/rv-microvm`), `CageProcessLimits` (kernel limits and deadline), `CageLocalPorts` (local ports a Mac cage reaches), `SeatbeltProcessPrivacy` | Turning an `IsolationPlan` (RVDomain) into OS rules and starting the process. Landlock compiles but Linux launches refuse before exec. |
| Linux box | `LinuxWallChoice` (pure: facts to wall), `LinuxHostProbe` (KVM, Landlock ABI, user namespaces), `LinuxAgentCage` (pure: the agent profile of the `--confine` cage), `LinuxAgentCageLaunch`, `FirecrackerMachine` (pure: `--config-file` JSON, no network card), `FirecrackerProcess` | Which wall a Linux machine gets (`rv doctor`'s Box line) and the two Linux walls. The workspace host does not launch them yet (piece 8.1). |
| Spawning | `SessionSupervisor` (free functions, not a type), `SpawnPrimitives`, `ProcessGroupRecovery`, `RuntimeTerminal`, `LocalTerminalMode`, `TerminalStream`, `ProcessTable` (`LibprocProcessTable`, `ProcFSProcessTable`, pure `ProcFSParse`) | `posix_spawn` under Seatbelt, process-group cleanup, ptys, the contained environment. Kernel process reads for group recovery and the gateway's peer check: libproc on macOS, `/proc` on Linux. |
| Workspace session | `WorkspaceSessionSupervisor`, `WorkspaceCloseState`, `WorkspaceSessionLifecycle`, `WorkspaceLifecycleLog`, `WorkspaceOwnerLock`, `PreparedWorkspaceLaunch`, `WorkspaceTerminalSession` | One open workspace: runtimes in it, close, abandon. |
| Private copy (macOS) | `WorkspaceInodeBoundary`, `WorkspaceBoundaryEstablish`, `WorkspaceTreeCopy`, `WorkspacePublishPlan`, `DiskImage*`, `WorkspaceDisk*`, `WorkspaceMountFacts`, `WorkspaceFilesystemMetadata`, `WorkspacePublishPlanner`, `CageImagePlan` (where the image lives, how big it may grow) | The disk-image volume the agent writes to, and publishing it back. |
| Box review (L5) | `BoxHomecoming` (pure: classify, group, plan), `BoxLineDiff`, `BoxHomecomingScan`, `BoxHomecomingApply`, `BoxHomecomingSource`, `BoxTrash.makeEntry`, `BoxVMHomecoming`, `BoxSeatHomecoming` (the way home from the box VM and from a shared box) | `rv box done`: the saved tree against the volume, in numbers, and the edits a keep/pick/drop choice makes to the volume before close publishes it. Portable; tested on Linux with plain folders. |
| Box copy | `BoxCopySecretMask`, `BoxCopySecretMaskCount`, `BoxHomeSecretMask`, `BoxCopySize` | What a box's copy of the project and home leaves out or masks: secret values become placeholders, and the size a copy will take. |
| Box undo | `BoxTurns`, `BoxTurnWire`, `BoxTurnHooks`, `BoxTurnHelper` | `rv undo` in a box: the end-of-turn hooks that record a turn, and asking the holder to go back to one. |
| Box micro-VM (M1) | `BoxIdentityWall` (pure: which wall an approved launch runs behind), `BoxAgentImage` (the agent image manifest; equals `Packages/rv-microvm/image/agent-image.json`), `BoxProjectVM` (pure, symlinked into `Packages/rv-microvm`: per-project disks, guest mount plan, warm lifecycle, agent seats, port grants), `BoxPreflight` (the one line before the first start), `BoxVMBoot`, `BoxSharedSeat`, `BoxPortForward`, `BoxWarmPorts`, `BoxWarmPortsBinding`, `BoxVMHomeStaging`, `MicroVMReadyStamp`, `MacOnlyProject` (projects only a Mac can build) | Running agents in rv's Linux micro-VM. The image recipe and guest init (`rv-box-init`) live in `Packages/rv-microvm/image/`. |
| Recovery | `WorkspaceRecovery`, `WorkspaceRecoveryPlan`, `WorkspaceAbandon`, `WorkspaceLeftovers`, `WorkspaceOrphanMarker` | Finishing a close that a crash interrupted; listing leftover images. |
| Tidy | `BoxTidy`, `BoxTrash`, `WorkspaceTidyScan`, `BoxHelperProbe`, `BoxHelperStop`, `StrandedWorkspaceMount`, `WorkspaceStrandedSweep`, `WorkspaceMountUsers` | `rv box tidy` and the stranded-volume sweep: what is left over, who still uses it, and moving it to the trash. |
| File transfer | `WorkspaceTransfer`, `WorkspaceTransferCopy`, `GitignoreRules` | `rv workspace upload` and `download`: bounds, `.gitignore` selection, and the copy. |
| Host process and wire | `WorkspaceHostServer`, `WorkspaceHostClient`, `WorkspaceHost*Handler`, `WorkspaceHostProcess`, `WorkspaceHostEndpoint`, `WorkspaceControl*`, `WorkspaceHostLaunchRecord`, `WorkspaceHostStaleBuild`, `WorkspaceOperationAuthorization` (who may send which op) | The `rv-workspace-host` daemon and its RPC. |
| Admission | `RuntimeAdmission`, `RuntimeAdmissionSpawn`, `ExecutableAction`, `ActionApprovalAsk`, `LocalExecutor` | A caged process asking rv to run one command or one HTTPS GET. Pure gate: `RuntimeAdmissionGate` in RVDomain. |
| Egress | `EgressProxy`, `EgressWire`, `EgressAdmission`, `EgressBinaryPinCache`, `NetworkReviewQueue`, `TransparentHTTPS`, `HTTPDirectConnector`, `EgressAuditMode`, `EgressDenialResponse`, `EgressAllowedAudit`, `EgressProxyURLPassword`, `ProjectUploadMeter`, `ProjectUploadMeterAudit` | The per-runtime loopback proxy every outbound request goes through. `EgressProxy` does the I/O. Pure parsing (CONNECT targets, ClientHello SNI, host names, public addresses): `EgressWire`. Pure policy: `EgressAdmission.decide`, and `EgressHostPolicy` in RVDomain (`EgressPolicy.swift`). Refusal bytes (status, `Proxy-Status`, `rv.egress.denied.v1` body, oracle collapse): `EgressDenialResponse`. Allowlist audit mode (pass and record a would-be block, deny if the record fails): `EgressAuditMode`. |
| Secrets | `Secret*`, `SecretGateway*`, `SecretsConfiguration`, `VarlockSchema`, `EnvSpec`, `KeychainReader`, `KnownSecretDefaults`, `ProviderProfile` (`ProviderCatalog`, `Resources/providers`), `ProviderExpansion`, `OwnedKeychain`, `AWSSecretID`, `GatewayClientPace`, `GatewayOutsiderAudit`, `URLSessionStreamingTransport` (the gateway's upstream), `BoxGitHubAPI`, `BoxGitHubRelay` (`gh` in the box through the GitHub edge) | Releasing secrets and swapping placeholders for real values on the way out. Every read of a user secret goes through `SecretRelease.release(_:to:)`; rv's own Keychain items (the MCP OAuth token store) are read through `OwnedKeychain`. Box edge rules (GitHub, publish, AWS verdicts; pure tables in RVDomain): `SecretGatewayEdge`. |
| Box logins (M3) | `AgentLogin` (`BoxAgentLogin`, `AgentLoginRecipe`, `BoxLoginStage`), `CodexChatGPTLogin`, `BoxGitAccess` (`GitHubRemote`) | Agent logins rv holds: each recipe's own sign-in, provider profile, value check and allow rules; the box files that point a CLI at the gateway; git in the box scoped to the project's GitHub remote. Pure. Research: `docs/plans/box-logins-spike.md`. |
| Box agent launch (6.1, 6.2) | `BoxAgentLaunchPlan` (pure: lease names, git narrowing, box home from the lease's placeholders), `BoxAgentMode` (no-prompt flags), `BoxAgentHeldLogin`, `BoxAgentLaunchStaging` (I/O: which agent, `.git/config`, write the home), `BoxAgentPreflight` (facts for the preflight line), `BoxOpenCodeHome`, `BoxPiHome`, `PiProviders`, `BoxPluginMarketplaces`, `BoxMCPBridge`, `BoxMCPStandIns` (Mac-only MCP servers), `OpenCodeRunReceipt`, `ClaudeResumeHint` | What a box launch of Claude, Codex, Antigravity or OpenCode adds: the cage supervisor narrows the git secret at lease and writes the home into the private home; the VM runner calls the same two. OpenCode 2 (`BoxOpenCodeHome`, pure): a stand-in for every model key rv holds that OpenCode can use (`OpenCodeProviderKey`) in `~/.config/opencode/opencode.json`, rv's plugin (RVHooks' `rv-guard.js`, baked with an rv path that never exists so it runs in box mode) at `plugins/rv/` with `rv-context.json` beside it (turn hooks, MCP stand-ins, run receipts at `/rv/project/.rv-runs` in the Linux box). |
| Peer identity | `WorkspacePeerAuthenticator`, `MacOSPeerAuthenticator`, `AuthenticatedPeer`, `WorkspacePrincipalAuthority`, `DaemonTrustVerdict` | Who is on the other end of a socket. |
| Agent identity | `AgentInstanceRegistry`, `AgentInstanceJournal`, `AgentTurn`, `BoxRuntimeIdentity` | Per-agent instances and their journal. |
| Developer home | `WorkspaceDeveloperHome`, `BoxHomeStaging` | The per-workspace `$HOME`, cache and `$TMPDIR` under `~/.config/rv/workspaces/<identity>`, outside the project. Created owner-only before spawn. Seeds only a commit-identity `.gitconfig`; no host dotfiles. `BoxHomeStaging` plans the box home for an agent: an allowlist of settings, memory files, skills and MCP config, credential entries dropped, any file with a secret-shaped value left out. |
| Shared plumbing | `FileDigest`, `ManagedSerialStore`, `RuntimeSessionLog`, `RuntimeResource*`, `ContainedEnvironmentPolicy`, `DirectHTTP`, `StderrWriter`, `LoopbackProbe`, `URLSessionDelegateQueue` | Digests, resource grants, the contained environment. `DirectHTTP` sends one synchronous request with no cookies, cache or redirects, and returns the first status (audit forwarding, OAuth). |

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

**Add a secret source or delivery.** `SecretsConfiguration` (decoding),
`SecretProviders` (reads), `SecretRelease` (the one release path),
`SecretGateway*` (substitution on the wire).

**Add a control RPC.** `WorkspaceControlProtocol` (op and codec),
`WorkspaceControlPayloads`, a case in `WorkspaceHostServer.operation`,
the client call in `WorkspaceHostClient`, and a case in
`WorkspaceOperationAuthorization.operationClass`. Give a new op a class
there, a row in `docs/security/box-permits.md`, and a line in
`WorkspaceOperationAuthorizationTests`. If clients need to
know the host supports it, add a name to `WorkspaceControlFeature`
(`WorkspaceControlProtocol.swift`) and advertise it.

## Kept in sync

These pairs have no shared code. Change both sides in one PR.

| This | Must match | Why |
|---|---|---|
| `MicroVMLaunchOptions` bounds, `MicroVMHelper.guestProfileVariable`, the forwarded-environment prefix (`MicroVMLaunch`) | `RunOptions`, `MacVMRunner.profileVariable`, `GuestEnvironment.forwardedPrefix` in `Packages/rv-microvm` | The helper is a separate binary; argv and environment are the only contract. |
| `LandlockAccessFS` bits (`LandlockRuleset`) | `landlock_apply.c` | Swift compiles the ruleset; C applies it. |
| `BoxAgentImage.current` | `Packages/rv-microvm/image/agent-image.json` (read by `build.sh`) | The host binds what the build installs. `BoxAgentImageTests` compares them. |
| `BoxGuestStep.line` (`BoxProjectVM`) | `Packages/rv-microvm/image/guest-init/rv-box-init` | The host writes the plan; the guest init runs it. `guest-init/test.sh` pins the verbs. |

## Testing

- Pure decision code has tests that run anywhere: `WorkspaceSessionLifecycleTests`,
  `WorkspaceCloseStateTests`, `EgressAdmissionTests`, `WorkspaceRecoveryPlanTests`,
  `WorkspaceControlParityTests`. `RuntimeAdmissionTests` runs on Linux too,
  but some of its tests are macOS-only.
- Disk-image, Seatbelt and host-server tests need macOS; CI shards them
  (`.github/workflows/pr.yml`). Many `WorkspaceHostTests` are gated on
  `peerTrustCI`.
- `Scripts/gate.sh` picks test filters from your diff: any change here runs
  all of `RVIsolationTests` and every dependent module's tests. While
  editing, `Scripts/gate.sh --area egress` runs only the isolation tests that
  name something in that area (`python3 Scripts/isolation-areas.py list`
  prints the ids). It can miss a test that reaches the area through another
  one, so run plain `Scripts/gate.sh` before calling the change done.
- Tests must not touch the real `~/.config/rv`.
