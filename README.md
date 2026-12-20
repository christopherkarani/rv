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

<!-- status: rv claude/codex/agy/pi/opencode, the plain stop card and the
     "runs after a copy" behaviour are on main, not in v0.3.0. -->

## Install

```sh
curl -fsSL https://rykanv.com/install | sh
```

Then, in your project:

```sh
rv claude
```

Claude Code starts in a small virtual machine on your Mac, on your
project. You sign in once, and every box on the Mac stays signed in. `rv codex`, `rv agy`, `rv pi` and
`rv opencode` work the same way.

Needs macOS 15 or newer on Apple Silicon. On Linux, rv guards the agents
you already run (below), but there is no box yet.

## What you get

**A wall.** Inside the box the agent works on your project, but it can't
reach the rest of your Mac. When it pushes to GitHub, rv stops a
force-push over your main branch or deleting a repository on the way out.

**Undo.** `rv undo` takes back the agent's last turn, one turn at a time.
It can't take back pushes, API calls or uploads.

**Keys.** `rv keys add` keeps the key you just copied. The agent only
ever gets a stand-in. rv swaps in the real key on its way to the service
it belongs to.

**Stops, for the agents you already run.** The installer also adds rv's
hook to Claude Code, Codex, Cursor, Grok, OpenCode, Pi and others on your
machine, on macOS or Linux. rv then reads every command they run and
stops the ones that lose work for good: `rm -rf ~`, `git reset --hard`
over uncommitted changes, `git push --force`, `curl … | sh`, reading
`.env` or SSH keys. The agent gets this back:

```text
✕ Stopped · throws away changes you haven't committed
  git reset --hard origin/main
  Safer  git stash  (sets them aside; git stash pop brings them back)
Don't retry it or reword it. Run the safer command, or tell Sam what you needed.
```

No prompts, no codes. If you meant it, run it yourself in your terminal.
Everything else runs, and when rv isn't sure, it keeps a copy first so
`rv undo` can put it back. If rv can't check a command at all, for
example because its service is down, the command is stopped.

## Commands

```sh
rv               # what's running, and what rv stopped today
rv undo          # take back the agent's last turn
rv keys          # keys your agents use but never see
rv log           # everything rv checked
rv why '<cmd>'   # why rv stopped something, and a safer way
rv doctor        # check rv is working, and fix what it can
```

`rv help all` lists the rest.

## What rv is not

- Not a code reviewer. It doesn't judge the agent's work.
- Not complete. It catches common destructive commands, misses some, and
  sometimes stops one you wanted. See [known limits](docs/guides/known-limits.md).
- Outside the box, it checks commands before they run but doesn't watch
  a program once it is running.

## Privacy

<!-- status: notice line and DO_NOT_TRACK are not built; v0.3.0 ships no
     PostHog key and sends nothing. Merge this only once both exist. -->

rv decides everything on your machine. Your commands, file paths and
keys never leave it. rv sends anonymous counts (version, how many
commands ran and were stopped, which agents are wired) to PostHog. Turn
that off with `DO_NOT_TRACK=1`.

## More

[Install guide](docs/guides/install.md) ·
[Keys](docs/guides/secrets-placeholders.md) ·
[What the box covers](docs/security/runtime-acceptance.md) ·
[Troubleshooting](docs/guides/troubleshooting.md) ·
[Contributing](CONTRIBUTING.md) ·
[Security](SECURITY.md)

rv is free and open source under Apache 2.0. rv Console, for teams, is a
separate paid product: [rykanv.com](https://rykanv.com).
