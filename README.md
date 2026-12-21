<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Resources/rv-banner-dark.png">
    <img src="Resources/rv-banner.png" alt="rv" width="640">
  </picture>
</p>

<p align="center">
  rv runs your AI coding agent in its own box, and stops the commands you can't take back.
</p>

<p align="center">
  <a href="https://github.com/christopherkarani/rv/releases/latest"><img src="https://img.shields.io/github/v/release/christopherkarani/rv?color=0f172a" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-0f172a" alt="Apache 2.0"></a>
  <a href="https://discord.gg/uZn9MDUYKx"><img src="https://img.shields.io/badge/discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
</p>

<!-- status: on main but not in v0.3.0: rv claude/codex/agy/pi/opencode, the
     plain stop card, run-after-a-copy. Only in the Mac test build (68epi6):
     the box landing work back by itself + receipt, rv observe, rv usage. -->

One prompt and your API key leaks. One bash command and your disk is
wiped. This already happens: an agent runs `rm -rf` one level too high,
or `git reset --hard` over uncommitted work, or reads `.env` into a
transcript.

The usual answer is to sit and approve every command. rv gives you what
Claude Code's auto mode gives Claude, for every agent you run (Claude
Code, Codex, Cursor, OpenCode, Pi and more), free: no prompts, the safe
work runs, and the commands you can't take back are stopped. Put the
agent in a box, walk away, and come back to a record of everything it
did.

## Install

```sh
curl -fsSL https://rykanv.com/install | sh
```

Then start your agent from your project folder:

```sh
rv claude
```

Claude Code opens in a small Linux virtual machine on your Mac, pointed
at your project. Sign in once and every box on the Mac stays signed in.
`rv codex`, `rv agy` (Antigravity), `rv pi` and `rv opencode` work the
same way.

Needs macOS 15 or newer on Apple Silicon. Linux gets keys, MCP and the
hooks below, but not the box yet. The installer checks each download
against rv's signed checksums, and the macOS binaries are notarized by
Apple.

## The box

`rv claude` boots a Linux micro-VM for your project with Apple's
[Containerization](https://github.com/apple/containerization) framework,
on top of Virtualization.framework. One VM per project. The agent runs
inside it as an ordinary user. Here is what that means in practice.

**Your folder is copied in, not mounted.** The VM gets three sparse ext4
disks: a private copy of your project, a home folder that survives
between runs (so logins and caches stick), and a build disk where
`node_modules`, `.venv`, `target` and `.build` live. Your real folder is
never mounted into the guest and the guest never writes to it. Keys in
`.env` become placeholders in the copy, and the real values stay on the
Mac.

**Every turn is a checkpoint.** After each agent turn (Claude Code's Stop
hook, Codex's notify), the guest commits the tree to a shadow git repo
next to your project. `rv undo` rewinds one turn. You can do it as many
times as you like, while the agent is still running.

**The network goes through rv.** Outbound traffic leaves through rv's
proxy on the Mac: public hosts on ports 80 and 443. Private ranges,
link-local addresses and the cloud metadata address are refused, and
names are resolved by the proxy, not the guest. Requests that carry a
stand-in key go through rv's gateway, which swaps in the real key only
for the service that key belongs to. `gh` talks to GitHub through a relay that applies
rv's GitHub rules, so a force-push over your main branch or deleting a
repository is stopped.

**Work comes home when the agent exits.** rv lands the changes in your
folder, keeps what it overwrote for 7 days, and prints a receipt: files
changed, run time, and tokens for agents that report them. `rv undo`
takes the whole landing back. The VM stops when the last agent leaves,
and pauses while every agent is idle.

**Two agents, one project.** A second agent gets its own git worktree on
a branch such as `rv/codex-1`, in the same VM.

**Limits.** macOS 15+ on Apple Silicon only; Linux has no box yet. What
has left the machine (pushes, API calls, uploads) can't be undone. An
agent with a stand-in can still use that key through rv for the service
it belongs to, which is the point, so give it only the keys the task
needs.

## Keys

```sh
rv keys add                                            # keep the key you just copied
rv run --secret STRIPE_SECRET_KEY -- npm run deploy    # the command gets a stand-in
```

Agents need API keys to do real work, and anything an agent can read it
can paste into a log, a commit or a prompt. So rv keeps your keys in the
macOS Keychain or the Linux keyring. The agent
and its commands only ever see a stand-in. rv puts the real key into the
request on its way to the service it belongs to, and strips it out of
anything that comes back. More in the [keys guide](docs/guides/secrets-placeholders.md).

In the box this is automatic: keys in your project's `.env` are swapped
for stand-ins before the agent starts.

## MCP servers

```sh
rv mcp add       # put the MCP servers your agents already use behind rv
rv mcp           # list them, and what each one can do
```

`rv mcp add` finds the MCP servers in Claude Code, Codex, Cursor and
other apps, and points each app at one `rv` entry instead. From then on
every tool call goes through rv:

- Keys written into an MCP config move into your Keychain, and the
  server gets them from rv.
- rv records each server's tool list when you add it. If a server
  changes its tools later, rv won't run it until you look
  (`rv mcp trust`).
- Servers can run sandboxed: Seatbelt on macOS, Landlock and seccomp on
  Linux.
- You can turn single tools off, for example a server's `delete_repo`.
- `rv mcp connect` signs in to remote servers with OAuth and keeps the
  tokens, so the agent never holds them.
- `rv mcp check` fails if any server goes around rv. It is useful in CI.

Inside the box, the agent reaches your MCP servers through rv, so the
same rules apply. More in the [MCP guide](docs/guides/mcp-gateway.md).

## Hooks for agents outside the box

Not every agent runs in the box. The installer adds rv's hook to the
agents already on your machine (Claude Code, Codex, Cursor, Grok,
OpenCode, Pi, Hermes, OpenClaw, Antigravity, Muse), on macOS and Linux.
From then on rv reads every shell command they run, and every file
Claude Code, Cursor and Grok read, before it happens.

Most commands run as normal. rv stops the ones that can't be undone:

| What it does | For example |
| --- | --- |
| Deletes your home folder, or files outside the project | `rm -rf ~`, `find / -delete` |
| Throws away git work, or rewrites a remote | `git reset --hard`, `git clean -fd`, `git push --force` |
| Runs code straight from the internet | `curl https://… \| sh` |
| Reads your secrets | `cat .env`, `cat ~/.ssh/id_ed25519` |
| Wipes a disk | `dd of=/dev/disk2`, `mkfs`, `diskutil eraseDisk` |
| Turns rv off or edits its rules | `kill rvd`, writing to `~/.config/rv` |

The agent gets a stop card instead of a result:

```text
✕ Stopped · throws away changes you haven't committed
  git reset --hard origin/main
  Safer  git stash  (sets them aside; git stash pop brings them back)
Don't retry it or reword it. Run the safer command, or tell Sam what you needed.
```

There are no prompts to approve and no codes to type. If you meant it,
run the command yourself in your own terminal. rv only checks agents.

Some risky commands can be undone, so rv lets them run after keeping a
copy: a cleanup inside the project like `rm -rf ./build`, or
`git checkout -- file.txt` over unsaved changes. `rv undo` brings the
files back.

rv reads what a command does, not just its first word. `npm test` is
checked against the script in `package.json` that it would really run.
When a command hides its intent, like a long inline Python program, rv
scans the text for the things in the table above.

If rv can't check a command at all, because its service is down or
didn't answer in time, the command is stopped. rv never lets a command
through because rv broke. `rv doctor` finds the problem and fixes what
it can.

## More rules when you want them

The default stops cover git, files and disks. 93 more rule packs cover
Terraform, Kubernetes, AWS, GCP, Azure, databases, Docker, Stripe and
others. Turn one on by name:

```sh
rv protect terraform     # stop terraform destroy and friends
rv packs                 # what's on now
```

To see what rv would do before it stops anything, run `rv observe on`.
Everything runs, and `rv log` shows what rv would have stopped. Turn it
off with `rv observe off`. Both need Touch ID or your password, so an
agent can't flip them.

## Everyday commands

```sh
rv               # what's running now, and what rv stopped today
rv undo          # take back the agent's last turn
rv keys          # keys your agents use but never see
rv log           # every command rv checked, newest first
rv why '<cmd>'   # which rule stopped it, and a safer way
rv usage         # tokens and cost your agents used today; set a daily limit
rv doctor        # check that rv is guarding each agent, and fix what it can
```

`rv help all` lists every command. All of them take `--json`.

## How it works

```text
agent ──▶ hook ──▶ rvd ──▶ rule packs ──▶ run / run after a copy / stop
```

Each agent calls rv's hook before a shell command or a file read. The
hook asks `rvd`, a small service on your machine, which checks the
command against the rule packs and your settings. The box adds a wall around the agent and a gate on what
leaves it. Nothing in this path goes over the network.

## What rv is not

- **Not a full sandbox outside the box.** The hook checks a command
  before it runs. It doesn't watch a program once it is running, so a
  script that looks harmless and then deletes files can get through.
  Use `rv claude` when that matters.
- **Not complete.** The rules catch the common ways agents destroy work.
  They will miss some, and now and then stop a command you wanted. See
  [known limits](docs/guides/known-limits.md).
- **Not a code reviewer.** rv doesn't judge whether the agent's code is
  any good.

## Compared with other tools

[DCG](https://github.com/Dicklesworthstone/destructive_command_guard) and
[CC Safety Net](https://github.com/kenryu42/cc-safety-net) stop
destructive commands from an agent hook, the same way rv does. rv adds
undo, keys the agent never holds, and the box.

A plain container or VM keeps the agent off your machine, but not off
your project: `git reset --hard` inside it still loses your work, and
your keys are still inside with it. rv's box adds undo, stand-in keys
and the push gate.

Your agent's own permission prompts work too, if you read every one.

## Privacy

<!-- status: the setup notice line and DO_NOT_TRACK are not built. v0.3.0
     ships no PostHog key and sends nothing. Merge this only once both exist. -->

rv decides everything on your machine. Your commands, file paths and
keys never leave it.

rv sends anonymous counts to PostHog: one event at install, then at
most one a day with the rv and OS version, how many commands ran and
were stopped, which packs are on and which agents are wired. Setup says
so when you install. Turn it off with `DO_NOT_TRACK=1`, or set
`"analytics": {"enabled": false}` in `~/.config/rv/config.json`.

## Teams

rv is free and open source under Apache 2.0, and stopping commands will
stay free. rv Console is a separate paid product for teams: shared
rules, company sign-in, and history and spend across machines. Ask on
[Discord](https://discord.gg/uZn9MDUYKx) or at [rykanv.com](https://rykanv.com).

## Links

[Install guide](docs/guides/install.md) (containers, WSL, pinning a version, uninstalling) ·
[Troubleshooting](docs/guides/troubleshooting.md) ·
[Contributing](CONTRIBUTING.md) ·
[Security](SECURITY.md)
