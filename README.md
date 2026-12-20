<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Resources/rv-banner-dark.png">
    <img src="Resources/rv-banner.png" alt="rv" width="640">
  </picture>
</p>

<p align="center">
  rv checks every shell command your AI coding agent runs, and stops the few you can't take back.
</p>

<p align="center">
  <a href="https://github.com/christopherkarani/rv/releases/latest"><img src="https://img.shields.io/github/v/release/christopherkarani/rv?color=0f172a" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-0f172a" alt="Apache 2.0"></a>
  <a href="https://discord.gg/uZn9MDUYKx"><img src="https://img.shields.io/badge/discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
</p>

rv runs on your machine. It hooks into Claude Code, Codex, Cursor and
other agents, reads each command before it runs, and stops the ones that
delete your work, rewrite git history, run a script straight from the
internet, or send a secret off your machine. Everything else runs as
normal. On a Mac, `rv claude` can also run the agent in its own small
virtual machine.

<!-- status: the stop list, stop card and "runs after a copy" below are on main,
     not in v0.3.0. rv claude/codex/agy/pi/opencode are on main, not in v0.3.0. -->

## Install

```sh
curl -fsSL https://rykanv.com/install | sh
```

This downloads rv, checks the release's signed checksums, and runs
`rv setup`. Setup finds the agents on your machine, adds rv's hook to
each one, and starts `rvd`, rv's local service. Run the same line again
to upgrade.

Needs macOS 15 or newer on Apple Silicon, or Linux on x86_64 or arm64
with glibc 2.35 or newer. No Windows. The [install guide](docs/guides/install.md)
covers containers, WSL, pinning a version and uninstalling.

Check that it works:

```sh
rv doctor                     # checks each agent's hook and rvd, and fixes what it can
rv test 'git reset --hard'    # would rv stop this? (nothing runs)
rv try                        # a fake agent runs a bad command in a throwaway repo
```

## What a stop looks like

When an agent runs `git reset --hard` with changes you haven't
committed, the command does not run. The agent gets this back:

```text
✕ Stopped · throws away changes you haven't committed
  git reset --hard origin/main
  Safer  git stash  (sets them aside; git stash pop brings them back)
Don't retry it or reword it. Run the safer command, or tell Sam what you needed.
Only Sam can run the original, in their own terminal.
```

(`Sam` is the machine's owner.) There is no approval prompt and no unlock code. If you meant it, run it
yourself in your own terminal. rv only checks commands that come from an
agent.

`rv why '<command>'` shows which rule matched and why. `rv log` lists
what rv stopped and what it let through.

## What rv stops

rv stops what it can't undo:

| | Examples |
| --- | --- |
| Deleting outside your project, or your home folder | `rm -rf ~`, `rm -rf /`, `find / -delete` |
| Throwing away git work or rewriting a remote | `git reset --hard`, `git clean -fd`, `git stash clear`, `git push --force` |
| Running code from the internet | `curl … \| sh`, `wget … \| python` |
| Reading your secrets or sending them out | `cat .env`, `cat ~/.ssh/id_ed25519`, a script that posts a token |
| Wiping disks | `dd of=/dev/disk2`, `mkfs`, `diskutil eraseDisk` |
| Changing rv itself | editing `~/.config/rv`, killing `rvd`, `rv uninstall` |

Some commands rv can undo. A cleanup inside your project, such as
`rm -rf ./build`, or `git checkout -- <file>` over unsaved changes, runs
after rv keeps a copy. `rv undo` puts it back. A plain `git push` runs.

When rv can't read what a command will do, for example a long inline
Python program, it scans the text for the things above. If none show up,
the command runs after a copy. If rv crashes, times out or can't finish
checking, the command is stopped. rv never lets a command through
because it failed.

Secret files (`.env`, SSH keys, cloud credentials) are also guarded in
the file tools of Claude Code, Cursor and Grok, not only in shell
commands.

This is the default list. 96 rule packs cover more tools (Terraform,
Kubernetes, cloud CLIs, databases, payments). Turn one on with
`rv protect <tool>`, for example `rv protect terraform`. `rv packs`
shows what's on.

## Run the agent in its own box (macOS)

```sh
rv claude        # also: rv codex, rv agy, rv pi, rv opencode
```

This starts the agent in a small Linux virtual machine on your Mac, on
your current project. The agent can't see the rest of your Mac or your
Keychain. You sign in to Claude once inside the box, and every box on the
Mac stays signed in. Your MCP servers, `gh`, and the keys in your `.env`
work inside, but the agent only gets stand-ins for your keys. rv swaps in
the real key when a request leaves the box.

While it runs, `rv undo` takes back the agent's last turn, one turn at a
time. When it exits, rv shows what changed. A second agent in the same
project gets its own git branch, such as `rv/codex-1`.

`rv undo` can't take back pushes, API calls or uploads. The box is not
available on Linux yet. What the box does and doesn't protect is in
[runtime acceptance](docs/security/runtime-acceptance.md).

## Keys your agent never sees

```sh
rv keys add                                            # keep the key you just copied
rv run --secret STRIPE_SECRET_KEY -- npm run deploy    # the command gets a stand-in
```

Keys are kept in your Keychain (macOS) or keyring (Linux). The agent and
the command only ever see a stand-in. rv puts the real key into the
request on its way to the service it belongs to, and removes it from
what comes back. See the [keys guide](docs/guides/secrets-placeholders.md).

## Commands

```sh
rv               # what's running now, and what rv stopped today
rv log           # every command rv checked, newest first; rv log week for the week
rv why '<cmd>'   # which rule matched, why, and a safer way
rv undo          # take back the agent's last turn
rv usage         # what your agents spent today; rv usage 20 a day sets a daily limit
rv term          # full-screen view of agents and stops
rv protect <tool>   # turn on a tool's rules
rv mcp           # put your MCP servers behind rv
rv doctor        # check rv and fix what it can
rv upgrade       # get the newest rv; rv upgrade --undo goes back one version
rv uninstall     # remove rv's hooks, service and files
```

`rv help all` lists every command. Every command takes `--json`.

<!-- status: rv usage, rv upgrade --undo, rv observe and rv auto are in the Mac
     test build (branch claude/project-thread-68epi6), not on main or in v0.3.0. -->

Two switches turn behaviour up or down. Both need Touch ID or your
password at your own terminal to loosen, so an agent can't use them:

- `rv observe on` lets everything run and logs what rv would have
  stopped. Use it to see what rv does before you trust it.
- `rv auto on` adds rv's on-device model, which can stop risky commands
  the rules don't cover. It is off by default. Turning it on downloads
  the model (about 600 MB) and only works on macOS. The model makes
  mistakes, so expect some stops you didn't want.

`rv pause 10m` turns rv off for up to an hour and comes back on its own.

## Works with

Claude Code, Codex, Cursor, Grok, OpenCode, Pi, Hermes, OpenClaw,
Antigravity and Muse. `rv setup` only wires the agents already on your
machine. `rv host list` shows each one and how rv guards it.

## How it works

```text
agent → hook → rvd → rules → runs, runs after a copy, or stopped
```

Each agent calls rv's hook before it runs a shell command or reads a
file. The hook asks `rvd`, a service on your machine, which checks the
command against the rule packs and your settings. rv reads what a command
does, not only its first word: `npm test` is checked against the script
in `package.json` it would actually run. If `rvd` doesn't answer, the
command is stopped and `rv doctor` tells you why.

Agents can't turn rv off, edit its rules, or change its files. That
holds in observe mode too, except that observe lets those commands run
and logs them.

## What rv is not

- **Not a sandbox, outside the box.** rv checks commands before they run.
  It does not watch what a program does once it is running. A program
  that looks harmless and then deletes files will not be caught by the
  hook. `rv claude` and the box are the sandbox part.
- **Not a reviewer.** rv doesn't judge whether the agent's code is good.
- **Not complete.** The rules catch common destructive commands. They
  will miss some, and they will sometimes stop a command you wanted. See
  [known limits](docs/guides/known-limits.md).

## Compared with other tools

[DCG](https://github.com/Dicklesworthstone/destructive_command_guard) and
[CC Safety Net](https://github.com/kenryu42/cc-safety-net) also stop
destructive commands from an agent hook, and rv stops the same way they
do. rv adds `rv undo` for what it lets run, keys the agent never holds,
and a box on macOS.

A container or VM on its own keeps damage away from your machine, but
not from the project inside it: `git reset --hard` still loses your work
there. rv's box runs rv inside it for that reason.

Your agent's own permission prompts work too, if you read every one.
rv is for when you don't.

## Privacy

<!-- status: the notice line and DO_NOT_TRACK are NOT built yet. Release builds
     ship without a PostHog key today, so v0.3.0 sends no analytics at all.
     Merge this section only once both exist. -->

rv decides everything on your machine and never sends your commands,
file paths or keys anywhere.

rv sends anonymous usage counts to PostHog: one event when you install,
then at most one a day with the rv and OS version, how many commands
were allowed and stopped, which packs are on, and which agents are wired.
Setup prints a line saying so. To turn it off, set `DO_NOT_TRACK=1`, or
add `"analytics": {"enabled": false}` to `~/.config/rv/config.json`.

## For teams

rv is free and open source, and stopping commands will stay free.
rv Console is a separate paid product for teams: shared rules, sign-in
with your company account, and history across machines. Ask on
[Discord](https://discord.gg/uZn9MDUYKx) or at [rykanv.com](https://rykanv.com).

## Contributing

rv is written in Swift 6.4 and builds on macOS and Linux:

```sh
git clone https://github.com/christopherkarani/rv && cd rv
swift build --build-tests
swift test
```

Start with [CONTRIBUTING.md](CONTRIBUTING.md). Rule packs are a good place
to help: each one is a JSON file in
[`Sources/RVPacks/Resources/packs`](Sources/RVPacks/Resources/packs).
Report security issues privately, as described in [SECURITY.md](SECURITY.md).

## License

Apache 2.0. See [LICENSE](LICENSE).
