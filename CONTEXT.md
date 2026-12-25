# rv domain glossary

Terms the code and reviews use with one meaning. Add a term when a module is named after it.

## Verdicts

**Decision** — the evaluate door's verdict: allow, deny (with a rule id and reason) or indeterminate (with a reason). Never ask. An unknown command that scanned clean is allow; a scan that could not finish is indeterminate. Every other type below feeds a `Decision`, answers a person's question, or records one. `Decision`.

**Hard policy decision** — the action door's deterministic verdict before any review: hard allow, hard deny, mandatory human, or review-eligible with a fallback deny. Its ask zones are why it is not a `Decision`; projecting it onto one turns an ask into a deny. `HardPolicyDecision`, `BoundReview`.

**Human answer** — a person's answer to one waiting request: allow once, or deny. The agent door and the IPC `pendingResolve` method take the same two answers. `AgentHumanDecision` (`PendingResolveDecision` on the wire).

**Approval decision** — a person's answer as the pending-approval ledger records it: a human answer, or create a rule. The agent door refuses create-rule. `ApprovalDecision`.

**Review advice** — what an action reviewer suggests: allow, deny or abstain, with a confidence. Advice, not a verdict; it counts only in the review-eligible zone. `ReviewDecision`.

**Audit decision** — what an audit record says happened: allowed, denied, pending, failed or info. Every event kind carries one, including events that are not verdicts. `AuditDecision`.

## Secrets

**Secret definition** — one entry in `secrets.json` (or imported from a Varlock schema): a name, a **source** (where the value is read), a **delivery** (how it reaches a runtime), and optional expiry, refresh and binaries. `SecretDefinition`.

**Secret release** — the decision that lets a value leave its provider for one **release target**, and the shaping that goes with it: organization policy, gateway-only, expiry, the provider read, OAuth access-token unwrapping, AWS credential-set parsing, and the target's text rule. Every path that reads a secret value to hand it on goes through `SecretRelease.release(_:to:)`. All definitions are admitted before any is read, so a refused set reads, mints and prompts for nothing.

**Release target** — where a released value goes, each with its own organization rule and text rule. `SecretTarget`:
- *cage*: a contained runtime, by the definition's own delivery (environment variable, gateway placeholder, AWS signing).
- *stdio server*: a stdio MCP server, which holds the real value whatever the delivery says.
- *header*: an HTTP header rv sends from the host (remote MCP server, `audit forward`).

**Secret refusal** — why a release did not happen: invalid organization policy, an organization rule, gateway-only, expired, a provider failure, or an unusable value. Callers own the wording; the decision is the release's. `SecretRefusal`.

**Provider profile** — a shipped, reviewed recipe for one service's gateway secret: endpoints (upstream, surfaces, allow rules), the variables a client reads, and optional binaries. `rv secrets set --provider` expands one; flags may only narrow it. Not a secret *source* provider (Keychain, 1Password, ...). `ProviderProfile`, `ProviderCatalog`.

**Gateway-only** — a value that is not a lasting token (an AWS credential set, an OAuth access token the gateway keeps fresh). Only a cage's gateway may spend it; stdio servers and headers are refused.

**Lease** — what one launch gets from the launch broker: environment entries plus the gateway placeholders to revoke when the runtime ends. The broker builds a lease from released secrets.

## Guard

**Host mode** — how rv guards one hook host: `block` (enforce, the default), `observe` (allow and record what would have been blocked) or `off` (rv's hooks removed from that host). Stored under `guard.hosts` in `config.json`, `block` included, so an explicit `block` outranks a global `guard.mode: observe`; the full ladder (environment, pause, temporary blocks, host, global) is `GuardModeResolution`, and an organization gate still pins enforce. `rv host list` reports each host's effective mode: a host with no entry reads as the global mode. A host set `off` before an organization gate arrived stays unwired (wiring `absent-file`, `managed_enforce: true`) until `rv setup` restores it. `HostMode`, `HostModeStore`.

**Observe floor** — what observe on one host, a global `guard.mode: observe` or `rv pause` never relaxes: rv's own self-protection (an agent-issued rv command that weakens rv, `SelfProtectionGuard`), rv's config dir (`core.secrets:home-rv-config`), every other secret file rv knows (`SecretPathCatalog`: `.env`, keys, cloud and host logins), and the commit check's off switch (`core.secrets:secrets-scan`, `SecretsScanGuard`). On every door those stay enforced, so an observe host cannot loosen another host or the global guard. On a shell door every floor rule reads the same texts: the command, program text it feeds a shell, interpreter or scheduler, and their re-readings (`ObserveTexts`). `ObserveFloor`.

**Observe all** — `rv observe on`: every hook call runs, and rv records what guarding would have stopped or asked about. It has no observe floor, on purpose: self-protection, rv's config dir, secret files and the commit check stop nothing while it is on. Only the owner can turn it on, at a terminal, and an organization policy directory turns it off. It covers every host, a host on observe included, and is a separate key from host mode, so that host's floor applies again after `rv observe off`. `ObserveAll`, `GuardConfig.observesAll`.

**False stop** — a benign command an agent runs that the hook stops (any verdict that is not allow: a deny or an indeterminate). The false-stop budget is the count of false stops on the replay corpus (`Tests/RVServiceTests/Fixtures/false-stop/`) under the lean and full stop lists; it may only go down (`maximumStops`). `FalseStopBudgetTests`.

**Observed block** — a denial-ledger row for an observe-mode evaluation that enforcement would have denied (`"observed": true`; `command.observed` in the audit trail). The agent was not blocked. `"would_be"` says whether the enforced hook would have denied or asked for human approval (`HookAuthorization.project`).

**Change authority** — who stands behind one change to rv's own settings: nobody was asked, a tightening, the owner, an organization's signature, or a named kind of change rv makes without asking. Every settings store takes one and hands it to the audit log's write, which refuses a change that loosens rv unless the authority covers it. The owner's can be made only by an owner check and cannot be copied. `ChangeAuthority`, `OwnerApproval`, `ConfigChangeAudit.commit`.

## Isolation

The module map is [`Sources/RVIsolation/README.md`](Sources/RVIsolation/README.md).

**Workspace** — one protected project folder while rv has it open. The agent writes to a private copy (on macOS, a disk-image volume mounted over the folder; on Linux, a folder of rv's own, and the real one stays in use); nothing reaches the real folder until the workspace closes. `WorkspaceSessionID`, `WorkspaceSessionSupervisor`.

**Runtime** — one contained process tree inside a workspace, with its own process group, admission pipes and egress proxy. A workspace can host several; one runtime ending does not close the workspace. `RuntimeSessionID`.

**Agent run** — one agent session as the audit trail groups it: the runtime of a contained launch, else the hook session id a host agent sent. Forwarded as OCSF `actor.session.uid` and `rv_agent_run`; the run's Agent Instance id (when rv minted one) goes as `actor.app_uid` and `rv_agent_instance`. `AuditEvent.agentRun`, `AuditEvent.agentInstance`.

**Backend** — what builds the walls for a runtime. `IsolationBackendFamily` has `.none`, `.seatbelt` (macOS), `.landlock` (Linux: refused before exec, but for the lighter box) and `.microvm`. Both VM guests are `.microvm`; `MicroVMGuest` picks `.linux` (`rv-microvm`) or `.macOS` (`rv-macvm`).

**Lighter box** — a box on a Linux machine that can't run the box's VM: the agent is a program of this machine inside the agent cage (Landlock, seccomp filters and a connector outside it), so it shares the machine's kernel. Weaker than the VM, and started only after a yes at the terminal or with `--lighter`, each time. Not the MCP server cage, which rv uses without asking. `BoxWall.lighter`, `AgentCageProfile`, `LinuxAgentCage`.

**Control path** — a workspace path that rv or git reads or runs later, outside any cage: `.git/hooks`, `.git/config`, `.rv`, `.config/rv`. `ProtectedWorkspacePaths.controlPaths`.

**Run-later path** — agent and editor config in the workspace that a host tool runs or trusts later, outside any cage: `.claude/settings.json`, `.mcp.json`, `.vscode/tasks.json`, `.envrc` and the like. `ProtectedWorkspacePaths.runLaterPaths`.

Seatbelt, the macOS guest and the Linux guest (through read-only mounts) all stop a runtime from writing control paths and run-later paths. Seatbelt and the macOS guest also match case variants (`.MCP.json`); the Linux guest matches exact names only. Each backend also pins the directories on the way to a protected path (`.claude`, `.gemini/config`), so the cage cannot rename one aside and swap in a replacement. All of this comes from one catalog, `ProtectedWorkspacePaths`; each backend turns it into its own form.

**Publish** — copying the private copy back to the real folder when the workspace closes. All names are checked first; one rejected name publishes nothing. On Linux a file that changed both in the copy and in the real folder is rejected. `WorkspacePublishOutcome`, `WorkspacePublishRejection`.

**Recovery** — finishing, on the next start, a close that a crash interrupted: publish, detach the volume, restore the original folder, each step recorded in the lifecycle log. `WorkspaceRecovery`, `WorkspaceRecoveryPlan`.

**Admission** — a runtime asking rv to run one command or one HTTPS GET on its behalf, over pipes only that runtime holds. `RuntimeAdmissionSession`.

**Egress proxy** — the per-runtime loopback proxy every outbound request goes through; it decides allow or deny with `EgressAdmission` against `EgressHostPolicy`. `EgressProxy`, `EgressWire`.

**Dial-address table** — the one range table that says whether an IP address may be dialed: public unicast, listable private (an owner's `allowed_ips` may open it) or never. The egress proxy, the admission GET and the `allowed_ips` parser all ask it; the proxy judges an IPv6 form that embeds an IPv4 address by that IPv4, the other two read it literally. `DialAddress`, `DialJudgment`.

**Egress audit mode** — an owner-signed MCP `sandbox.enforcement: audit`: the egress proxy lets a host outside `sandbox.hosts` through once its would-be block is an `egress.observed` audit event, and denies if that event cannot be written or the server's per-minute budget is spent. The event means "admitted past the host list" (written after SNI, before the dial); a later `egress.denied` means the request still failed. Only the host list relaxes; every other refusal and the dial filter still deny. Needs a verified mcp.json signature; off under an organization policy. Not observe mode, which is per hook host. `EgressAuditMode`.

## CLI

**Command grammar** — the subcommands, options, flags and positionals rv's parser accepts, as ArgumentParser itself describes them. The `@Option` / `@Flag` / `@Argument` declarations are the only place a flag is spelled; help dispatch (is this `--help` rv's, and for which page?) and the help tests read the grammar. `CommandGrammar`.

**Read command** — a command that only looks: it takes the **world** (home, environment, terminal, folder, clock) and returns a reply or a stop. It does not print, ask or reach rvd itself; preflight's `command-shapes` refuses a file that does. `ReadCommand`, `World`, `Reply`.

**Gate command** — a command that changes a setting. It works out one step from the world (say something, or make a `GateChange`: the words, whom to ask, the write) and `GateRunner` does the rest in one order for all of them: ask, write, print. `command-shapes` holds it to that, and a store refuses a loosening nobody approved whatever the command does. `GateCommand`, `GateStep`, `GateRunner`.

**Stop (command)** — why a command ended without doing its work: what, why, what to type next, its reason (failed, usage, needs the owner) and the exit code. It is printed in one place, as prose for a person and as one JSON line for an agent. `Stop`.

**Command table** — every command rv runs, one row each, with its **power**: what running it may do to rv itself (runs an agent, reads, tightens, asks the owner itself, loosens, or its words decide). A row with no power does not compile. The self-protection guard reads the table for a typed command and for one in a script; tests hold the parser, the help pages and the command shapes to it. `CommandLeaf`, `CommandLeaf.Power`.

**Usage row** — one `rv …` line on a help page, declared in the command it describes, beside its parser properties. Tests parse every row with the real parser and check that a command's rows name every option it has. `CommandUsage`, `UsageRows`.

**Front door** — `rv --help`: the box sentence, the five everyday words (`rv claude|codex|agy`, bare `rv`, `rv undo`, `rv why`, `rv keys`) and the ten commands one door down. Every other command still runs and is listed only by `rv help all`; a hidden command is never removed or renamed, and a new name for an old one is an alias in `CommandVocabulary.Alias`. `HelpCatalog.root`, `HelpCatalog.all`.
