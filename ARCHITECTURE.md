# rv in Rust

How rv is built, and why. Every number here was measured in December 2026 on a
4-core Linux machine without a hypervisor, unless it says otherwise. What could
not be measured there is in [What is not proven yet](#what-is-not-proven-yet).

## 1. What rv promises

Everything else follows from this list.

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
   in its own small machine, on a copy of the project, with stand-in keys. The
   work comes home when the agent ends, and `rv undo` takes it back.
5. **Log.** Every decision is written down on this computer. `rv log`,
   `rv why` and `rv test` read it and explain it.

Not in the core: the menu bar, the AI judges, the
enterprise console, Touch ID, policy documents and approvals. Section 11 says
what that loses. MCP servers behind rv came later, and are in
[section 18](#18-one-set-of-mcp-servers), and `rv term`, which only shows what
the other parts write down, is in [section 9](#9-files-on-disk).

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
                          ~/.rv/undo    ~/.rv/log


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
             │ at the end the work comes home by itself (undo keeps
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

Fourteen small crates. The lines are those in `src`, with comments and with the
tests that sit there.

| Crate | Its one job | Stands on | Lines |
|---|---|---|---|
| `rv-core` | The shared words: call, verdict, stop card, paths, config, errors, hiding credentials in text | serde, thiserror | 2,110 |
| `rv-shell` | Shell text in, a list of commands out | brush-parser | 4,670 |
| `rv-packs` | The commands to stop, one file per tool, from the tool's manual | rv-shell | 4,130 |
| `rv-guard` | A call in, run or stop out | rv-packs | 5,800 |
| `rv-hooks` | Each agent's request and answer format, and its settings file | serde_json | 3,970 |
| `rv-undo` | What would be lost, keep it, put it back | rustix (file clones), your own `git` | 7,970 |
| `rv-keys` | Key store, stand-ins, key swap, scrubbing | rustls, hyper, rcgen, keyring-core, age | 4,730 |
| `rv-known` | Finds the keys of known services in a text | the rules of MongoDB's Kingfisher, regex, aho-corasick | 210, and a table of 515 rules |
| `rv-box` | Project copy, box, bringing work home | rv-known, microsandbox (`msb`), your own `git` | 11,350 |
| `rv-browser` | The browser of a box: its tools, website sign-ins, the window to watch it | Chromium in the box, hyper, age | 2,120, and 1,540 of Python and page |
| `rv-log` | One JSON line per decision | serde_json, jiff | 410 |
| `rv-mcp` | One set of MCP servers for every agent, without their keys | rmcp, reqwest | 6,450 |
| `rv-cli` | The `rv` command and its screens | clap, anstream | 13,750 |
| `rv-testkit` | Holds the corpora and recordings for the tests. Not shipped | serde_json | 230 |

About 66,000 lines, and 14,000 more of tests.

Who may use whom: `rv-core` uses nobody. `rv-shell` uses `rv-core`. `rv-packs`
uses `rv-shell`. `rv-undo` uses `rv-core` and `rv-shell`, and `rv-guard` uses all
three. `rv-known` uses nobody. `rv-box` uses it, `rv-keys` and `rv-undo`. `rv-browser` uses `rv-keys`, and
`rv-mcp` uses `rv-browser`, `rv-keys` and `rv-log`. `rv-cli` uses everything. No crate reaches upward, and the guard cannot see keys or boxes.

The calls that matter:

```rust
rv_guard::read(text)                     -> Reading       // commands, and what could not be read
rv_packs::hits(&run, &is_on, CHOICES)    -> Vec<Hit>      // the rules that stop one command
rv_guard::judge_in_time(&call, &around, DEADLINE) -> Judgement
rv_hooks::codec(host).read(&bytes)       -> Request       // .run() and .stop(&stop) answer
rv_undo::losses(&reading, start, home)   -> Vec<Loss>     // pure, no disk
Keeper::keep(..) / put_back(id)                           // the disk half
Loan::new(key, value)                    -> Loan          // makes the stand-in
Proxy::start(loans, on_use, outside)     -> Proxy         // the key swap; dropping it ends it
Proxy::start_for_box(loans, on_use, outside) -> Proxy     // it also answers the box's name questions
Run::begin(&paths)                       -> Run           // one box's folder, which outlives a crash
Engine::start_command(&boot, &proxy, names) -> Command    // the box
ProjectCopy::make(project, folder)       -> (ProjectCopy, Vec<Loan>)  // without its keys
Homecoming::look(&copy) / .land(&copy, &landing) -> Landed            // all but what would run by itself
Log::at(folder).add(&entry) / newest(..)
```

`unsafe` is forbidden in every crate. Warnings are errors. The clippy lints
for `unwrap`, `panic` and out-of-range indexing are on, because a panic in the
hook is a stop the agent did not earn.

## 4. How the guard decides

A command stops only when a stop-list rule matches it, or when it is built so
that rv cannot finish reading it. There are no modes, no "ask", no codes and no
judge.

### The order

Outside the guard, in `rv hook <agent>`:

1. Read the request, at most 16 MB. A tool rv does not guard runs. A request
   that does not parse stops, and the card says to run `rv doctor`.
2. Find rv's folder from where the program itself sits. No environment
   variable can move it, because a project's agent settings can set variables
   for the hook. Read `config.json`. When it is damaged, what rv saved last
   counts, and when it is missing, the packs that are always on.
3. Hand the call to a worker thread with a 64 MB stack, and wait at most 1.5
   seconds.

Inside the worker, for a shell command:

4. **Length.** More than 65,536 bytes stops.
5. **Reading.** `rv-shell` turns the text into commands. It follows `sudo`,
   `env`, `xargs`, `sh -c`, `eval`, `$(…)`, here-documents and pipes into a
   shell, and it tracks `cd` and variables. What a command hands on reaches
   the script behind it (`ssh host 'bash -s' <<EOF`), and a file that the
   text itself writes is read where it is started, under any spelling of its
   path. A program that nobody knows may
   start another one: when a program that a rule is about stands among its
   arguments (`chronic git push --force`), that is read as a command too. More
   than 100 nested brackets, 12 levels of `sh -c` or 2,000 commands stops. Text
   that does not parse is split at line breaks and operators, each piece is read
   as a simple command, and the whole is marked "could not read". That alone
   never stops.
6. **Each command, in order.** Every rule looks at the command's own words, so
   a commit message or a search pattern matches nothing.
   1. rv itself, key files and other agents' settings.
   2. The packs that are on. A pack knows a tool's options the way its manual
      lists them: `git push --force`, `terraform destroy`.
   3. Places: what would be deleted, moved or written, and where that is.
7. **How they hang together:** a download that goes into a shell, and a function
   that starts itself over and over.
8. **The answer.** If anything matched, the command stops. The card shows the
   first match, or the first that nobody should run at all.

A file read or write by the agent's own tool skips 4 to 8 and asks only the
rules about files: key files, rv's folder, other agents' settings, home settings and
system folders. Links are followed and upper and lower case are the same,
because they are on a Mac.

### When something goes wrong

| What | Answer | Why |
|---|---|---|
| rv cannot read part of the command | Run, and log it | Only the stop list stops |
| Too long, too nested, too many commands | Stop: "split it into smaller commands" | Otherwise padding hides the harmful part |
| 1.5 seconds passed | Stop | The same |
| rv is not done 16 seconds after its start, because a disk hangs or the request has no end | What the guard said, or a stop when it had said nothing yet | Agents wait 20 or 30 seconds, and most of them then run the command |
| The guard panicked | Stop: "made rv fail while checking it" | An unearned stop is better than a missed one |
| The request does not parse | Stop: "couldn't read this request" | rv cannot tell what it would let through |
| `config.json` is damaged | Judge with the packs that rv saved last (`config.last.json`), or without that with those that are always on | A bad file must not stop ordinary work |
| The agent uses a tool that rv does not know, with a command or a file's new text | Run, and log it. `rv doctor` names the tool | Agents rename their tools, and rv goes by the names |
| No copy could be kept, or the log is full | Run | Copies and the log are best effort |
| The `rv` program is missing, killed or broken | Stop: "rv is missing or broken" | Claude would run the command. So the line rv puts in the agent's settings is a small shell line that turns every odd ending into a stop |
| The hook line itself is gone from the agent's settings | **The agent runs the command** | Nothing asks rv any more. `rv doctor` finds it, and the first rules of step 6 keep agents from causing it |

### Places

A folder is judged by where it is, not by the program that touches it. `rm`,
`find -delete`, `rimraf`, `mv`, `rsync --delete` and a dozen more only say what
they do to which path. The rules are in `rules/folders.rs`:

| Where | Delete or move a folder | Write a file |
|---|---|---|
| Inside the project, or below a temporary folder | runs | runs |
| Inside a folder without Git that the agent runs in, but not the home folder or `~/Documents` | runs | runs |
| The project itself, its `.git`, `/tmp` itself | stops | `.git` stops |
| Another Git repository inside the project | a delete stops | runs |
| A folder with a Git project or worktree in it, inside a folder without Git | a delete stops | runs |
| `/`, the home folder, system folders, disks | stops | system files and disks stop |
| Settings in the home folder: `~/.zshrc`, `~/.ssh` | stops | stops |
| Anywhere else outside the project | `rm -rf` stops; a move runs only from one folder in the home folder to another | runs |
| Below `~/.cache`, `~/Library/Caches` and Xcode's `DerivedData` | runs | runs |
| `node_modules`, `.venv` and `bower_components` of another project | runs | runs |
| `.build`, `target` and `.next` of another project, beside its `Package.swift`, `Cargo.toml` or `package.json` | runs | runs |
| A part of another Git project, into a temporary folder | a move runs | |
| An agent's skills and the temporary files of its jobs | `rm -rf` stops; a move runs | runs |
| Only a variable says where: `rm -rf "$X"` | runs; `"$X/"` and `"$X"/*` stop, for they are `/` when X is empty | runs |
| On another computer or in a container | `rm -rf` stops, but for its temporary folder | system and home folders stop |

Three writes there run all the same: a spare copy of a settings file beside it
(`~/.zshrc.bak`), a server added to `~/.ssh/known_hosts`, and `/dev/tcp/host/22`
when it is only opened to see whether somebody answers.

One file outside the project may go: rv keeps a copy first. That is also why
`git checkout -- one-file.txt` runs, and `git checkout -- .` stops.

`git reset --hard` and `git clean -fd` run where nothing can be lost
(`rules/fresh.rs`): right after a `git stash` that took all changes, in a copy
that the same command made, and in a temporary folder. `git reset --hard` also
runs right after a check that nothing is unsaved.

`git branch -D` runs when the last commit is also that of another branch or on
the remote (`rules/refs.rs`), and a branch on the remote may go right after
`gh pr merge`.

### Files of keys

A command that would show a key stops. Five uses of `.env` show none and run:

- `cut -d= -f1 .env` and its like (`rules/key_names.rs`), when every line of the
  file is a remark or a whole `NAME=value`;
- `source .env && npm start` (`rules/own_programs.rs`), when the keys go to a
  program of the project and nothing else in the command can print them;
- `vercel env pull .env.local`. Undo keeps the file that was there;
- `source .env && psql "$DATABASE_URL" -c "select 1"`;
- `echo A=1 > /tmp/t/.env && cat /tmp/t/.env` (`rules/made_up.rs`), a file that
  the same command made up.

A name that one command prints and another opens counts as typed:
`cat $(ls .env)` (`rules/key_files/passed_on.rs`).

### Packs

Git, disks and what ends everything on the computer (`kill -9 -1`,
`tmux kill-server`, `shutdown`) are always on. `rv protect` turns on the others:
Docker, Terraform, Pulumi, Kubernetes, AWS, Google Cloud, Azure, databases,
hosted databases, frameworks that reset a database, GitHub and GitLab. A name in `config.json` that no pack has does nothing. How to add a rule
stands at the top of `crates/rv-packs/src/lib.rs`. Each rule carries the commands
it must stop and look-alikes that must run, and the tests try them all.

`prisma migrate reset` and its like run on a database of this computer, and stop
on one elsewhere. The address in the command decides, then the one in the
project's `.env`; when neither names one, it runs. The caller reads that file, and
only for these programs; the guard gets the name of the variable and nothing of
its value.

Every rule has one name of the form `pack/rule`: `git/discard-changes`,
`places/delete-home`, `rv/own-files`, `secrets/env`.

**What runs on purpose.** These can lose something, and run because stopping
them costs more than it saves: `rm -rf "$d"`, `git branch -d`, `git clean -X`,
and deletes inside `~/.cache`, `~/Library/Caches` and Xcode's `DerivedData`. So
do some tools that few agents ever start: `newfs_apfs`, `asr --erase`,
`gpt destroy`, `tmutil delete`, `zfs rollback`, `pvcreate`, `zpool create -f`,
and `git checkout -B`.

### Why brush-parser

`brush-parser` read 2,045 of 2,048 commands that a real shell accepts. It has two
dangerous habits. It overflows its stack near 3,000 nested brackets, and an
unclosed bracket makes it exponentially slow. `rv-shell` checks for both before
calling it.

## 5. The life of a command

`git reset --hard` in a project, asked by Claude:

1. Claude starts `/Users/you/.rv/bin/rv hook claude` and writes JSON to it.
2. `rv-hooks` reads the command, the folder and the session.
3. `rv-shell` returns one command with three words.
4. The Git pack's rule `git/discard-changes` matches.
5. The log gets one line.
6. Claude gets the stop card. It says what would have happened ("throws away
   changes you haven't committed"), what is safer (`git stash`), and not to try
   the same thing in other words.

`rm -rf dist` deletes a folder inside the project, so nothing matches and it
runs. Before the answer goes out, rv keeps `dist`. The log
line carries the copy's id, which is also what `rv undo` and `rv why` take.

The commands that a skill or a slash command runs by itself go the same way,
with Claude 2.1.332 or newer. Older ones do not ask, and `rv doctor` says so.
That Claude also asks before it takes up settings of a project that changed
while it runs (`ConfigChange`). Settings that leave rv out, or whose own
commands rv would stop, stay out of the session. What a project's settings said
before Claude started counts: every screen of rv then says so in red.

Most commands match nothing. For those the whole thing, from process start to
process end with the log written, took 1.7 ms.

## 6. The life of a copy

1. `losses()` reads the same parsed command and lists what it takes away:
   paths, uncommitted changes, a branch or stash. It never looks at the disk.
   `losses_in_scripts()` does: it reads what a script of the command deletes
   (`./clean.sh`, `npm run clean`, `make clean`, `python3 tools/clean.py`), three
   scripts deep. What a script writes over counts too when the script itself is
   less than an hour old, as one is that an agent wrote for this task. Older ones
   write the same files on each build. Nothing is stopped for what a script says.
   A move to `/tmp` is a delete too, because nothing stays there.
   - **A target without a name** (`rm -rf "$DIR"`, `… | xargs rm`, `make clean`),
     or a program that rv cannot read (`cat clean.sh | bash`):
     rv keeps the project around the command *in case*, and outside of it what
     the command names (`rm $(find ~/Documents …)`). Undo then brings back only
     what is gone or empty by then, and never changes another file. Files that
     Git does not have are copied first. `.git` comes last, and back only as a
     whole. What tools make again (`node_modules`) is left out, and so are the
     home folder itself and `~/Library`.
   - What such a command deletes elsewhere has no copy. When nothing of the
     project is gone, `rv log`, `rv why` and `rv undo` say so, and `rv undo`
     does not put an older copy back in its place unasked.
   - The agents' own file tools count too: a file that is deleted or written
     anew, and an edit that takes out much more than it adds.
2. The keeper copies those things into `~/.rv/undo/<id>/`. On APFS, Btrfs and
   XFS this is a clone, which takes no space and almost no time. Elsewhere it is
   a real copy. On a Mac a folder is cloned whole, in one step (20,000 files in
   0.6 s), and undo moves it back whole. One with something in it that stays out
   of the copy, or that rv may not read, goes file by file.
3. It may spend 10 seconds, 200,000 files or 512 MB on what a command names, and
   2 seconds on what a tool makes again and on a copy in case. After that it
   stops copying, records what is missing, and the command runs. So single files
   come first, and in a large project then what Git does not have of the folders
   that go. Agents wait 20 or 30 seconds for rv.
4. For Git it copies the changed files and remembers where branches pointed. It
   asks your own `git` what changed. It never writes into the project's Git
   data.
5. `copy.json` is written last. A folder without one is unfinished and gets
   swept. rv keeps 14 days or 5 GB, whichever is less. Of copies in case it
   keeps ten, or 1 GB, so that they never push out the others.
6. `rv undo` first keeps what stands there now, then puts the copy back. So an
   undo can be undone. `rv undo` typed twice never writes over what the first
   one brought back; that takes the id.
7. When a person would miss what a command deletes, the agent shows one line:
   `rv kept 12 files · rv undo`. Not for what tools make again, not for a file
   that is only written over, and not in a box, whose work comes back as a whole.
   OpenCode 2 has no place for such a line.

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
5. A connection to `api.stripe.com` is opened and read. The real key goes only
   where a key signs somebody in: headers such as `Authorization` and
   `X-Api-Key`, address parameters such as `key=`, and the path at the few sites
   that want it there (Telegram, Infura, Alchemy). Anywhere else the stand-in
   stays, because what stands in a file name or a note may be read by others. A
   connection to any other site is passed through unread, so the stand-in
   arrives there and is worthless.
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
it knows, unless the person has set it. The table has 32
services: `crates/rv-keys/services.json`. A Go tool without such a variable works
in a box, where rv controls the certificates, and not under `rv run` on a Mac.

## 8. The life of a box

1. **Can it run here?** Apple Silicon with macOS 14, or Linux with KVM. If not,
   rv says why in one sentence. `rv doctor` says it too.
2. **The first start gets the rest.** `msb` and `libkrunfw` come from their
   maker's release and must have the hashes written in rv, on every start. The
   image is the official `node` one, named by its hash. What arrived before a
   lost connection or Ctrl-C is kept, and the next start goes on from there.
3. **Two copies of the project** are made: one the box works on, one nobody
   touches. Comparing them later shows exactly what the box did. On APFS and
   Btrfs a copy is a clone and takes no space. Folders that a build fills again,
   and other checkouts inside the project, stay out, and are never read as
   deleted. Git may pack the history, or another agent may commit, while rv
   copies: the branches go first, then the single objects, then the packs, so
   that what is gone from one is in the next (`copy/history.rs`).
4. **Keys come out of the copy.** Their values become stand-ins in `.env` files,
   sign-in files (`.npmrc`, `.netrc`, `.yarnrc.yml`), settings that people keep
   keys in (`terraform.tfvars`, `secrets.toml`, `.docker/config.json`,
   `.mcp.json`), and in every file that repeats one. A file that is a key itself
   stays out.

   In a file that Git does not track, whatever its name, rv also takes out what
   is a key (`mask/`): what MongoDB's Kingfisher knows as the key of a service
   (`rv-known`, section 13), a word that begins as one, a
   password after a name such as `dbpass` or one that follows the rules of a
   sign-up form, the inside of a private key, a password in an address or a
   command, the values of a Kubernetes secret, the key columns of a database
   dump or a table, a wallet and its words. No list of names is ever complete,
   so every other random word counts too, unless something says that it is a
   sum, an id, a place, a name in code or a piece of data (`mask/unnamed.rs`).
   In notes a password may be a plain word (`mask/notes.rs`). An example
   (`password123`, `…EXAMPLE`, `0123456789`) stays. In tests and handbooks a
   password only counts when it follows the rules, and there, in what tools
   write, and where more than 100 random words have no name, only a named or
   known key does. A file with more than 1,000 keys, or with a key and letters
   that rv cannot write, stays out, and so does a database or a zip in which rv
   sees a key (`closed.rs`).

   What rv may not read, such as the data of a database that runs in a
   container, stays out too, and the start says so. What the box then puts in
   that place is held at homecoming, because rv cannot see what it would
   replace. A repository without a part of it would be broken, so that is an
   error. So is a folder that the box has and that is shut when its work comes
   home: its files would read as deleted.

   In a file that Git tracks, the history has the key anyway, and the box must be
   able to commit what it changes there. The history goes along whole, with
   whatever was committed in it, so a private key that Git tracks, as many tests
   use, is not left out either; and the copy's Git is told not to look at files
   that rv changed, so that no stand-in is committed.

   A stand-in works only where rv knows the key's service. The key swap from
   section 7 starts. At homecoming, a value goes back into every line that did
   not change. In a file of keys the setting around it must be the same too,
   except for what does not say where a key goes, such as a note
   (`mask/parts.rs`).
5. **The box starts** with `msb run`: the project copy at `/work`, the agent's
   own home, and one way out. `msb` holds the rules outside the virtual machine,
   so root inside could not change them, and the agent is not root. Only TCP
   leaves, and only through rv. If rv is gone, connections fail.
6. **The agent installs and signs in inside**, with its maker's installer and
   its own `/login`, once. Each project has a home of its own for an agent's
   boxes (`homes.rs`, `~/.rv/box/homes/<agent>/<project>-<hash>/`): its chats,
   settings and programs are there, and no box of another project sees them.
   Every box calls its project `/work`, so in one shared home each box could
   read the chats of every other project. Two things are shared beside the
   homes. The sign-in: rv gives the same file a name in each home, and never
   opens it. An agent that renews its sign-in writes a new file; while its box
   runs, rv looks every second, gives that one to the shared place, and from
   there to the other boxes. So one sign-in covers every project, and so does
   signing out, and a box can also change it for every project. And the programs that the first box
   installed: rv keeps a copy right after the installer, before the agent
   runs, and a new home gets a copy of its own, so what a box changes in its
   programs stays in its project. rv follows no link in a home: a box wrote
   everything there. The one home of earlier rv goes to
   `~/.rv/box/home-before/<agent>/` once no box uses it, after its programs and its
   sign-in came to the shared place. rv cannot tell which project its chats
   were for, so no box sees them, and the next start says where they are.
   OpenCode keeps its own sign-ins (`/connect`) in its database, with the
   chats. So rv in the box moves their rows, by SQL alone and never asking for
   a value, into a small file that every home shares (`sign_ins.py`): the
   newer rows come in before OpenCode starts and go out when it ends, and a
   sign-out goes everywhere. No chat goes into that file. In a new project
   OpenCode makes its database first, so that it starts signed in there too.
   Until a box has shared any, the database of the home from before lies in the
   notes of an OpenCode box while it starts, so that its sign-ins come along; rv
   outside takes it away before the agent may start (`before.rs`).
   Programs that it would get at its first start, as Pi does, come before it
   starts. rv never reads the login, and the guard stops agents outside from
   reading it.
   How an agent looks and which model it starts with is taken from this
   computer, until the person chooses something else in a box: a short list of
   settings for each agent (`rv-hooks`, `wiring/look.rs`) and the person's own
   themes. Only plain words go in, never a key, a sign-in, a program or an
   address. Pi's packages are the one list of programs that comes in: by name
   only, from npm or a git host, and Pi installs them itself inside the box. A
   package on the person's disk stays out. A model that a box cannot reach yet
   is not chosen, and the agent says what it needs. Pi without any sign-in has
   `/login` typed in already, below a line that stays until somebody signed in.
   Then it starts on the person's own model (`pi-home.js`).
   OpenCode runs Claude's own models through Claude Code. When the person's
   model is one of them, OpenCode's box gets that program too, and the person
   signs in to it once, before OpenCode starts. That sign-in stays in
   OpenCode's boxes.
   Every box is a computer of its own, and OpenCode keeps two things in its home
   that two computers can't share: its database, and the address of its program
   in the background. With one of each, two open boxes ended each other's
   program every few seconds, and one went on with the other's chats in its own
   project. So each open box of a project has a seat (`seat.rs`). The first one
   is where OpenCode keeps things by itself. A second box beside it gets its own database,
   which begins as a copy, with the chats and the sign-ins; rv copies the file
   and looks at neither. After that the two are apart: a sign-in with `/connect`
   in one is in the other at its next start, and Claude's is at once. A box takes the first free seat
   of its project. A chat that was at work when its box ended waits for the
   person.
   Codex has seats too, for its databases: two boxes damaged them within a
   minute. A new seat of Codex begins empty, and Codex finds the older chats from
   their files. Its program in the background is left out in every box. Claude and
   Pi write each chat to a file of its own, and need no seats.
7. **The guard also runs inside**, as the static Linux build of rv, mounted
   read-only. An update of rv leaves the one in an open box as it was. A box protects your computer, but a lent GitHub key can still
   delete a repository, so the stop list still matters there. What it stopped is
   written down by the box, so rv judges each such command again outside before
   it says so. A project's own settings cannot leave rv out in a box: its hook
   also stands, read-only, in the settings that Claude, Codex and OpenCode put
   above those of a project.
8. **A page that the agent serves opens outside too**, at the same address. An
   rv inside, as root, says on which ports the agent's programs listen
   (`ports.rs`). The rv outside listens there too, for this computer alone, and
   carries what a web browser says through a pipe of `msb exec`. It takes ports
   from 1024 to 32767. The higher ones, which programs get by chance, and the
   agent's own, with which it may steer itself, are there for one thing: a
   sign-in that comes back in the browser (`/callback?code=…`). So nobody has to
   paste the address of a page that did not load. That is one request to such an
   address, for a whole page that the person sees, and no other one follows it.
   xAI's own sign-in page may ask there behind the page too (`HAND_OVER`).
   A port that something on this computer has stays with it, also when that one
   starts later. Only a web browser gets in, known by the name that each of them
   gives itself (`Mozilla/`). Every other program is told so: a box that listens
   where a database or a model of this computer usually does must not hear its
   passwords and texts, nor answer in its place. So `curl` and a phone
   simulator's app don't reach a server in a box either.
9. **The agent ends, the box ends, and then the work comes home**, all of it and
   without a question. Undo first keeps what will be replaced, and `rv undo`
   puts the whole landing back. Two kinds wait:
   - A file that both sides changed is not overwritten. The box's version comes
     home beside it, as `notes.md.from-box`.
   - A file that something on this computer would run by itself (Git hooks,
     `.husky`, `.envrc`, `mise.toml`, an editor's settings and tasks, agents'
     settings, and the scripts that their hooks start) is held in
     `~/.rv/held`. rv names all of them, asks once on a terminal, and says where
     they are. `rv held` lists them later: a person reads one beside their own
     version, and lets it in or deletes it. What goes in is kept by undo first,
     like everything that comes home. So is a Git setting that gives a remote another address: the next
     push would go there.
   Commits come home as objects that your `git` fetches and checks. The box's
   `.git` folder never does, because its hooks and settings can start programs.
10. **Nothing is lost when something dies.** A second rv waits beside each box,
   in a session of its own. When the first one ends without finishing, because
   it was killed or its window closed, the second ends the box, brings the work
   home and leaves word for the next `rv`. When both are gone, the next start
   does it. Until then the copy stays, and `rv uninstall` refuses.
11. **A person can close a box from another window.** `rv box close` leaves a
   mark in the run's own folder, where the box cannot write, and lets the box
   end by itself. The rv that looks after the box does the rest, as at the
   agent's end, but asks nobody: what would run here waits in `rv held`. A box
   that does not end in five seconds is cut off.

### Why microsandbox, and why as a program

microsandbox starts a real micro-VM on Apple's hypervisor and on KVM, in under
100 ms on an M1 by its own account. It needs no daemon, no root and no Docker,
and its licence is Apache-2.0. It calls itself beta. rv runs its `msb` program
instead of linking its Rust library. The library would add 629 crates to rv and
still needs `msb` beside it.

`msb` 0.8.7 accepts rv's exact command line and rejects wrong ones; a test asks
the real one. By hand it booted on a real Mac in 14 s the first time and in 4 to
5 s after that.

microsandbox can swap keys too, but it does not scrub answers and cannot sign
for AWS. So rv keeps one key swap of its own, the same for `rv run` and for
boxes.

### Names

With `msb` alone, a box can ask any name server, and a name is enough to carry a
key out. So every name question is sent to rv, by a rule outside the virtual
machine, and TCP to the ports of name servers (53, 853) is closed. rv answers
with a made-up address from `198.18.0.0/15` and asks nobody. When the box then
connects to that address, rv knows which name it meant and looks it up itself,
at that moment, and refuses names that lead to this computer or its network.

What is left: whoever may reach the internet may tell it things. A connection to
`<anything>.example.com` still makes rv look that name up. It goes through rv,
and what the box can tell are stand-ins and your source code, not your keys.

### What rv ships for it

The Linux rv, and nothing else. rv does not pass on `msb`, `libkrunfw` (a Linux
kernel under GPL-2.0 in a library under LGPL-2.1), the image or an agent: this
computer gets each from its maker. So there is no source to offer and nothing of
theirs to sign.

A socket's path may be 104 bytes long on a Mac, and `msb` puts its sockets 52
below `~/.rv/box`. That fits every user name of up to 36 letters. With a longer
one rv says so and guards the agent without a box.

## 9. Files on disk

One folder, readable only by you.

| Path | What | Who writes it |
|---|---|---|
| `~/.rv/bin/rv` | the program | the installer |
| `~/.rv/lib/` | the Linux rv for boxes; `msb` and `libkrunfw`; the browser for boxes | the installer; the first `rv claude` that needs them |
| `~/.rv/before/<version>/` | the last two versions, for `rv upgrade --undo` | the installer; `rv upgrade` |
| `~/.rv/newest` | the newest version that is out | `rv` alone, once a day |
| `~/.rv/config.json` | which extra packs are on, and a no to analytics. Nothing else | `rv protect`, `rv analytics` |
| `~/.rv/log/2026-12.jsonl` | one line per decision, and what you asked an agent, its answer and how its commands ended, credentials taken out | every hook |
| `~/.rv/undo/<id>/` | one kept copy | every hook |
| `~/.rv/keys/index.json` | key names and sites, never values | `rv keys` |
| `~/.rv/keys/values.age` | only on Linux without a keyring: values sealed with your password | `rv keys` |
| `~/.rv/mcp/` | the MCP servers, what each one offers and what a person said yes to. No values | `rv mcp` |
| `~/.rv/browser/<project>/` | a file for each website a person signed in to, sealed; their key is in the key store | `rv browser share` |
| `~/.rv/analytics/` | a random id, and counts that wait to be sent (section 20). Not there when nothing is sent | `rv setup`, and once a day a process beside a hook |
| `~/.rv/term.json` | when you looked last, and the jobs that need no look any more | `rv term` |
| `~/.rv/box/` | the image, a home per agent and project, the agent's sign-in and programs that they share, the copies of running boxes, and the home of earlier rv in `home-before/` | `rv claude` |
| `~/.rv/held/<id>/` | files from a box that would run by themselves here, and beside them `<id>.json`: whose they are and where they belong | `rv claude`; `rv held` takes them out |

The log is JSON lines, one file a month. Several agents can write at once,
because one short append is whole on every system we support. You can `grep`
it. An agent can't open it: it holds what you asked the others. Agents have
`rv log` and `rv why`, which leave those words out.
A line from a box, or about one, names the box: the boxes of an agent in one
project share a home, and the rv in there knows its box by the variable `RV_BOX`.
The key-swap proxy of a box also writes down each site the box reached, with a
key or without one: the first connection to a host at once, then how many more
every few seconds. Only the host goes in, never what was sent.

`rv term` shows these files in one window while agents work. There is no
daemon for it: a thread looks at them four times a second. It also reads the
log that rv writes inside a box, which lies in that project's home and which the
agent can change. So it is read without following a link, never more than 1 MB
at a time, and only for a box that rv's own files know. Its words are shown and
nothing else: no id in it leads to a folder or a copy, and why something was
stopped is worked out again out here.

Each agent at work has a box of its own: who it is in the upper edge, its
newest steps inside, and what it changed so far in the lower one. The ones that
need the person come first. A job that is over is a small box below them.

It tells jobs, not commands. A job is what a person asked an agent for and all
that came of it, up to the answer. An agent that does not tell rv what it was
asked gets one job for as long as it goes on, named by what came of it: `Committed
“Release 2.4”`, `Looked around in 12 steps`. An agent that did nothing for ten
minutes is shown as quiet, not as working. What a job did is told in lines
such as `Ran the tests 6 times, the last run passed`. Those come from fixed
rules over the parsed commands. They are only for reading: the guard never sees
them, and a command that no rule knows is shown by its own short form. That an
agent says it is done is one thing, and what rv saw is another, so a job whose
last tests failed stays on top until the person has seen it. So does one that
ended with a question that nobody answered: its window was closed. How a command
ended is only said when nothing stands behind it that hides it: `npm test |
tail` always ends well, and then the words of the tests count.

Enter on a job opens its answer, because what came of the work is what a person
wants first. Agents answer in Markdown, so rv term shows headings, lists, code
and tables as they are meant, and Enter again shows the steps. The log keeps up
to 16 KB of an answer, and 4 KB of what was asked.

**A format only grows.** After `rv upgrade --undo` an older rv reads what a newer
one wrote. So a file here may get new names and never loses one or changes what
it means, and rv passes over a name that it does not know.

## 10. The rv before this one

rv began as a Swift program, with a daemon, `rvd`. Its code is at
github.com/christopherkarani/rykanv, and 0.3.3 is its last version. It had the
same name, `rv` in `~/.local/bin`, and kept its files in `~/.config/rv`, `~/.rv`
and `~/.local/state/rv`. The two cannot be on one computer: `install.sh` stops when it finds the daemon, changes nothing, and says
to take the old one off first.

This rv takes nothing over from it. The guard still knows its commands and the
places of its keys, for an agent that finds what is left of it.

## 11. What we drop

| Dropped | What that loses |
|---|---|
| The daemon, and the C hook that talks to it | Nothing a person sees. It was the least reliable part |
| Observe, pause, host modes | A way to try rv without stopping anything. `rv log` after the fact replaces part of it |
| Approvals, codes, "ask" | Letting one command through from the card. You run it yourself instead |
| AI judges | A second opinion on commands rv cannot read. Those run and are logged |
| Touch ID and the key-holding daemons | Proof that a person is there. Weakening rv now needs a terminal with no agent above it, which is weaker |
| The commit check | A secret in a commit is no longer caught. It is a separate product; a small Rust hook could bring it back |
| Policy documents, organisations, audit export | The enterprise story. It needs its own design later |
| Menu bar, dashboard | Screens. The log format is open, so they can read it |
| Following links and scripts deeply | The Swift rv opens some scripts and package manifests. This one does not. A script the agent wrote and then runs is not looked into |

## 12. What it protects against, honestly

It is built for an agent that makes mistakes, or that follows bad advice in a
web page. It raises the cost for one that attacks. It does not hold one that
does, unless it is in the box.

**The guard cannot see:**

- what a script does, when the agent writes it to a file and then runs it. rv
  reads it for undo only;
- what a program does by itself, such as `npm install` or a compiled binary;
- a command whose dangerous part comes from a variable, a download or an
  encoding. Those run and are logged as "could not read".

**Turning rv off.** Agents may not run rv commands that weaken it, write or
delete in `~/.rv`, edit the hook line in their own settings, or read key files.
That is checked for shell commands and for file tools, with the same limit for
scripts as above. So `rv uninstall`, `rv protect --off` and `rv keys add` also
refuse to run without a terminal, or when an agent is among the programs that
started them. That raises the cost, and is no wall.

A project's own settings can change an agent's hooks. In the middle of a session
rv keeps such a change out, a command that starts another agent in such a folder
is stopped, and every screen of rv says when a folder does that. The box does not
depend on those settings.

**Keys.** The agent sees only the stand-in in its environment. On a Mac the
Keychain should ask you before another program reads an item. On Linux nothing asks: any program in your session can read the
Secret Service. The real answer there is
the box. While `rv run` is running, the real key is in rv's memory, and a
debugger run as you could read it. A lent key can still be *used* for anything
the API allows.

**The box** is a real virtual machine, so it holds against an agent that
attacks. Its limits: it can use the internet, so it can send your source code
out. A key that was once committed is in the project's history, and the history
is in the copy. So is one in any other file that Git tracks. rv knows a value in a
file by its name, its shape, or because chance made it, so it can miss one, such
as a password of plain words that nothing calls one. And what comes home is code
you will run. A page of the box that you open is `http://localhost` to your
browser, so it is sent the cookies that other pages there have set.

**The log** can be edited by anyone who can write your files. It is a record,
not evidence. The guard stops an agent that opens it by its name. A script that
an agent writes and runs can still read it, like any other file of yours.

## 13. The open source we stand on

Everything linked into rv has a permissive licence. All 322 crates behind the Mac
program and all 340 behind the Linux one were checked.

| For | Pick | Version, last release | Licence | Why | Runner-up | We switch when |
|---|---|---|---|---|---|---|
| Reading shell | brush-parser | 0.5.0, Nov 2026 | MIT | Pure Rust, full tree, best score of the two that build in Rust | tree-sitter-bash 0.25.1 (MIT, C code, 2,020 of 2,048) | It stops being kept up, or a hostile text gets past our checks |
| TLS | rustls, aws-lc-rs | 0.23.49, Dec 2026 | Apache/ISC/MIT | The standard choice. Its older crypto option is being retired | the system's own TLS | |
| HTTP | hyper | 1.13.1, Dec 2026 | MIT | What nearly every Rust proxy stands on | pingora 0.9.1 (a whole server) | We need HTTP/2 for a key |
| Certificates | rcgen | 0.14.12, Dec 2026 | MIT/Apache | Can limit an authority to named sites | | |
| Key store | keyring-core, with the Mac and Secret Service stores | 1.1.0, 2026 | MIT/Apache | One interface, both systems, no C | calling `security` and `secret-tool` | |
| Sealed key file | age | 0.13.0, Dec 2026 | MIT/Apache | A known format that other tools can open | | |
| Box | microsandbox, as a program | 0.8.7, Dec 2026 | Apache-2.0 | Real VM on Mac and Linux, no daemon, no Docker | Apple's `container` on Mac with Firecracker on Linux: two systems instead of one | It fails to boot reliably on your Mac, or the project goes quiet |
| The browser of a box, as a program | Debian's Chromium, the headless shell | 2026.12.1 of rv's own package, Dec 2026 | BSD-3-Clause and others, as Debian lists them in it | Its security fixes come from Debian, and it may be passed on. Google's own builds may not | Playwright's build | Debian falls behind |
| Hashes of what rv downloads | sha2 | 0.11.3, 2026 | MIT/Apache | The usual one, pure Rust | aws-lc-rs, which is linked already | |
| Terminal, files, signals | rustix, and tokio's signals | 1.1, 2026 | MIT/Apache | System calls without `unsafe` in rv | nix | |
| Free copies | reflink-copy | 0.1.34, Dec 2026 | MIT/Apache | Clones on APFS, Btrfs, XFS | plain copies | |
| Git | your own `git` | | not linked | Same answers you get | gix 0.91.0 (large, still incomplete for this) | |
| What a service's key looks like | the rules of Kingfisher, without its engine | 5.0.1, Dec 2026 | Apache-2.0, and MIT for those from Betterleaks | 603 rules that MongoDB keeps up, each with an example | our own list | |
| Command line | clap | 4.6.10, 2026 | MIT/Apache | Help, suggestions, completions | lexopt (tiny) | |
| Colour | anstream | 1.0.1 | MIT/Apache | Respects pipes and NO_COLOR | | |
| Pickers | cliclack | 0.5.8 | MIT | The look of the Vercel CLI, can be themed | inquire 0.9.5 | |
| AWS signing | aws-sigv4 | 1.7.2, Dec 2026 | Apache-2.0 | Amazon's own, and right on all 36 of Amazon's examples that are valid HTTP | reqsign-aws-v4 4.0.0 | |
| MCP | rmcp | 3.17.0, Dec 2026 | Apache-2.0 | The official Rust library, both sides of the protocol, sign-in included | writing it ourselves | |
| Codex's settings | toml_edit | 0.25 | MIT/Apache | Changes one entry and leaves a person's comments and order alone | | |
| Release | this repo's scripts, with cargo-zigbuild 0.25.1 | Linux builds from any machine | MIT | They sign and notarise too | cargo-dist 0.34.0 | The scripts get in the way |

**Kingfisher's engine stays out.** It makes one automaton out of all rules. That
takes 12 to 15 s at the first start, and later half a second with a trusted
file of 5 MB on the disk. It also needs a native library, and a newer Rust than
ours. `rv-known` has 515 of the rules in a table (`update.py` writes it, and
says which it leaves out), makes a rule ready when a text has one of its words,
and is there in 2 ms. On five sets of made-up keys it found what the engine
finds, but for one file that is not UTF-8. rv never uses Kingfisher's way to ask
a service whether a key works: that would send the key there.

**Looked at and turned down.** hudsucker, a ready-made proxy library: it makes
its certificate for the address it was asked to connect to, and a box connects
by number, not by name. nono, a sandbox without a VM: promising for computers
without a hypervisor, but it is 170,000 lines and not yet 1.0. git2: its C
library is GPL with an exception. yash-syntax, flash, birdcage: GPL-3.
hakoniwa: LGPL-3. clonefile: MPL-2.0.

### Rules for what we ship

The box image is the official one of Node.js, and comes from there. The agents
are installed inside the box, on first start, by their makers' own installers,
into the agent's home. That also keeps them up to date.

## 14. Where it runs

| | Guard, undo, log | Keys | Box |
|---|---|---|---|
| Mac, Apple Silicon | yes | Keychain. Go tools need the second door | yes, macOS 14 or later |
| Mac, Intel | yes | the same | no |
| Linux with KVM | yes, one static program | Secret Service, or a sealed file | yes |
| Linux without KVM, CI, cloud containers | yes | sealed file | no |
| Windows | not planned. The Linux program may work inside WSL; nobody tried | | |

Agents: Claude, Codex, Cursor, OpenCode, Pi, Antigravity, Grok, Hermes, OpenClaw
and Muse. Boxes run the five that have a Linux program: Claude, Codex, OpenCode,
Pi and Antigravity.

## 15. What was measured

**From process start to process end**, a Linux build of 12.3 MB, log written,
1,000 runs each, on a shared computer with four cores, in milliseconds:

| | median | 95% | 99% |
|---|---|---|---|
| Short command, runs | 1.70 | 1.98 | 2.27 |
| Short command, stops | 1.70 | 1.96 | 2.24 |
| 120-line script, runs | 6.85 | 7.66 | 8.37 |
| 120-line script, stops | 5.58 | 7.08 | 7.63 |

The build of 25 December has the MCP gateway, the browser and Kingfisher's rules
in it as well. It is 23 MB on Linux and linked statically. The hook never reads
those rules, so they add nothing to its time.

**Commands made to break it.** 23 shapes of padding and nesting: all stopped, the
slowest after 50 ms. An honest script of 800 commands runs, in 15 ms. 40 rounds of
random changes to 936 commands: the slowest answer took 46 ms, and none of 60,960
new spellings turned a stop into a run.

**The rows rv is held to.** Of 905 rows in four corpora, 811 have the answer the
row wants. 94 are settled, each with its reason. None of 649 ordinary commands is
stopped.

**Key swap, end to end, against a local HTTPS server.** curl, Python, Node and
`git ls-remote` work unchanged, and so do Python requests and a Go program on
Linux. The swap starts in 1.3 ms and a request through it takes 0.47 ms. An
impostor site gets nothing. Another site sees only the stand-in.

**Key store.** Put, replace, read and forget work against a real GNOME Keyring.
Opening the sealed file takes 1.1 to 1.2 seconds, on purpose.

**Mac.** On one Apple Silicon Mac: built in 2 minutes, 9.8 MB. The hook answers in
8.1 ms from start to end, 10.1 ms at the slowest. Claude Code itself asked it in a
practice project: a delete came back with `rv undo`, and `git reset --hard`
stopped.

**Copies.** Small files are copied four at a time. 20,000 of them take 0.3 s
on Linux without cloning. On a busy Mac, cloning them one by one took 3.3 s and
four at a time 1.1 s.

### What is not proven yet

A real box has run on one Mac (25 December): `mac-check` started Claude Code,
Codex, OpenCode, Pi and Antigravity in one, a made-up Stripe key was swapped on
the way out, nothing in the box reached the Mac or its network, and the work
came home after rv, its window and the box were killed.

None of this has been tried:

- signing in to an agent in a box, and a computer that sleeps meanwhile;
- Keychain prompts, and what Go programs and Apple's own `curl` trust;
- an agent that uses the browser of a box on a Mac, and an engine whose files
  were changed;
- a real agent other than Claude Code calling the hook, as opposed to its
  recorded requests, and whether each agent treats the exit code 2 of a missing
  rv as a stop.

## 16. Risks, worst first

1. **The box does not boot reliably on a Mac.** It is one young project
   (0.8.7, beta). It boots on one Mac; `mac-check` is the test for others.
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
   stand behind them, and `tests/fuzz.rs` keeps looking.
6. **`msb` changes its options.** It is pinned, and a test asks the real one
   whether it understands us.

## 17. How we know it works

- **The list is the contract.** `crates/rv-guard/tests/behaviour` holds what
  must stop and what must run, from the text of a command to the answer.
- **rv's own corpora** are in `crates/rv-testkit/fixtures`. A row says stop or run, and
  every row must match. Where another answer is better, the row is not edited. It
  goes into `crates/rv-guard/tests/settled.json`, with its reason.
- **Each rule brings its examples:** commands it must stop, and look-alikes.
- **Recorded commands.** `RV_REPLAY=file cargo test -p rv-guard --test replay`
  compares recorded verdicts with rv's. It prints counts and row numbers, never
  commands.
- **Break it on purpose.** `tests/hostile.rs` holds every shape that must stop
  in time.
- **Real programs.** The key swap is tested with the real curl, Python, Node
  and Git, not with a mock.
- **Recorded requests** for all ten agents check each codec, and one recorded
  stop card per agent checks the wording.
- **On a Mac,** `release/mac-check/check.py` starts real boxes with real agents.

## 18. One set of MCP servers

A person adds a server once, with `rv mcp add linear`. Every agent on the
computer has it, and no agent sees its key.

```
 Claude ─┐                         ┌─ npx some-server   (KEY=<stand-in>)
 Codex  ─┼─▶ rv mcp serve <app> ───┼─ https://mcp.linear.app   (signed in by rv)
 Cursor ─┘   one for each app,     └─ …
             started by the app
```

1. **One entry.** Each app gets a single server in its settings, `rv`, which
   starts `~/.rv/bin/rv mcp serve <app>`. There is no daemon: the app starts
   it and ends it. A server that is added later needs no change in any app and
   no restart, because a running one looks at `~/.rv/mcp` every second and tells
   its app that the list changed.
2. **What the agent sees** comes from the copy that rv kept when the server was
   added, so an app starts without waiting. The server itself starts when an
   agent first calls one of its tools.
3. **Changed words wait.** The text of a tool is an instruction to the agent. When
   a server changes it, agents keep the text that the person accepted, until
   the person accepts the new one. A new tool waits as well.
4. **Many tools.** Above 40, apps that cannot search tools themselves get two
   instead, `find_tool` and `use_tool`. Claude and Codex always get them all.
5. **Keys.** A server's key is one of `rv keys`, in one place. When it is swapped
   or removed there, an open agent's next call goes by that. A program gets a
   stand-in, as in section 7. A server on a website gets the key from rv, on the
   way out, and only when it is one of the key's sites or the person let it have
   the key. The person signs in to a server in the browser, and rv keeps that
   sign-in in the key store, and signs out at the service when the server is
   removed, where the service offers that. A program's value whose place nobody
   can know is given to that program as it is, and to nothing else. Values are
   taken out of every answer.
6. **What was there before.** An app's own servers move over when rv has the very
   same one, and rv remembers them. `rv uninstall` puts them back as they were,
   but for a key that was removed since. A project's `.mcp.json` is only read, and
   nothing in it starts before a person said yes.
7. **Only a person** adds, removes, repairs or switches servers. The guard
   stops an agent that tries, and rv itself asks for a terminal with no agent
   above it.
8. **When a server fails**, the agent gets one sentence with the reason and the
   command that helps, and `rv mcp` and `rv doctor` show the same one. When rv
   ends, nothing that a server started is left running.
9. **In a box.** The agent's one entry is there too, and `rv mcp serve` inside is
   only a pipe. It connects to `servers.rv.internal`, a name that `rv claude`
   outside answers itself, over the way that all of the box's traffic takes. So
   servers run outside, with their keys, and one that is added later reaches a
   box that is open. A server that would use this computer is a door in the
   box's wall, so it stays out: one that steers a browser or the screen, writes
   files or runs commands. rv knows these by their name and by what their tools
   are called. A person can let one into the boxes of one project.

**What it does not do.** A server that runs on this computer runs as the person,
with no walls around it, as it did before. Its tools are not judged by the
guard. A website that speaks only the oldest form of the protocol (`/sse`) is
tried at `/mcp` and otherwise refused. A server that hides what it does behind
harmless names is given to a box as harmless.

It was tried with three public servers from npm. Claude Code, Codex, Gemini and
OpenCode read the entry, and OpenCode connected through it. Signing in was tested
against a server of our own, and not yet with a real one.

## 19. The browser of a box

An agent that builds a web page has to look at it. In a box it cannot use the
browser of this computer, and should not: that one is signed in to everything.
So every box has a browser of its own, and its agent knows from the start.

```
 this computer                       │ the box
                                     │
 the person's browser                │   agent ── rv mcp serve
   ▲ 127.0.0.1, a page of rv         │              │
 rv browser ──socket── rv claude ◀───┼──────────────┘
                          │          │
                          └─ stdin ──┼─▶ service (root) ─▶ Chromium (user 1900)
```

1. **Where it comes from.** Debian's Chromium with its libraries and fonts, 157
   MB, once for this computer. rv knows its hash. It is mounted read-only, so
   the image stays that of Node.js. rv gets it while the first box is at work,
   so a box never waits for it: the folder is in the box from the start, and
   gets filled. Whoever uses it earlier waits: an agent's call up to 45 seconds,
   and then it hears how much is here; a program that starts Chrome up to a
   minute.
2. **The service** is a Python program that rv starts in the box as `root`,
   with `msb exec`. It steers Chromium over a pipe. Only rv can talk to it, over
   its input and output: no program in the box finds a door to it. Chromium runs
   as a user of its own, so the agent cannot read its memory or its files.
3. **The agent's tools** come with rv's other servers (section 18): open, read,
   screenshot, click, type and a few more. Scripts and the console work only on
   pages of the box itself. On any other site they would read the sign-in.
4. **The project's own tools.** Playwright, Puppeteer and Chrome DevTools find a
   Chrome at the usual place. It is the same Chromium without the sign-ins. MCP
   servers that steer a browser run in the box too, instead of staying out.
5. **`rv browser`** shows the screen in a window of the person's own browser. The
   person can take over; the agent waits meanwhile and sees nothing. The page is
   on 127.0.0.1. Its address works once, and every request needs a second key
   that no other page or program is given.
6. **`rv browser share <site>`** lets the person sign in to one website, by hand,
   in a place of its own in that Chromium. Only what this site needs is kept: for
   this project, sealed, with the key in the key store. The agent uses the site
   and cannot read the sign-in. `rv browser forget <site>` deletes it and signs
   out in every open box of the project.
7. **At the sites of lent keys** (section 7) rv answers with a certificate of its
   own. Chromium accepts exactly that one key, and no other wrong certificate.

**What it does not do.** An agent can do at a shared site what the person can do
there. A web page may trick it into that, so an account with few rights is the one
to share. Sign-ins with a passkey or Touch ID do not work, and some sites refuse a
browser that software steers. A sign-in that is shared in one box reaches other
boxes that are open only when they start again. Without a keyring, as on a server, a
sign-in ends with its box. Chromium does not know the certificate authority of a
company. A Chromium that Playwright downloads by itself lacks libraries in the
box; the channel `chrome` works.

## 20. What rv sends to its makers

Anonymous counts, to PostHog, unless a person says no. `rv setup` says so once,
with the command that ends it: `rv analytics off`. `DO_NOT_TRACK=1` and
`RV_ANALYTICS=0` end it too. All of it is made in `rv-cli/src/analytics.rs`, and
the first two events, from before rv is there, in `release/install.sh`.

| Event | When | What is in it |
|---|---|---|
| `install_started` | `install.sh` starts, and has said so | nothing more |
| `install_failed` | it, or the setup it ends with, does not end well | the step, the exit code, and whether a person ended it |
| `install` | the first `rv setup` that ends well | nothing more |
| `daily_active` | once a day that rv is used | how many calls ran and were stopped, the packs and agents that are on, how often each of rv's commands was typed |
| `first_stop` | once | the rule, and how many minutes after the install |
| `box_start` | each `rv claude` and its like | the agent, whether it came up, how long that took or at which step it ended |
| `uninstall` | before rv's folder goes | how many days after the install |

Each has a random id, rv's version, the system and its version, and
`product: rv`. The events and their names are those of the Swift rv.

- **Never** a command, a path, a name, a key, or a word that a person typed. Every
  text is one of rv's own, and is cut down to letters, digits and `. _ : -`.
- **Nothing before the person knows.** The id is made when `rv setup` has said its
  line, or `install.sh` its own, which names `DO_NOT_TRACK=1`. Setup goes on with
  the installer's id. Until then nothing is written or sent.
- **Nobody waits.** At most once an hour a hook starts a process of its own, which
  counts from rv's log and sends with the system's `curl`. What could not be sent
  waits, and each event has an id, so that it counts once.
- **A no deletes** the id and all that waits.
- A build without `RV_POSTHOG_API_KEY` in its environment has no key, and writes
  and sends nothing. The rv inside a box never does.

PostHog sees the address that a request comes from. Whether it keeps it is a
setting of the project there: Settings, Project, General, "IP data capture
configuration".

## 21. How a new version gets here

**What goes out.** `.github/workflows/release.yml` builds, signs and notarises on
GitHub's computers, installs the result on five of them, and leaves a draft. A
person publishes it. In a release are one package for each kind of computer,
`install.sh`, and `SHA256SUMS` with a signature of rv's release key. The name of a
package has the version in it, so the signature covers that too.

**The first time.** `install.sh` checks the signature against the key it carries,
then the package against the signed list, and then `rv setup` goes on in the same
screen. When no folder on the `PATH` has rv, setup writes one line into the
settings of the person's shell. `rv uninstall` takes it out.

**Every later time.** `rv upgrade` does the same with a key that is part of the
program, so whoever holds the download page cannot replace rv. Before the new
one guards anything, in this order:

1. Its version is newer. An old release, signed as it is, changes nothing.
2. It stops five commands that every rv must stop, and lets one run.
3. It says about the commands of the last seven days what this rv says. Where it
   does not, the person sees which and decides. Only the log is asked; nothing
   runs. 2,000 commands take about 0.2 s.
4. Both files, the program and the Linux rv for boxes, take their place in one step
   each, never one without the other for longer than that.
5. The new rv writes its hooks for the agents that were guarded, and each hook has to
   answer. When one does not, the old pair comes back.

A box that is open goes on with the rv it began with. `rv upgrade --undo` goes
back to the version before, without a connection.

**Who may.** Only a person: rv stops an agent that types it, and asks for a
terminal without an agent above it. `rv upgrade --list` is free.

**What it asks the internet.** `rv` alone, typed by a person, looks at the release
page on GitHub at most once a day and beside the screen, and says on the next one
that a newer version is out. It sends nothing about this computer, and gets nothing
but the signed list. `RV_NO_UPDATE_CHECK=1` ends that. No hook does it, and rv
never upgrades by itself.
