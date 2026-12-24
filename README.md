<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Resources/rv-banner-dark.png">
    <img src="Resources/rv-banner.png" alt="rv" width="1280">
  </picture>
</p>

<h3 align="center">Your agent gets its own computer. You keep yours.</h3>

<p align="center">
  <code>rv claude</code> starts Claude Code in its own box on your Mac, signed in and ready.<br>
  rv holds the keys, puts back what went wrong, and still guards the agents you run outside it.
</p>

<p align="center">
  <a href="https://github.com/christopherkarani/rv/releases/latest"><img src="https://img.shields.io/github/v/release/christopherkarani/rv?color=0f172a" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-0f172a" alt="Apache 2.0"></a>
  <img src="https://img.shields.io/badge/macOS%2015%2B%20%C2%B7%20Linux-111827" alt="macOS 15+ and Linux">
  <img src="https://img.shields.io/badge/rule%20packs-89-7928ca" alt="89 rule packs">
  <a href="https://discord.gg/uZn9MDUYKx"><img src="https://img.shields.io/badge/discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#what-rv-does">What it does</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="docs/guides/README.md">Guides</a> ·
  <a href="https://rykanv.com/docs/introduction">Docs</a> ·
  <a href="https://discord.gg/uZn9MDUYKx">Discord</a>
</p>

<p align="center">
  <img src="docs/assets/readme/rv-test.svg" alt="rv test lets git status run and stops git reset --hard and cat .env" width="800">
</p>

Coding agents are fast, and most of what they run is fine. But one
`git reset --hard` with work you haven't committed, one `rm -rf ~`, or one
`cat .env` pasted into a transcript is enough to ruin a day.

**rv sits in your agent's tool hook and checks every shell command and
file read before it runs.** The safe ones run as normal. The one you'd
regret is stopped, with the reason and the rule that caught it. Only you
can let it through, with Touch ID or your password. The agent can't
approve itself.

Every decision happens on your machine. No account, and your commands
never leave it.

## The words you'll use

```sh
rv claude        # your agent in its own box, signed in (also codex, agy, pi, opencode)
rv               # what's running now, and anything waiting on you
rv undo          # take back the agent's last turn (not pushes, API calls or uploads)
rv keys          # keys your agents use but never see; rv keys add keeps the one you copied
```

Nine more are one door down in `rv --help`. `rv help "undo a delete"`
finds a command by the job you want done, and `rv help all` lists every
command. Older names (`rv keep`, `rv week`, `rv login`, …) still work.

## Install

```sh
curl -fsSL https://rykanv.com/install | sh
```

The installer checks the release's signature, puts rv in place and runs
`rv setup`, which finds the agents on this machine, wires their hooks and
starts rv's local service. Run the same line again to upgrade. Every
release is signed, and the macOS build is notarized by Apple. `rv doctor`
proves rv is really guarding each agent, and fixes what isn't.

Then watch it work. `rv try` makes a throwaway repo, has a fake agent
run `git reset --hard` on it, and shows rv stopping it. `rv test` checks
any command without running it:

```sh
rv test 'git reset --hard'   # BLOCKED  core.git:reset-hard
rv test 'git status'         # ALLOWED
```

That's it. Next time your agent reaches for a destructive command, rv
stops it and tells the agent why.

> **One posture.** rv stops only what can't be taken back; the rest runs,
> and rv first keeps a copy of the files it deletes or writes over
> ([what `rv undo` keeps](docs/guides/known-limits.md#what-rv-undo-keeps)).
> To loosen rv for a while, `rv pause 10m` (or `30m`, `1h`) asks for you and
> comes back on its own.

Requirements: macOS 15+ on Apple Silicon, or Linux (x86_64 or aarch64,
glibc 2.35+). The installer checks the rest and tells you what's missing.
The [install guide](docs/guides/install.md) covers containers, WSL,
pinning a version and uninstalling.

## Works with

**Claude Code** · **Codex** · **Cursor** · **Grok** · **OpenCode** ·
**Pi** · **Hermes** · **OpenClaw** · **Antigravity** · **Muse**

`rv setup` only wires the agents already on your machine. One policy
covers all of them, and `rv host list` shows each one.

## What rv does

### Stops the command you'd regret

89 rule packs cover git, the filesystem, disks, cloud CLIs, Kubernetes,
Terraform, databases, CI, payments and more. Three are on from day one:

| On by default | Stops things like |
| --- | --- |
| `core.git` | `git reset --hard`, `git push --force`, `git clean -fd`, `git checkout -- .`, `git stash clear` |
| `core.filesystem` | `rm -rf /`, `rm -rf ~`, `find / -delete` |
| `system.disk` | `dd` onto a disk, `mkfs`, `wipefs`, `diskutil eraseDisk` |

Secret files such as `.env`, SSH keys and cloud credentials are guarded
too, in shell commands and in the agent's own file tools.

`rv packs` lists every tool rv knows: type a tool or a command you're
worried about, and Enter turns it on. `rv protect` shows what's on, and
`rv protect <tool>` protects one straight away. Packs read what a command *does*, not just its
first word, so `npm test` can't hide a payload: rv checks the scripts in
`package.json` that it would actually run.

When something is stopped, `rv why '<command>'` shows the rule, what
it would have destroyed, and a safer way to do it. `rv log` lists every
decision, newest first.

### Your agents use your keys. They can never leak them.

```sh
rv secrets set STRIPE_SECRET_KEY                       # hidden prompt, kept in your Keychain or keyring
rv run --secret STRIPE_SECRET_KEY -- npm run deploy    # the command sees a stand-in, never the key
```

The agent and the command only ever hold a stand-in. rv swaps in the real
key on its way to the API it belongs to, and scrubs it from everything that
comes back. Values can come from Keychain, 1Password, Vault, AWS, GCP,
Azure, Infisical or Bitwarden, and `rv secrets scan` catches keys before
they land in a commit.
→ [Secrets guide](docs/guides/secrets-placeholders.md)

### Your agents can use any tool. Nothing bad happens.

`rv mcp serve` puts your MCP servers behind one gateway. You decide which
tools run, which ask you first, and which never run. Tool definitions stay
exactly as you reviewed them (`rv mcp trust`), servers can run sandboxed,
and `rv mcp check` fails if anything goes around rv.
→ [MCP gateway guide](docs/guides/mcp-gateway.md)

### Gives your agent its own computer (macOS)

`rv claude` (or `rv codex`, `rv agy`, `rv pi`, `rv opencode`) starts the
agent in a small Linux virtual machine on your Mac, on a live copy of your
project. Claude signs in once and every box on the Mac stays signed in.
Your MCP servers, `gh` and the keys in your `.env` work inside, but the
agent only ever holds stand-ins; rv keeps the real keys. It can't reach
the rest of your Mac or your Keychain.

While it runs, `rv undo` takes back its last turn, one turn at a time.
When it exits, rv shows what changed and asks before bringing the work
home (dropped work waits 7 days in a trash). A second agent in the same
project gets its own git branch, such as `rv/codex-1`.
→ [What the box does and doesn't cover](docs/security/runtime-acceptance.md)

### Keeps the receipts

Every stop, override and change to rv's own rules lands in a hash-chained
audit log. `rv audit verify` proves nothing was edited out, and
`rv audit export --format ocsf` hands it to your SIEM.
→ [Audit log guide](docs/guides/audit-log.md)

## When rv stops something you meant

Run the command yourself, in your own terminal. rv only stops agents, and
it doesn't use codes. `rv why` says which rule stopped it:

```sh
rv why 'git reset --hard'
```

For a permanent exception, add the rule to your allowlist:

```sh
rv allowlist add core.git:reset-hard --reason 'I commit first'
```

That asks for Touch ID or your password, so an agent can't do it. The
same check guards every command that loosens rv.

If an agent is blocked and you don't know why, `rv doctor` finds what's
wrong and offers to fix it. The
[troubleshooting guide](docs/guides/troubleshooting.md) lists every
message rv can show.

## How it works

```text
agent ──▶ hook ──▶ rvd ──▶ rule packs ──▶ your policy ──▶ runs / stopped
                   local     89 packs,      allowlist
                   daemon    safe first
```

Every shell and file-tool call from every agent goes to one local daemon,
`rvd`, and through one pipeline. A few rules hold everywhere:

- **Stops are the stop list.** A call stops when a stop-list rule
  matches it. If the daemon is not running, the call runs and rv notes
  the gap (`rv doctor` shows how long it wasn't checking). If it is
  running but doesn't answer in time, the call stops; so does a daemon
  that isn't the one it should be, or a reply rv can't read.
- **A stop is a floor.** Nothing later in the pipeline can turn a pack's
  stop into a yes. Only you can, with your own Touch ID or password.
- **Nothing leaves your machine.** Commands are decided locally. The audit
  log records the rule and the agent, never your command text.
- **rv protects itself.** Agents can't turn rv off or edit its rules, also
  while `rv pause` is on. Only `rv observe on` lets everything run, rv's own
  files and your secret files included; it takes your Touch ID or password
  too.

On macOS, an optional on-device model can add a second opinion. It can
only make a verdict stricter, never looser.

For the module map, see [the architecture map](rv-architecture-map.pdf)
and [`docs/architecture`](docs/architecture).

## Why not just…

| | rv | Your agent's permission prompts | A container or VM |
| --- | :-: | :-: | :-: |
| Stops `git reset --hard` before it runs | ✅ | if you read every prompt | ❌ the damage happens inside |
| One policy for 10 agents | ✅ | ❌ set up per agent | — |
| Reads what a command does, not its prefix | ✅ 89 packs | ❌ prefix rules | — |
| Agent never holds your real API keys | ✅ | ❌ | only if you don't mount them |
| Per-tool rules for MCP servers | ✅ | partly | ❌ |
| Agent can't approve its own override | ✅ Touch ID / password | ❌ in auto-approve modes | — |
| Keeps your normal dev loop | ✅ | ✅ | ❌ |
| Tamper-evident log of every stop | ✅ | ❌ | ❌ |

rv works alongside a sandbox, not instead of one. `rv claude` gives your
agent both: rv's own box, with rv guarding inside it.

## One door down

```sh
rv log                # every run and what rv stopped; rv log week for your week
rv why '<cmd>'        # which rule, why, and a safer way
rv protect terraform  # turn on a tool's rules; or say one: rv protect "never force-push to main"
rv mcp                # your MCP servers, behind rv
rv doctor             # check everything, and fix what it can
rv connect            # link this machine to your team's rv Console
rv pause              # pause rv for up to an hour with Touch ID
rv uninstall          # remove rv's hooks, service and binaries
rv try                # watch rv stop a fake agent in a throwaway repo
```

A few more you may want: `rv test '<cmd>'` (would rv stop this?),
`rv auth <app> login` (app sign-ins), `rv scan` (what would rv have
stopped in past agent sessions?), and `rv observe on` (stop nothing, log
what rv would have stopped). `rv help all` lists everything. Every command
speaks `--json` for scripts and agents. The old names (`rv explain`,
`rv host mode`) still work.

<details>
<summary><b>Platform support</b></summary>

| | macOS 15+ (Apple Silicon) | Linux (x86_64, aarch64) |
| --- | :-: | :-: |
| Stops, packs, `rv test`, audit log | ✅ | ✅ |
| `rv run --secret` (stand-ins for one command) | ✅ | ✅ (Linux 5.9+) |
| MCP gateway | ✅ | ✅ |
| MCP server sandbox | ✅ Seatbelt | ✅ Landlock + seccomp (Linux 6.7+) |
| `rv claude` and the other box agents | ✅ micro-VM | — |
| On-device model | ✅ | — (packs only) |

Details and edge cases: [install guide](docs/guides/install.md) ·
[known limits](docs/guides/known-limits.md).
</details>

<details>
<summary><b>Privacy</b></summary>

rv decides everything on your machine and never sends your commands,
paths or secrets anywhere. It does send anonymous usage counts: one event
at install, then at most one a day with the rv and OS version, how many
calls were allowed and stopped, which packs are on, and which agents are
wired. If you answer why you are leaving when you uninstall, it sends that
one digit too. Turn them off with `"analytics": {"enabled": false}` in
`~/.config/rv/config.json`.
</details>

## Roadmap

What's coming next, in the open:

- **Answer from anywhere.** Approve or refuse an agent's ask from your
  phone or with Touch ID, not only at the terminal.
- **A Mac for your agent.** A macOS box, for agents that need Xcode or
  Mac apps.

## Words rv uses

| Word | What it means |
| --- | --- |
| ✕ stopped | rv stopped the command. It did not run. |
| ◐ would stop | rv logged it and let it run. |
| ✓ ran | It ran. rv had no objection. |
| ⏺ asks | It waits for a person to say yes. |
| > next | The one command to type next. |
| ◆ rv | rv speaking. |
| guarding | rv's one posture: it stops what can't be taken back. |
| rule | One pattern rv checks a command against. |
| pack | A named set of rules, such as `core.git`. |
| incomplete | rv could not finish checking, so it stops the command. |

`rv why --help` prints the same list.

## For teams

rv is free and open source for everything on your machine, and stays that
way: we will never charge for a stop. **rv Console** is a separate,
commercial fleet view for teams (shared rules, SSO, history), fed by the
open `rv audit forward` and `rv report --json`. Signed organization
policy, which can only tighten rules, is in rv itself. Ask about early
access on [Discord](https://discord.gg/uZn9MDUYKx) or at
[rykanv.com](https://rykanv.com).

## Contributing

rv is Swift 6.4 and builds on macOS and Linux:

```sh
git clone https://github.com/christopherkarani/rv && cd rv
swift build --build-tests
swift test
```

Start with [CONTRIBUTING.md](CONTRIBUTING.md) and the domain words in
[CONTEXT.md](CONTEXT.md). New rule packs are one of the best places to
help: each one is a JSON file in
[`Sources/RVPacks/Resources/packs`](Sources/RVPacks/Resources/packs).
There's a Python SDK in [`sdk/python`](sdk/python).

Found a security issue? Please report it privately, as described in
[SECURITY.md](SECURITY.md).

## License

Apache 2.0. See [LICENSE](LICENSE).

<p align="center">
  <br>
  If rv saved you from a bad command, a ⭐ helps other people find it.
</p>
