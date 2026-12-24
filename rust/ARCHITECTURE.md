# rv in Rust

Written 24 December 2026. The workspace in this folder compiles, passes its
tests, and already answers `rv hook claude` end to end. [LANES.md](LANES.md)
splits the rest of the work.

Every number here was measured that day on a 4-core Linux machine without a
hypervisor. What could not be measured there is in
[What is not proven yet](#what-is-not-proven-yet).

## 1. What rv promises

Correct this list if it is wrong. Everything else follows from it.

1. **Guard.** The agent's hook sends every shell command, file read and file
   write to rv. When a rule on the stop list matches, rv stops it and shows one
   plain card: what would have happened, and what to do instead. Everything
   else runs.
2. **Undo.** Before a command deletes or overwrites something, rv keeps a
   copy. `rv undo` puts it back.
3. **Keys.** `rv keys add`, then `rv run`. The agent holds a stand-in. rv puts
   the real key in on its way to the one API it belongs to, and takes it out of
   whatever comes back.
4. **Box.** `rv claude` (also `codex`, `opencode`, `pi`, `agy`) runs the agent
   in its own small machine, on a copy of the project, with stand-in keys. It
   asks before it brings work home.
5. **Log.** Every decision is written down on this computer. `rv log`,
   `rv why` and `rv test` read it and explain it.

Not in the core: rv term, the menu bar, the AI judges, analytics, the
enterprise console, MCP servers behind rv, Touch ID, policy documents and
approvals. Section 11 says what that loses.

## 2. The shape

There is one program, `rv`. It has no daemon.

```
 ON EVERY COMMAND                               lives for about a millisecond
 ┌────────┐  request   ┌──────────────────────────────────────────┐
 │ agent  │──────────▶ │ rv hook claude                           │
 │        │            │  read ▸ judge ▸ keep a copy ▸ log ▸ answer│
 │        │ ◀──────────│  the rule packs are inside the program    │
 └────────┘ run / stop └───────┬──────────────┬───────────────────┘
                               ▼              ▼
                          ~/.rv2/undo    ~/.rv2/log


 rv run <program>                               lives as long as the program
 ┌─────────────────────────┐  stand-in   ┌──────────────┐  real key  ┌─────┐
 │ your program            │───────────▶ │ key swap     │──────────▶ │ API │
 │ STRIPE_KEY=<stand-in>   │ ◀───────────│ (a thread of │ ◀──────────│     │
 └─────────────────────────┘  scrubbed   │  the rv run) │            └─────┘
                                         └──────▲───────┘
                                                │ Keychain / Secret Service


 rv claude                                      lives as long as the box
 ┌─────────────────────────┐             ┌──────────────┐
 │ micro-VM (msb)          │  all TCP    │ the same     │──────────▶ internet
 │  claude + its own rv    │───────────▶ │ key swap     │
 │  /work = project copy   │             └──────────────┘
 └───────────┬─────────────┘
             │ at the end: a list, your yes, then copy home (undo keeps
             ▼ what it replaces)
        your project
```

Three rules hold it together.

- **The guard needs nobody.** The hook process reads the command, decides and
  ends. Nothing has to be running, so nothing can be down, slow or hung. The
  packs are compiled into the program, so nothing has to be loaded either.
- **Long-lived parts belong to the command you typed.** The key swap is a
  thread inside `rv run` or `rv claude`. The box is its child process. When
  that command ends, they end.
- **When those die, the guard does not notice.** A program that loses the key
  swap gets connection errors, never the open internet and never a real key. A
  box that dies leaves its project copy on disk. The guard keeps answering,
  because it never talks to either.

## 3. The crates

Ten small crates. "Now" counts the lines in `src` today, comments included.
"Done" is my estimate when the lanes finish. The Swift rv is 340,000 lines.

| Crate | Its one job | Stands on | Now | Done |
|---|---|---|---|---|
| `rv-core` | The shared words: call, verdict, stop card, paths, config, errors, hiding credentials in text | serde, thiserror | 830 | 1,200 |
| `rv-shell` | Shell text in, a list of commands out | brush-parser | 1,500 | 1,900 |
| `rv-guard` | A call in, run or stop out | fancy-regex, memchr | 1,500 | 3,300 |
| `rv-hooks` | Each agent's request and answer format, and its settings file | serde_json | 270 | 1,300 |
| `rv-undo` | What would be lost, keep it, put it back | reflink-copy, your own `git` | 225 | 1,300 |
| `rv-keys` | Key store, stand-ins, key swap, scrubbing | rustls, hyper, rcgen, keyring-core, age | 1,320 | 2,300 |
| `rv-box` | Project copy, box, bringing work home | microsandbox (`msb`) | 410 | 1,600 |
| `rv-log` | One JSON line per decision | serde_json, jiff | 250 | 300 |
| `rv-cli` | The `rv` command and its screens | clap, anstream | 670 | 2,000 |
| `rv-testkit` | Reads the Swift rv's corpora for the tests. Not shipped | serde_json | 280 | 300 |

About 15,000 lines when done, plus tests.

Who may use whom: `rv-core` uses nobody. `rv-shell` uses `rv-core`. `rv-guard`
and `rv-undo` use both. `rv-box` uses `rv-keys` and `rv-undo`. `rv-cli` uses
everything. No crate reaches upward, and the guard cannot see keys or boxes.

The calls that matter:

```rust
rv_shell::read(text, &limits)            -> Reading       // commands, and what could not be read
rv_guard::judge_in_time(&call, &around, DEADLINE) -> Judgement
rv_hooks::codec(host).read(&bytes)       -> Request       // .run() and .stop(&stop) answer
rv_undo::losses(&reading, start, home)   -> Vec<Loss>     // pure, no disk
Keeper::keep(..) / put_back(id)                           // the disk half
Loan::new(key, value)                    -> Loan          // makes the stand-in
Proxy::start(loans, on_use, outside)     -> Proxy         // the key swap; dropping it ends it
Engine::run(&boot, &proxy)               -> ExitStatus    // the box
home::changes(&copy) / bring_home(..)
Log::at(folder).add(&entry) / newest(..)
```

`unsafe` is forbidden in every crate. Warnings are errors. The clippy lints
for `unwrap`, `panic` and out-of-range indexing are on, because a panic in the
hook is a stop the agent did not earn.

## 4. How the guard decides

A command stops only when a stop-list rule matches it, or when it is built so
that rv cannot finish reading it. There are no modes, no "ask", no codes and no
judge. The list is the one you picked on 21 December.

### The order

Outside the guard, in `rv hook <agent>`:

1. Read the request, at most 16 MB. A tool rv does not guard runs. A request
   that does not parse stops, and the card says to run `rv doctor`.
2. Find rv's folder from where the program itself sits. No environment
   variable can move it, because a project's agent settings can set variables
   for the hook. Read `config.json`. When it is missing or damaged, the three
   packs that are always on still apply, and nothing extra stops.
3. Hand the call to a worker thread with a 64 MB stack, and wait at most 1.5
   seconds.

Inside the worker, for a shell command:

4. **Length.** More than 65,536 bytes stops.
5. **Reading.** `rv-shell` turns the text into commands. It follows `sudo`,
   `env`, `xargs`, `sh -c`, `eval`, `$(…)`, here-documents and pipes into a
   shell, and it tracks `cd`. More than 100 nested brackets, 12 levels of
   `sh -c` or 2,000 commands stops. Text that does not parse is cut into pieces
   by a simple cutter and marked "could not read". That alone never stops.
6. **Each command, in order:**
   1. Rules written in code: rv itself, key files, other agents' settings, Git,
      home and system folders.
   2. A command that only asks for help (`mkfs --help`) skips the packs.
   3. Text that is only data is taken out: a commit message, a search pattern,
      what `echo` prints, the quoted part of `rv why '…'`.
   4. Every pack that is on: first a quick look for the words a match must
      contain, then the pattern. A pack's own "safe" patterns clear that pack
      for that command.
   5. Each match is weighed against the cuts below.
7. When the text did not parse, the packs also search the whole text as
   written.
8. Pack rules that name an operator, such as `curl … | sh`, search the commands
   joined back together.
9. The fork-bomb shape is looked for in the text as written.
10. **The answer.** Matches of medium or low severity never stop. Matches with a
    cut never stop. If any other match is left, the command stops. The card
    shows the worst one, and the first among equals.

A file read or write by the agent's own tool skips 4 to 9 and asks only the
place rules: key files, rv's folder, other agents' settings, home settings and
system folders. Links are followed and upper and lower case are the same,
because they are on a Mac.

### When something goes wrong

| What | Answer | Why |
|---|---|---|
| rv cannot read part of the command | Run, and log it | Your rule: only the stop list stops |
| Too long, too nested, too many commands | Stop: "split it into smaller commands" | Otherwise padding hides the harmful part |
| 1.5 seconds passed | Stop | The same |
| A pattern used up its 1,000,000 steps | Stop | The same |
| The guard panicked | Stop: "made rv fail while checking it" | An unearned stop is better than a missed one |
| The request does not parse | Stop: "couldn't read this request" | As the Swift rv does today |
| `config.json` is damaged | Judge with the three core packs | A bad file must not stop ordinary work |
| No copy could be kept, or the log is full | Run | Copies and the log are best effort |
| The `rv` program is missing, killed or broken | Stop: "rv is missing or broken" | Claude would run the command. So the line rv puts in the agent's settings is a small shell line that turns every odd ending into a stop. Today's rv stops here too |
| The hook line itself is gone from the agent's settings | **The agent runs the command** | Nothing asks rv any more. `rv doctor` finds it, and the first rules of step 6 keep agents from causing it |

### The cuts

A match runs after all in exactly these cases. Each is one variant of `Cut`, is
written to the log, and is shown by `rv test`.

| Cut | Example that runs |
|---|---|
| Minor | any rule the pack calls medium or low |
| PlainPush | `git push origin feature`, without force, delete or mirror |
| InsideProject | `rm -rf dist` in the project, when a delete rule matched |
| Temporary | deletes under `/tmp` |
| HarmlessDisk | eleven disk commands that lose nothing, such as `losetup` |
| ElsewhereInHome | `make > ~/work/build.log`, `mv ~/a ~/b` |
| UnknownTarget | `> "$LOG"` |
| CopiedFirst | `git checkout -- one-file.txt`, after a copy |

### Why these two libraries

The packs hold 1,758 patterns, and 789 of them use look-around, which Rust's
standard `regex` crate does not have. `fancy-regex` compiled all of them and
gave the same answer as ICU, the engine the Swift rv uses, on 18.1 million
checks. The quick look then lets only 23,360 of 7.2 million checks (0.3%) reach
a pattern at all, and it never hid a match.

`brush-parser` read 2,045 of the 2,048 corpus commands that a real shell
accepts. It has two dangerous
habits. It overflows its stack near 3,000 nested brackets, and an unclosed
bracket makes it exponentially slow. `rv-shell` checks for both before calling
it.

## 5. The life of a command

`git reset --hard` in a project, asked by Claude:

1. Claude starts `/Users/you/.rv2/bin/rv hook claude` and writes JSON to it.
2. `rv-hooks` reads the command, the folder and the session.
3. `rv-shell` returns one command with three words.
4. `core.git:reset-hard` matches. No cut applies.
5. The log gets one line.
6. Claude gets the stop card. It says what would have happened ("throws away
   changes you haven't committed"), what is safer (`git stash`), and not to try
   the same thing in other words.

`rm -rf dist` instead matches `core.filesystem:rm-rf-general`, gets the cut
InsideProject, and runs. Before the answer goes out, rv keeps `dist`. The log
line carries the copy's id, which is also what `rv undo` and `rv why` take.

Most commands match nothing. For those the whole thing, from process start to
process end with the log written, took 0.46 ms.

## 6. The life of a copy

1. `losses()` reads the same parsed command and lists what it takes away:
   paths, uncommitted changes, a branch or stash. It never looks at the disk. A
   target rv cannot name (`rm -rf "$DIR"`) is not listed, and the command runs.
2. The keeper copies those things into `~/.rv2/undo/<id>/`. On APFS, Btrfs and
   XFS this is a clone, which takes no space and almost no time. Elsewhere it is
   a real copy.
3. It may spend 2 seconds, 50,000 files or 512 MB. After that it stops copying,
   records what is missing, and the command runs.
4. For Git it copies the changed files and remembers where branches pointed. It
   asks your own `git` what changed. It never writes into the project's Git
   data.
5. `copy.json` is written last. A folder without one is unfinished and gets
   swept. rv keeps 14 days or 5 GB, whichever is less.
6. `rv undo` first keeps what stands there now, then puts the copy back. So an
   undo can be undone.

## 7. The life of a key

1. `rv keys add STRIPE_SECRET_KEY` asks for the value on the terminal and puts
   it in the Keychain, or the Secret Service on Linux. `keys/index.json` gets
   the name, the sites it may go to and the project it was added in. It never
   gets the value. The value is kept together with its name and sites, so an
   edit to the index cannot send a key elsewhere.
2. `rv run npm test` lends the keys that were added in this project: its Git
   repository, or the folder itself without one. Another project gets a key
   when a person runs `rv keys add` there and says yes; the value is not typed
   again. A key added in the home folder works everywhere. rv makes a stand-in
   for each, with the same length and the issuer's beginning (`sk_live_…`), so
   programs that check the shape are content.
3. It starts the key swap on `127.0.0.1` with a password only this run knows,
   and a certificate authority made for this run. That authority may only vouch
   for the key's own sites, and its private key never touches the disk.
4. The program starts with stand-ins in its environment, and with the variables
   that send it through the key swap.
5. A connection to `api.stripe.com` is opened and read. The real key goes into
   headers, Basic sign-in and the address. A connection to any other site is
   passed through unread, so the stand-in arrives there and is worthless.
6. The answer is scrubbed on the way back, streaming answers included. A real
   value that the API echoes becomes the stand-in again. The last word of a
   chunk waits for the next chunk, because it may be the beginning of a value.
   Any word waits, not only a matching one: otherwise a program that has its own
   text repeated could learn the key letter by letter.
7. The program ends, the swap ends, and the stand-in means nothing.

What the swap refuses: a site whose real certificate is not valid, a request
whose `Host` header names another site than the connection, a compressed answer
it cannot look into, and callers without the password. rv's own trust in a
certificate comes from the system's list. It ignores `SSL_CERT_FILE` and its
like, which an agent can set.

An AWS secret key is never sent; it signs. For those the swap checks which
service and region the request names and signs again with the real pair, using
Amazon's own `aws-sigv4` library.

**One gap on a Mac.** Programs written in Go (`gh`, `terraform`, the Stripe
CLI) ask macOS which certificates to trust and ignore the environment variables.
For those rv offers a second door: a plain local address,
`http://127.0.0.1:PORT/<this run's password>/api.stripe.com`, which many tools
take through a `…_BASE_URL` variable. `rv run` sets that variable for the keys
it knows, unless the person has set it. The table is the Swift rv's, with 32
providers: `Sources/RVIsolation/Resources/providers/providers.json`. A Go tool without such
a variable works in a box, where rv controls the certificates, and not under
`rv run` on a Mac.

## 8. The life of a box

1. **Can it run here?** Apple Silicon, or Linux with KVM. If not, rv says why
   in one sentence and offers to start the agent with the guard alone. It never
   does that silently.
2. **Two copies of the project** are made: one the box works on, one nobody
   touches. Comparing them later shows exactly what the box did.
3. **Keys come out of the copy.** Values in `.env` files are replaced by
   stand-ins. The key swap from section 7 starts.
4. **The box starts** with `msb run`: the project copy at `/work`, the agent's
   own home volume, and one way out. Every TCP connection goes through the key
   swap. If it is gone, connections fail.
5. **You sign in to Claude inside the box**, with Claude's own `/login`. The
   login stays in that home volume. rv never reads it, and the guard stops
   agents outside from reading it.
6. **The guard also runs inside**, as the static Linux build of rv, mounted
   read-only. A box protects your computer, but a lent GitHub key can still
   delete a repository, so the stop list still matters there.
7. **The agent ends, and rv shows what changed.** Things that need a second look
   start unpicked: files you changed too, links out of the project, and files
   that something on your computer runs by itself, such as Git hooks and
   `.envrc`.
8. **You say yes.** Undo first keeps what will be replaced. Files are copied
   home. Commits come home as a Git bundle, which is data. The box's `.git`
   folder never comes home, because its hooks and settings can start programs.

### Why microsandbox, and why as a program

microsandbox starts a real micro-VM on Apple's hypervisor and on KVM, in under
100 ms on an M1 by its own account. It needs no daemon, no root and no Docker,
and its licence is Apache-2.0. It calls itself beta. rv runs its `msb` program
instead of linking its Rust library. The library would add 629 crates to rv and
still needs `msb` beside it.

I built `msb` 0.8.7 from source and gave it rv's exact command line. It accepted
every option, and rejected wrong ones, and then failed only because its kernel
file was not installed. No box has booted yet, because this machine has no KVM.

microsandbox can swap keys too, but it does not scrub answers and cannot sign
for AWS. So rv keeps one key swap of its own, the same for `rv run` and for
boxes.

### What rv ships for it

`msb` and `libkrunfw` go into `~/.rv2/lib`. Both must be signed on a Mac with
your Developer ID, `msb` with the hypervisor entitlement. `libkrunfw` contains a
Linux kernel (GPL-2.0) inside a small library (LGPL-2.1). Shipping it as its own
file with an offer of the source is allowed, and does not touch rv's licence.
The notice must say so.

## 9. Files on disk

One folder, readable only by you.

| Path | What | Who writes it |
|---|---|---|
| `~/.rv2/bin/rv` | the program | the installer |
| `~/.rv2/lib/` | `msb`, `libkrunfw`, the Linux rv for boxes | the installer |
| `~/.rv2/config.json` | which extra packs are on. Nothing else | `rv protect` |
| `~/.rv2/log/2026-12.jsonl` | one line per decision, credentials taken out | every hook |
| `~/.rv2/undo/<id>/` | one kept copy | every hook |
| `~/.rv2/keys/index.json` | key names and sites, never values | `rv keys` |
| `~/.rv2/keys/values.age` | only on Linux without a keyring: values sealed with your password | `rv keys` |
| `~/.rv2/box/` | images, home volumes, project copies | `rv claude` |

The log is JSON lines, one file a month. Several agents can write at once,
because one short append is whole on every system we support. `grep` reads it.

## 10. Beside the Swift rv, and the switch

The Swift rv owns `~/.config/rv`, `~/.rv`, `~/.local/state/rv` and
`~/.local/bin/rv`. This rv never reads or writes any of them. It lives in
**`~/.rv2`**, and the command is **`rv2`** until the switch. A test holds it to
that.

Both can be wired into the same agent. The agent then asks both, and either may
stop a command. That is a good way to compare them: `rv2 log --json` and the
Swift log see the same commands.

The switch, when you decide:

1. `rv2 setup --switch` adds the new hooks and checks each one with a real
   call. (Lane B adds the option last.)
2. It carries over what is safe to carry: pack names, and key names with their
   sites. Values move from Keychain item to Keychain item with one prompt each.
   Kept copies and old logs stay where they are, and the Swift rv can still read
   them.
3. The Swift rv's own `rv uninstall` takes its hooks and daemon out.
4. The name `rv` points at `~/.rv2/bin/rv`. The folder keeps its name, so there
   is no second move.

Going back is the same in reverse, because nothing of the old one was changed.

## 11. What we drop

| Dropped | What that loses |
|---|---|
| The daemon, and the C hook that talks to it | Nothing you asked for. It was the least reliable part |
| Observe, pause, host modes | A way to try rv without stopping anything. `rv log` after the fact replaces part of it |
| Approvals, codes, "ask" | Letting one command through from the card. You run it yourself instead |
| AI judges (Laya, Jev) | A second opinion on commands rv cannot read. Those run and are logged |
| Touch ID and the key-holding daemons | Proof that a person is there. Weakening rv now needs a terminal with no agent above it, which is weaker |
| The commit check | A secret in a commit is no longer caught. It is a separate product; a small Rust hook could bring it back |
| MCP servers behind rv | An agent's MCP servers run as the agent set them up. It would slot in beside `rv run`: rv holds the server's key and speaks MCP on both sides, on `rmcp` 3.17.0, the official Rust library |
| Policy documents, organisations, audit export | The enterprise story. It needs its own design later |
| rv term, menu bar, dashboard | Screens. The log format is open, so they can read it |
| Following links and scripts deeply | The Swift rv opens some scripts and package manifests. This one does not. A script the agent wrote and then runs is not looked into |

## 12. What it protects against, honestly

It is built for an agent that makes mistakes, or that follows bad advice in a
web page. It raises the cost for one that attacks. It does not hold one that
does, unless it is in the box.

**The guard cannot see:**

- what a script does, when the agent writes it to a file and then runs it;
- what a program does by itself, such as `npm install` or a compiled binary;
- a command whose dangerous part comes from a variable, a download or an
  encoding. Those run and are logged as "could not read".

**Turning rv off.** Agents may not run rv commands that weaken it, write or
delete in `~/.rv2`, edit the hook line in their own settings, or read key files.
That is checked for shell commands and for file tools. The hole is the same
script as above. So `rv uninstall`, `rv protect --off` and `rv keys add` also
refuse to run without a terminal, or when an agent is among the programs that
started them. A program that fakes a terminal and detaches first still gets
through.

**Keys.** The agent sees only the stand-in in its environment. On a Mac the
Keychain should ask you before another program reads an item; lane C checks that
on a real one. On Linux nothing asks: any program in your session can read the
Secret Service. The real answer there is
the box. While `rv run` is running, the real key is in rv's memory, and a
debugger run as you could read it. A lent key can still be *used* for anything
the API allows.

**The box** is a real virtual machine, so it holds against an agent that
attacks. Its limits: it can use the internet, so it can send your source code
out. Name lookups go through `msb` and not through rv, which is a slow way out
that leaves no trace in our log. And what comes home is code you will run.

**The log** can be edited by anyone who can write your files. It is a record,
not evidence.

## 13. The open source we stand on

Everything linked into rv has a permissive licence. I checked all 272 crates
behind the Mac program and all 294 behind the Linux one.

| For | Pick | Version, last release | Licence | Why | Runner-up | We switch when |
|---|---|---|---|---|---|---|
| Reading shell | brush-parser | 0.5.0, Nov 2026 | MIT | Pure Rust, full tree, best score of the two that build in Rust | tree-sitter-bash 0.25.1 (MIT, C code, 2,020 of 2,048) | It stops being kept up, or a hostile text gets past our checks |
| Matching | fancy-regex | 0.22.0, Dec 2026 | MIT | Same answers as ICU on all 1,758 patterns | pcre2 0.2.11 (27 times faster to compile, but C) | Compiling a pattern shows up in the timings |
| TLS | rustls, aws-lc-rs | 0.23.49, Dec 2026 | Apache/ISC/MIT | The standard choice. Its older crypto option is being retired | the system's own TLS | |
| HTTP | hyper | 1.13.1, Dec 2026 | MIT | What nearly every Rust proxy stands on | pingora 0.9.1 (a whole server) | We need HTTP/2 for a key |
| Certificates | rcgen | 0.14.12, Dec 2026 | MIT/Apache | Can limit an authority to named sites | | |
| Key store | keyring-core, with the Mac and Secret Service stores | 1.1.0, 2026 | MIT/Apache | One interface, both systems, no C | calling `security` and `secret-tool` | |
| Sealed key file | age | 0.13.0, Dec 2026 | MIT/Apache | A known format that other tools can open | | |
| Box | microsandbox, as a program | 0.8.7, Dec 2026 | Apache-2.0 | Real VM on Mac and Linux, no daemon, no Docker | Apple's `container` on Mac with Firecracker on Linux: two systems instead of one | It fails to boot reliably on your Mac, or the project goes quiet |
| Free copies | reflink-copy | 0.1.34, Dec 2026 | MIT/Apache | Clones on APFS, Btrfs, XFS | plain copies | |
| Git | your own `git` | | not linked | Same answers you get | gix 0.91.0 (large, still incomplete for this) | |
| Command line | clap | 4.6.10, 2026 | MIT/Apache | Help, suggestions, completions | lexopt (tiny) | |
| Colour | anstream | 1.0.1 | MIT/Apache | Respects pipes and NO_COLOR | | |
| Pickers | cliclack | 0.5.8 | MIT | The look of the Vercel CLI, can be themed | inquire 0.9.5 | |
| AWS signing | aws-sigv4 | 1.7.2, Dec 2026 | Apache-2.0 | Amazon's own, and right on all 36 of Amazon's examples that are valid HTTP | reqsign-aws-v4 4.0.0 | |
| Release | this repo's scripts, with cargo-zigbuild 0.25.1 | Linux builds from any machine | MIT | Signing and notarising already work here | cargo-dist 0.34.0 | The scripts get in the way |

**Looked at and turned down.** hudsucker, a ready-made proxy library: it makes
its certificate for the address it was asked to connect to, and a box connects
by number, not by name. nono, a sandbox without a VM: promising for computers
without a hypervisor, but it is 170,000 lines and not yet 1.0. git2: its C
library is GPL with an exception. yash-syntax, flash, birdcage: GPL-3.
hakoniwa: LGPL-3. clonefile: MPL-2.0.

### Rules for what we ship

The box image carries only programs whose licence lets us pass them on. The
others are installed inside the box, on first start, by their makers' own
installers, into the home volume. That also keeps them up to date.

## 14. Where it runs

| | Guard, undo, log | Keys | Box |
|---|---|---|---|
| Mac, Apple Silicon | yes | Keychain. Go tools need the second door | yes, macOS 14 or later |
| Mac, Intel | yes | the same | no |
| Linux with KVM | yes, one static program | Secret Service, or a sealed file | yes |
| Linux without KVM, CI, cloud containers | yes | sealed file | no |
| Windows | not planned. The Linux program may work inside WSL; nobody tried | | |

Agents: Claude's hook works now. Codex, Cursor, OpenCode, Pi, Antigravity,
Grok, Hermes, OpenClaw and Muse are read from the Swift rv's recorded requests
in lane B. Boxes run the first five that have a Linux program: Claude, Codex, OpenCode, Pi
and Antigravity.

## 15. What was measured

**From process start to process end**, static Linux build of 4.1 MB, log
written, 1,000 runs each, in milliseconds:

| | median | 95% | 99% |
|---|---|---|---|
| Starting `/bin/true`, for scale | 0.93 | 1.37 | 2.06 |
| Short command, runs, 3 packs | 0.46 | 0.70 | 0.82 |
| Short command, stops, 3 packs | 0.84 | 1.15 | 1.34 |
| 120-line script, runs, 3 packs | 5.53 | 7.50 | 8.17 |
| 120-line script, stops, 3 packs | 4.69 | 6.72 | 7.58 |
| Short command, runs, all 89 packs | 0.59 | 0.89 | 1.01 |
| 120-line script, runs, all 89 packs | 10.57 | 14.20 | 15.58 |

`/bin/true` is slower because it loads the system's C library; rv is one static
file.

**Commands made to break it.** 21 shapes of padding, nesting and runaway
patterns: all stopped, the slowest after 68.5 ms. An honest script of 800
commands runs, in 50 ms.

**Same answers as the Swift rv.** The corpora hold 1,406 usable rows. With the
packs and the reader, and none of the rules the lanes will write, 831 match. Of
the rest, 170 are the rules that protect rv itself and 240 are other agents'
settings (lane B). 144 are commands and writes hidden inside other programs, such
as `awk` or `sqlite3` (lane A). 18 are small things, and 3 are settled: the
21 December list lets them run. No row that should run is wrongly stopped,
except 2 about `--force-with-lease`. Of 649 ordinary commands that must run, 9
stop, all of them like `rm -rf dist` in a project, which lane A's first cut
fixes.

**A private set of 1,179 recorded agent commands**, never copied into the repo:
48 stop now, and lane A's cuts remove 38. The rest are real matches such as
`git reset --hard`. 71 commands had a part rv could not read, and that alone
stopped none of them. Judging took 0.08 ms for the median command and 2.1 ms for
the slowest.

**Patterns.** 1,758 patterns on 10,310 texts: fancy-regex and pcre2 both agree
with ICU everywhere. On texts I broke on purpose with odd Unicode spaces,
fancy-regex differs from ICU 95 times in 15.8 million. A shell does not treat
those characters as spaces either.

**Key swap, end to end, against a local HTTPS server.** curl, Python, Node and
`git ls-remote` work unchanged, and so do Python requests and a Go program on
Linux. The swap starts in 1.3 ms and a request through it takes 0.47 ms. An
impostor site gets nothing. Another site sees only the stand-in.

**Key store.** Put, replace, read and forget work against a real GNOME Keyring.
Opening the sealed file takes 1.1 to 1.2 seconds, on purpose.

**Mac.** The whole workspace type-checks for Apple Silicon from Linux, and the
guard links into a 3.0 MB Mac program.

**Copies.** 20,000 small files take 0.35 s without cloning. `git status` on this
repository takes 73 ms.

### What is not proven yet

None of this could be tried here:

- anything on a real Mac: the time to start a signed program, Keychain prompts,
  what Go programs and Apple's own `curl` trust, APFS clones;
- booting any box, on either system, or signing in to Claude inside one;
- a real agent calling the hook, as opposed to its recorded requests, and
  whether each agent treats the exit code 2 of a missing rv as a stop;
- real APIs, as opposed to a local server.

## 16. Risks, worst first

1. **The box does not boot reliably on a Mac.** It is one young project
   (0.8.7, beta) and I could not run it. The first task of lane E is one boot on
   your Mac, before anything is built on it.
2. **The hook line disappears** from an agent's settings, by an update or by
   another tool, and nobody notices. The agent then runs everything. `rv` alone
   on the command line shows which agents are guarded, and `rv doctor` checks
   with a real call. That is after the fact.
3. **Mac certificates.** Without the second door, `rv run` with a Go tool fails
   with a certificate error. It fails closed, and it will look like rv's fault.
4. **Scripts.** An agent that writes a script and runs it gets past the guard.
   It is the honest limit of reading commands.
5. **Hostile text for the parser.** We found two ways to hang brush-parser and
   closed both. There may be more. The 1.5 second limit and the separate thread
   stand behind them, and lane A keeps a fuzz test running.
6. **`msb` changes its options.** It is pinned, and a test asks the real one
   whether it understands us.

## 17. How we know it works

- **The corpora are the contract.** The tests read the Swift rv's files where
  they are. `crates/rv-guard/tests/scoreboard.json` holds the fewest rows that
  may match. It only goes up. A row that the 21 December list turned from stop
  to run is not edited. It goes into `settled.json` beside it, with its reason.
- **The Swift rv as a referee.** `rv test --json` prints a verdict per command,
  and `RV_REPLAY=file cargo test -p rv-guard --test replay` compares recorded
  verdicts with ours. It prints counts and row numbers, never commands.
- **Break it on purpose.** `tests/hostile.rs` holds every shape that must stop
  in time.
- **Real programs.** The key swap is tested with the real curl, Python, Node
  and Git, not with a mock.
- **Recorded requests** for all ten agents check each codec, and one recorded
  stop card per agent checks the wording.
- **On a Mac,** the list in LANES.md. No lane is done before its Mac list is.
