# What is new in rv

Each version has a heading with its number alone, such as `## 0.4.0`.
`release/notes.sh` takes the text below it for the page of the release.

## Not out yet

- Each project's box has a home of its own, so an agent sees the chats of its
  own project alone. You still sign in once for all of them. Chats from earlier
  boxes wait in `~/.rv/box/home-before`, because rv can't say which project they
  were for.
- Pi in a new box offers its sign-in: the command stands there, and you press
  Enter. After that Pi is on your own model.
- A sign-in to xAI reaches the agent in a box also when xAI's page hands it over
  by itself. And rv says "signed in" about Pi only once somebody did.
- Many rv programs can start at once on a Mac. macOS was then too busy to say
  which certificates it trusts, and rv gave up. Now rv waits for the answer.
- More ordinary commands run: `git branch -D` when another branch keeps the
  commits, `git reset --hard` right after a check that nothing is unsaved,
  deleting the branch of a pull request right after `gh pr merge`, and deleting
  the build folder of another project.
- rv knows a `.env` file also when another command hands on its name.
- rv sees in more ways that a script runs the text it is given.
- rv writes down which sites each box reached, with a key or without one: the
  host and how often, never what was sent. `rv log` shows them.

## 0.4.0

rv is new from the ground up. It is written in Rust now: one small program, with
nothing that runs in the background.

- **A box for your agent.** `rv claude`, `rv codex`, `rv opencode`, `rv pi` and
  `rv agy` start the agent in a small virtual machine, on a copy of your project.
  The work comes home when the agent ends. `rv box` lists the open ones.
- **A guard for ten agents.** Harmful commands stop, with the reason and a safer
  way. Everything else runs, and rv never asks.
- **`rv undo`** puts back what an agent deleted or wrote over.
- **Keys that agents use and never see.** They work with a stand-in, and rv puts
  the real key in on its way to the one service it belongs to.
- **MCP servers for every agent.** `rv mcp add linear` signs in once.
- **`rv term`** shows all your agents in one window.
- **`rv upgrade`** gets the newest version, tries it first, and only then
  switches. `rv upgrade --undo` goes back.

Get it with `curl -fsSL https://rykanv.com/install | sh`. If you have 0.3.3 or
older, take it off with `rv uninstall` first, and move rv.app from Applications to
the Trash if you have it. Your old settings are not carried over.

Good to know:

- It needs a Mac with Apple Silicon and macOS 14, or Linux. A box on Linux needs
  KVM, and we have only tried boxes on Macs so far.
- A released rv sends anonymous counts, never commands, names or paths.
  `rv analytics off` ends that.
