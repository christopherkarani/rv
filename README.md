# rv

**Give your agent its own computer. Keep yours.**

Coding agents are most useful when they can install packages, run anything and use
your keys. That is a lot to hand over on the machine you work on. `rv claude` starts
the agent in its own micro-VM instead, on a copy of your project, with stand-ins for
your keys. It works without permission prompts, and the changes come home when it
ends.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/box-dark.svg">
  <img src=".github/box-light.svg" width="860" alt="rv copies your project into a micro-VM, where the agent runs without permission prompts. The agent sees a stand-in for your Stripe key. Every connection goes through rv, which adds the real key only for api.stripe.com. Changes come home at the end.">
</picture>

- **Five agents.** `rv claude`, `rv codex`, `rv opencode`, `rv pi`,
  `rv agy`.
- **Your files stay yours.** The box can't see your home folder, your SSH keys or
  your local network.
- **Keys agents can use and never see.** rv adds the real one on the way to the API.
- **One set of MCP servers.** Sign in once, use them from every MCP agent.
- **Checks outside the box too.** rv stops commands like `rm -rf ~` and
  `git reset --hard` in ten agents.
- **Small and local.** Written in Rust. No daemon, no Docker, no account.

## Quickstart

```sh
curl -fsSL https://rykanv.com/install | sh

cd your-project
rv claude            # or codex, opencode, pi, agy
```

Claude Code opens inside a micro-VM. Sign in once; the next box remembers. Quit as
usual, and its work is in your project. A session might end like this:

```text
✓ rv claude is done  12 min                                    box stopped

  Changed   6 files +61 −12  src/cart.ts · src/api.ts · README.md · …
  Stopped   git push --force origin main
  Held      .husky/pre-commit  in ~/.rv/held/38njr5sj49jq

> Take it all back: rv undo
> Let it in after all: rv held
```

Prefer to work without a VM? Start your agent as usual. Setup has already hooked rv
into it. Codex needs one more step: type `/hooks` and say yes to rv.

| | Micro-VM | Command checks and undo | Shared MCP servers |
|---|:-:|:-:|:-:|
| Claude Code, Codex, OpenCode, Antigravity | ✓ | ✓ | ✓ |
| Pi | ✓ | ✓ | |
| Cursor, Muse | | ✓ | ✓ |
| Grok, Hermes, OpenClaw | | ✓ | |
| Claude Desktop, VS Code, Windsurf, Gemini | | | ✓ |

**Requirements:** macOS 14+ on Apple Silicon, or Linux. The micro-VM needs KVM on
Linux, and has only been tried on Macs so far.

## The box

`rv claude` starts a hardware-isolated VM with
[microsandbox](https://github.com/superradcompany/microsandbox) and puts a copy of
your project in it.

- **Isolated.** Your files and your local network are out of reach. All traffic
  leaves through rv.
- **Conflicts keep your version.** If you and the agent changed the same
  file, yours stays and the box's version lands beside it.
- **Held at the door.** Git hooks, editor tasks and other files that run by
  themselves wait for your yes.
- **Keys swapped out.** rv replaces the keys it finds in `.env` and similar files
  with stand-ins.
- **Set up like home.** Your agent's theme and default model come along, and so do
  Pi packages from npm or Git.
- **One home for each project.** An agent sees the chats of its own project alone. You
  still sign in once for all of them.
- **Browser included.** Agents with MCP can open and test pages. `rv browser` lets
  you watch or take over.

[How a box works →](ARCHITECTURE.md#8-the-life-of-a-box)

## Keys

```sh
rv keys add STRIPE_SECRET_KEY    # paste it once; it goes in your keychain
rv run npm test                  # the tests get a stand-in
```

Anything an agent can read can end up in a log, a commit or a chat. With rv, your
code sees a stand-in with the same shape. Requests to Stripe carry the real key,
requests to any other site carry the stand-in, and rv scrubs the key from the
response.

## MCP servers

```sh
rv mcp add linear
```

Add a server once and every MCP agent has it, with the key and the sign-in kept in
rv. If a server later changes its tool descriptions, agents keep the version you
approved until you accept the new one.

## Command checks

rv reads each command before it runs, in a box and outside one. That takes about 8 ms
on a Mac.

```text
$ git reset --hard origin/main

✕ rv stopped this · throws away changes you haven't committed
  git reset --hard origin/main
  Safer  git stash  (sets them aside; git stash pop brings them back)
```

| Stops | For example |
|---|---|
| Wiping your home folder or a disk | `rm -rf ~`, `find / -delete`, `dd of=/dev/disk2` |
| Losing Git work | `git reset --hard`, `git clean -fd`, `git push --force` |
| Running an unseen download | `curl https://… \| sh` |
| Reading keys | `cat .env`, `cat ~/.ssh/id_ed25519` |
| Turning rv off | `rv uninstall`, writing in `~/.rv` |

`rm -rf dist`, `npm install` and `git push` just run. rv understands the command,
so `grep "rm -rf"` runs too. Meant to do it? Run it yourself: rv only stops agents.

As a safety net, rv copies files before an agent's command deletes or overwrites
them, up to 512 MB a command, and keeps the copies for up to 14 days. `rv undo` puts
them back.

**More rules, off by default:** Terraform, Kubernetes, Docker, AWS, Google Cloud,
Azure, Pulumi, GitHub, GitLab and databases. Turn one on with
`rv protect terraform`.

## Commands

```sh
rv              # who is guarded, and what happened today
rv undo         # restore what an agent took away
rv why          # why the last command was stopped
rv log          # what your agents did
rv term         # all your agents in one window
rv test "…"     # check a command without running it
rv doctor       # find what's broken
rv upgrade      # get the newest version; --undo goes back
rv uninstall    # remove rv; your keys stay
```

## Limits

- **Command checks are a seatbelt.** They read commands, and a script can do things
  its command line doesn't show. For a wall, use a box.
- **Rules miss things.** rv will let some harmful commands through and stop a few
  good ones. [Report either](https://github.com/christopherkarani/rv/issues).
- **A box has internet access.** An agent in it can send your code out, and can use
  a lent key for anything that key allows.
- **Some keys can get in.** rv finds keys by their name and shape and can miss one. A
  key committed to Git stays in the history that goes along.
- **Pushes, uploads and API calls stay done.** Nothing can call them back.
- **Boxes of the same agent share its sign-in.** Each project's box keeps its own chats
  and settings, but what one box does to the sign-in, every project's box gets.

[The full threat model →](ARCHITECTURE.md#12-what-it-protects-against-honestly)

## Privacy

Every decision is made on your machine. A release build sends anonymous counts, such
as installs, box starts and commands stopped per day. It never sends commands, paths,
names or keys. [See every event](ARCHITECTURE.md#20-what-rv-sends-to-its-makers), or
turn it off with `rv analytics off` or `DO_NOT_TRACK=1`. rv also checks GitHub for a
new version once a day; `RV_NO_UPDATE_CHECK=1` stops that.

The installer verifies rv's release signature before it changes anything.

## Build from source

You need a C compiler, Python 3 and [rustup](https://rustup.rs).

```sh
release/build.sh
sh release/put-in.sh release/out/macos-arm64
```

Your own builds send nothing. Contributing? Read
[ARCHITECTURE.md](ARCHITECTURE.md), then run `cargo test --workspace`.

**Upgrading from 0.3.3 or older?** That was
[a separate Swift program](https://github.com/christopherkarani/rykanv). Run
`rv uninstall` first, and move rv.app to the Trash if you have it.

## License

[Apache 2.0](LICENSE). [NOTICE](NOTICE) credits the open source rv builds on.
