# The build, in five lanes

Read [ARCHITECTURE.md](ARCHITECTURE.md) first, sections 1 to 4. The skeleton
compiles, and `rv hook claude` already judges, writes the log and answers. The lanes fill in what says `todo!("lane …")` or returns an empty list.

| Lane | Builds | Rough size | Needs a Mac |
|---|---|---|---|
| A | The guard: shell reading, and the places a command deletes, moves or writes | 2,000 lines | no |
| B | rv protects itself, key files, agent settings, all ten agents, setup and doctor | 2,300 lines | yes |
| C | Keys and `rv run` | 1,300 lines | yes |
| D | Undo, the log and its screens | 1,900 lines | a little |
| E | The box, and shipping | 1,600 lines | yes, first of all |

They can all start now. Nobody waits for anybody.

## Rules for every lane

**Files.** Each lane owns the files listed under it, and no file is in two
lanes. These belong to the person who merges: `Cargo.toml`, `Cargo.lock`,
`crates/rv-testkit`, everything in `crates/rv-core/src` except `redact.rs`,
`crates/rv-cli/src/{main,args,screens}.rs`, and
`crates/rv-guard/tests/settled.json`. To change one, send a small
commit with only that change. It goes in first and everybody rebases.

**Signatures** marked `pub` in the skeleton are the contract between lanes.
Changing one is such a small commit too.

**Swift sources** named below are the reference for *behaviour*. Read them for
the cases, not for the structure. Prefer dropping a concept to porting it. When
the Swift code and the list of 21 December differ, the list wins.

**Corpus rows are never edited.** A row that the list turned from stop to run
goes into `settled.json`, with one sentence that says why.

**Done** means all of this passes, and the lane's own list too:

```
cd rust
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
bash ../Scripts/preflight.sh
grep -rn 'todo!("lane X' crates        # nothing, for your X
```

Files stay under 800 lines. No `unsafe`. No new crate with a copyleft licence.
A new dependency is named in the pull request with its licence.

**Speed.** The hook is what an agent waits for. Lanes A, B and D run this before
and after, and name any number that grew by more than 10%:

```
cargo build --release -p rv-cli
cargo run -p rv-cli --example cold_start -- target/release/rv
```

Today: 1.70, 1.70, 6.85 and 5.58 ms at the median, on a shared computer with
four cores. Compare with a build of the commit before yours, on the same computer.

---

## Lane A: the guard

**Goal.** Every command that the stop list names stops. Every other command runs.

**Files.**
- `crates/rv-shell/**`
- `crates/rv-packs/**`
- `crates/rv-guard/src/{lib,judge,watch,args,places,touches,rules}.rs`
- `crates/rv-guard/src/rules/{folders,downloads}.rs`
- `crates/rv-guard/tests/{behaviour,corpus,fuzz,hostile,places,replay}.rs`
- `crates/rv-cli/src/screens/test.rs`

**Where a change goes.**

- A tool does harm that rv does not know: a rule in `rv-packs`, from the tool's
  manual, with the commands it must stop and look-alikes that must run.
- A program deletes, moves or writes files: say so in `touches.rs`. The places
  in `rules/folders.rs` do the rest.
- Harm is hidden in a spelling, a wrapper or another program: `rv-shell`.
- Only strings written out in full are read. A variable is "could not read", and
  runs, but for a folder to delete.

**Accepted when.**

- `cargo test -p rv-guard --test behaviour`: the list, a developer's day, and
  what was tried to get past the guard.
- `cargo test -p rv-guard --test corpus -- --nocapture`: every row matches or is
  settled, and 0 of 649 ordinary commands are stopped. Name every row you settle
  in the pull request.
- `RV_FUZZ=40 cargo test --release -p rv-guard --test fuzz`: no panic, no answer
  after 100 ms, and no stop that turns into a run by adding spaces, quotes or
  line breaks.
- The private recorded commands, on a machine that has them:
  `RV_REPLAY=<rows.json> RV_REPLAY_HOME=<their home> cargo test -p rv-guard --test replay -- --nocapture`
  stops 16 of 1,179. Explain every row that changes. The commands are private.
  Never copy one into a test, a commit or a message; make up a similar one.
- The Swift rv as referee: run its verdicts through the same test
  (`{"command": …, "cwd": …, "stopped": true}` per line). Every row that differs
  is explained.

**On a Mac.** Nothing.

---

## Lane B: rv protects itself, and speaks to every agent

**Goal.** An agent cannot turn rv off, change it, or read keys. All ten agents
are wired by `rv setup`, and `rv doctor` proves it.

**Files.**
- `crates/rv-guard/src/rules/{rv_itself,key_files,agent_settings}.rs`, and
  folders of the same names if they grow
- `crates/rv-guard/tests/protect.rs` (new)
- `crates/rv-hooks/**`
- `crates/rv-cli/src/person.rs`
- `crates/rv-cli/src/screens/{setup,doctor,protect}.rs`

**Work.**

1. `rv_itself.rs`: rv commands that weaken rv; any write, move, delete or kill
   aimed at rv's folder, program or hook line. Protect `~/.rv2` and, while both
   live side by side, the Swift rv's `~/.config/rv`, `~/.rv`, program and
   daemon. The corpus speaks of the Swift paths, so this is also what makes it
   pass. Reference: `Sources/RVEngine/{SelfProtectionGuard,RVInstallPathGuard}.swift`.
2. `key_files.rs`: the 35 rows of
   `Sources/RVDomain/SecretPathCatalog.swift`, for commands and for file tools,
   and `~/.rv2/keys` and the home volumes in `~/.rv2/box`. Use `places::real`,
   so that a link to a key file counts as the key file.
3. `agent_settings.rs`: agents started with their safety off, and edits of
   the files that name MCP servers and hooks. Also a project's own
   `.claude/settings.json` when the edit turns hooks off. Reads run.
4. The nine codecs in `crates/rv-hooks/src/hosts`. `claude.rs` is the example.
5. `wiring.rs`: check, install, remove. `shell_line` is done and tested: a
   missing rv stops the command. OpenCode, Pi, OpenClaw and Hermes load a small
   script. Start from `Sources/RVHooks/Resources/hosts`, and make it much
   shorter: call `rv hook <agent>`, and stop on anything unexpected.
6. Screens: `rv setup`, `rv uninstall`, `rv protect`, `rv doctor`. Whatever
   weakens rv calls `person::agrees` first.
7. Last: `rv setup --switch`, as in ARCHITECTURE.md section 10.

**Depends on.** `places.rs` from lane A, which is finished; ask for changes.
`rv_box::readiness` and `rv_keys::store::open` for the doctor screen. Until they
exist, the doctor says "not checked".

**Accepted when.**

- `corpus` shows open 0 for the 170 self-protection rows of door-bypass and for
  `mcp-host-config`. The 42 allow rows of `mcp-host-config` still run.
- `cargo test -p rv-guard --test protect`: attacks on rv, key files and settings.
- `cargo test -p rv-hooks`: for each of the ten agents, every recorded request
  in `Tests/RVHooksTests/Fixtures/<agent>` is read as its name says, and the
  recorded cards in `stop-shape` and `self-protection` come out the same.
  `wire.rs` does this for Claude today; extend it to `Host::ALL`.
- `install`, then `remove`, on a settings file with other people's hooks,
  comments where the format has them, and an odd key order gives back the same
  bytes. `install` twice adds one line.
- `rv uninstall` started by a script under a program called `claude` refuses.

**On a Mac.** With each agent that is installed there: `rv2 setup`, then ask it
to run `git reset --hard` in a scratch repository, and see the card. Move
`~/.rv2/bin/rv` away and ask for `ls`: the agent must be stopped and told why.
Start one agent while the Swift rv is wired too; both must be asked.

---

## Lane C: keys and rv run

**Goal.** `rv keys add`, `rv run`, and a key that works in the program, in no
other place, and never shows.

**Files.**
- `crates/rv-keys/**`
- `crates/rv-cli/src/screens/{keys,run}.rs`

**What works already.** Stand-ins, the run's own authority, the swap, scrubbing
of streaming answers, and the system key store, with tests that use the real
curl, Python, Node and Git.

**Work.**

1. `store.rs`: `known`, `add` and forget with the index, and the sealed file
   for Linux without a keyring. The password is asked once per run.
2. `run.rs`: the session. Foreground, terminal, signals and exit code are the
   program's own. The certificates file is removed at the end.
3. `rv keys add`: known names fill in their site. The table is
   `Sources/RVIsolation/Resources/providers/providers.json`, 32 providers; read
   it at build time from there.
4. The second door, for programs that ignore the certificate variables:
   `http://127.0.0.1:PORT/<key>/…` and the variables in the table. The path
   carries the run's password, because these programs send no proxy password.
5. AWS: sign again with `aws-sigv4`. `tests/signing.rs` proves the library on
   Amazon's examples. Refuse a service or region other than the key's own.
6. Plain `http://` requests, web sockets, and the limits of
   `Sources/RVIsolation/SecretGatewayProtocol.swift`: header size, header count,
   doubled `Content-Length`.
7. Scrubbing in every spelling the Swift one knows: base64 in its three
   alignments, URL encoding, JSON escapes, a value cut in two by a chunk.

**Depends on.** `rv_core`. Lane E uses `Loan`, `Proxy` and
`session_environment`; do not change them without telling it.

**Accepted when.**

- `cargo test -p rv-keys`: the 7 swap tests and the 36 signing examples still
  pass.
- Every case in `Tests/RVIsolationTests/SecretGatewayScrubTests.swift` has a
  twin that passes, and so do the attacks in
  `SecretGatewayLinuxAttackTests.swift` and `GatewayRequestFuzzTests.swift`
  that do not need the daemon.
- A test starts `rv run env`, `rv run sh -c 'ps e'` and a program that fails:
  no output, argument list or file under `~/.rv2` holds the value. Search for it
  in the test.
- After `rv run` ends, the port is closed and a kept stand-in gets nothing.
- `dbus-run-session` with a real keyring: `-- --ignored` passes.
- A request through the swap stays under 1 ms at the median, now 0.47.

**On a Mac.** Which programs trust the certificates: Apple's `curl`, Homebrew's
`curl`, `git`, Node, Python, `gh`, `terraform`, the Stripe CLI, `aws`. Make a
table and put it in ARCHITECTURE.md. Reading one of rv's Keychain items with
`security find-generic-password` must ask first. See whether each update of rv
makes the Keychain ask again; if so, the item must be tied to the Developer ID
and not to one build.

---

## Lane D: undo, the log and its screens

**Goal.** What a command takes away comes back with `rv undo`. `rv log` and
`rv why` explain any decision in plain words.

**Files.**
- `crates/rv-undo/**`
- `crates/rv-log/**`
- `crates/rv-core/src/redact.rs`
- `crates/rv-cli/src/{hook,look}.rs`
- `crates/rv-cli/src/screens/{home,log,undo}.rs`

**Work.**

1. `losses.rs`: from a parsed command to what it takes away. Reference:
   `Sources/RVDomain/CommandLosses.swift`,
   `Sources/RVUndo/UndoLossFinder.swift`.
2. `keeper.rs`: keep, list, put back, sweep. `copy.json` is written last. Ask
   the user's `git` with `--no-optional-locks` and with hooks and
   `core.fsmonitor` turned off, because a project's Git settings can start
   programs.
3. `hook.rs` calls the sweep at most once an hour, after the answer is out.
4. `redact.rs`: everything that
   `Tests/RVServiceTests/CommandLineRedactionTests.swift` and
   `KeyRedactionCorpusTests.swift` expect.
5. Screens: bare `rv`, `rv log`, `rv why`, `rv undo`. The look is in `look.rs`:
   `◆ rv`, ✕ stopped, ✓ done, → next. Lists use `cliclack` when there is a
   terminal, and plain lines when there is not. Lanes B, C and E use the same
   functions; add to them, and keep the old ones.

**Depends on.** `rv_shell::Reading` from lane A. Its fields are finished; more
commands will appear in it over time.

**Accepted when.**

- Every loss in `Tests/RVUndoTests/UndoLossTests.swift`,
  `UndoOutsideTests.swift` and `UndoPathspecTests.swift` that names a path, a
  branch or a stash has a twin in `crates/rv-undo/tests` that passes.
- Round trips on a real repository made by the test: `rm -rf` of tracked,
  untracked and ignored files, `git reset --hard`, `git checkout .`,
  `git clean -fdx`, `git stash drop`, `git branch -D`, `> file` and `mv` over a
  file. After `rv undo`, the folder is byte for byte as before, with the same
  modes, links and Git status.
- Undo, then undo again, brings back what the first undo replaced.
- A process killed in the middle of keeping leaves nothing that `rv undo`
  offers.
- Two hooks at once, 200 times: two whole log lines each time.
- 20,000 small files are kept in under 2 s without cloning, now 0.35 s in the
  spike. 200,000 files stop at the budget, and the command still runs.
- No row of the redaction tests leaves a credential in the log.

**On a Mac.** The round trips again on APFS, where 1 GB must be kept in under
100 ms. A look at every screen in Terminal and Ghostty, light and dark.

---

## Lane E: the box, and shipping

**Goal.** `rv claude` on the owner's Mac: one word starts Claude in a box on a
copy of the project, Claude signs in there once, and the work comes home by
itself when it ends.

**Files.**
- `crates/rv-box/**`
- `crates/rv-cli/src/screens/boxed.rs` and `boxed/**`
- `rust/release/**` (new): building, signing, the installer

**First, before anything else.** One boot of the pinned `msb` on a real Mac with
Apple Silicon, by hand, with the command line from
`Engine::start_command`. Then: Claude's `/login` in it, and one HTTPS request
through the key swap. If this fails and no fix is in sight, stop and say so. The
other lanes do not need the box, and section 13 of ARCHITECTURE.md names the
runner-up.

**Work.**

1. `readiness`: the hypervisor, the length of the path, and `msb` and `libkrunfw`
   with the pinned hashes. rv gets both at the first start.
2. `ProjectCopy::make` with clones, stand-ins in `.env` files. Reference for
   the cases: `Tests/RVIsolationTests/BoxCopySecretMaskTests.swift`.
3. `rv claude`: copy, loans, swap, box, end. The box has at most the memory and
   processors the computer can spare. Ctrl-C ends the agent, not rv.
4. The guard inside: `rv-linux` is mounted at the installed place, and the
   agent's hook in the home volume is written by that rv, inside the box, before
   the agent starts.
5. The official Node.js image, and the makers' own installers run inside the box
   the first time, into the agent's home. See "Rules for what we ship" in
   ARCHITECTURE.md.
6. `home.rs`: what changed, and bringing it home without a review. Only files
   that would run by themselves wait. Commits come as objects that the person's
   own `git` fetches and checks.
7. What happens when the terminal closes or rv is killed: a second rv ends the
   box and brings the work home, or the next start does.
8. Shipping: the Mac program and two static Linux programs, with the scripts in
   `rust/release/`: `build.sh`, `sign-macos.sh`, `pack.sh`, `install.sh`, and
   `test.sh` for the last two. The installer writes to `~/.rv2` and links
   `~/.local/bin/rv2`. An update renames the new file over the old one and never
   writes into it.

**Depends on.** `rv_keys::{Loan, Proxy, session_environment}`, which work now.
`rv_undo::Keeper` for coming home; until lane D lands, test against a stub.

**Accepted when.**

- `cargo test -p rv-box`, and with `RV_MSB=<msb>` also `-- --ignored`: the real
  `msb` understands every option.
- Every case in `Tests/RVIsolationTests/BoxHomecomingSafetyTests.swift` and
  `BoxHomecomingScanTests.swift` that is about files has a twin that passes: a
  link out of the project, a Git hook, `.envrc`, a file that both sides
  changed, a name that differs only in upper and lower case.
- A project of 4,000 files is copied and compared in under 1 s on a Mac.
- No file under the copy holds a key from the original's `.env`.

**On a Mac, and on a Linux machine with KVM.**
`python3 rust/release/mac-check/check.py` checks all of this but the lid and the
sign-in, without anybody at the keyboard.

- Start to prompt in under 5 s the second time. Write the number down.
- Inside: `git reset --hard` shows the stop card; `curl https://example.com`
  works; `curl` to a site with a lent key works; `env` shows stand-ins only.
- Kill `rv` from another terminal: the box ends too, and nothing in it can reach
  the internet any more.
- Close the lid for ten minutes. Then type.
- An unsigned or changed `msb` is refused with a sentence that says what to do.

---

## Putting it together

1. Lanes merge in any order.
2. When A, B and D are in, the guard is whole. Wire `rv2` beside the Swift rv on
   the owner's Mac for a week. Compare the two logs.
3. When C is in, `rv2 run`. When E is in, `rv2 claude`.
4. The switch in ARCHITECTURE.md section 10 is the owner's decision.
