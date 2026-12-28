# rv

rv runs your coding agent in its own box, and stops the commands you can't take
back.

An agent runs `rm -rf` one level too high, or `git reset --hard` over work you
hadn't committed, or reads `.env` into a transcript. The usual answer is to sit
there and approve every command. With rv there is nothing to approve: safe work
runs, harmful commands stop, and what goes wrong can come back.

## Install

```sh
curl -fsSL https://rykanv.com/install | sh
```

Then, in your project:

```sh
rv claude
```

Claude Code opens in a small virtual machine, on a copy of your project. Sign in
once, and every box after that is signed in. `rv codex`, `rv opencode`, `rv pi`
and `rv agy` (Antigravity) work the same way.

rv runs on Macs with Apple Silicon and macOS 14 or later, and on Linux. A box on
Linux needs KVM, and we have only tried boxes on Macs so far; everything else works
without it. The installer only takes files that rv's release key signed.

Have 0.3.3 or older? That rv was written in Swift. Take it off with `rv uninstall`
first, and move rv.app from Applications to the Trash if you have it. Its code is at
[christopherkarani/rykanv](https://github.com/christopherkarani/rykanv).

## The box

- **Your folder is copied, not shared.** The agent works on the copy. What a
  build makes again, such as `node_modules`, stays out.
- **Your keys stay outside.** Values in `.env` and files like it become stand-ins
  in the copy. rv puts the real key into a request on its way to the one service
  it belongs to.
- **The box can't reach your computer or your network.** It reaches the internet,
  through rv.
- **It has a browser.** `rv browser` shows you what the agent sees, and lets you
  take over.
- **The work comes home when the agent ends.** `rv undo` takes all of it back. A
  file that you changed meanwhile isn't overwritten: the box's version lands
  beside it. Files that would run by themselves, such as Git hooks, wait for your
  yes.

It is a real virtual machine, run by
[microsandbox](https://github.com/superradcompany/microsandbox). You need no
Docker and no account. The first start downloads what it needs.

## Keys

```sh
rv keys add STRIPE_SECRET_KEY   # rv asks for the key, and it stays hidden
rv run npm test                 # the program gets a stand-in
```

What an agent can read, it can paste into a log or a commit. So the key stays in
your Keychain, or in the keyring on Linux, and the agent only sees the stand-in.
rv takes the real key out of whatever the service answers.

## MCP servers

```sh
rv mcp add linear
```

Every agent on this computer has the server from then on, and none of them sees its
key or sign-in. When a server changes what it tells your agents, the change waits
until you accept it.

## Agents outside the box

Setup adds rv's hook to the agents you have: Claude Code, Codex, Cursor, OpenCode,
Pi, Antigravity, Grok, Hermes, OpenClaw and Muse. From then on rv looks at a command
before it runs. Most run. These stop:

| | For example |
|---|---|
| Deleting your home folder or a disk | `rm -rf ~`, `find / -delete`, `dd of=/dev/disk2` |
| Throwing away Git work | `git reset --hard`, `git clean -fd`, `git push --force` |
| Running a download nobody has looked at | `curl https://… \| sh` |
| Reading your keys | `cat .env`, `cat ~/.ssh/id_ed25519` |
| Turning rv off | `rv uninstall`, writing in `~/.rv` |

The agent gets the reason and a safer way:

```text
✕ rv stopped this · throws away changes you haven't committed
  git reset --hard origin/main
  Safer  git stash  (sets them aside; git stash pop brings them back)
```

If you meant it, run it yourself in your own terminal. rv only stops agents.

Before other commands delete or overwrite something, rv keeps a copy for 14 days:

```sh
rv undo
```

Rules for Terraform, Kubernetes, Docker, AWS, Google Cloud, Azure, Pulumi, GitHub,
GitLab and databases are there when you want them: `rv protect terraform`.

## Every day

```sh
rv              # who is guarded, and what happened today
rv undo         # put back what an agent took away
rv why          # why the last command was stopped
rv log          # what your agents did
rv doctor       # check that everything works
rv upgrade      # get the newest rv; --undo goes back
rv uninstall    # take rv off
```

`rv upgrade` first asks the new version about the commands your agents ran last
week, and shows you where it would answer differently.

## What rv is not

- **Not a wall, outside the box.** The hook reads commands. It doesn't see what a
  script does once it runs, or what `npm install` starts. Use the box when that
  matters.
- **Not complete.** It will miss some harmful commands, and now and then stop one
  you wanted. `rv test "<command>"` tells you what it would do.
- **Not a way to call things back.** Pushes, uploads and calls to other services
  stay done. In a box an agent can still use a key you lent it, for whatever that
  key allows, and it can send your source code out.

[ARCHITECTURE.md](ARCHITECTURE.md) has the full list, in
[section 12](ARCHITECTURE.md#12-what-it-protects-against-honestly).

## Privacy

rv decides everything on your computer. Commands, paths, names and keys never leave
it.

A released rv sends anonymous counts: that an install started and at which step it
ended, that rv was taken off, that a box started, and once a day how many commands ran
and were stopped.
[Section 20](ARCHITECTURE.md#20-what-rv-sends-to-its-makers) lists each of them.
`rv analytics off` ends it, and so does `DO_NOT_TRACK=1`. `rv` also asks GitHub
once a day whether there is a newer version; `RV_NO_UPDATE_CHECK=1` ends that.

## Build it yourself

You need a C compiler, Python 3 and [rustup](https://rustup.rs).

```sh
release/build.sh
sh release/put-in.sh release/out/macos-arm64
```

A build of your own sends nothing. To work on rv, run `cargo test --workspace`, and
read [ARCHITECTURE.md](ARCHITECTURE.md) first.

rv is under the [Apache License 2.0](LICENSE). [NOTICE](NOTICE) names the work of
others in this repository.
