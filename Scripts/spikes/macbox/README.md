# Mac box spikes S1 to S4: runbook

Throwaway code on a spike branch. **Never merge it.** It answers four questions
the Mac box plan (https://claude.ai/artifact/Mf1sFaPyBrD7u2G884TZbR) could not
answer by reading code, before any product code is written. Gate G0 is
Monday 14 December 2026.

Status of this kit: written in the cloud on 10 December, where Swift for macOS
cannot be compiled. The shell and Python parts are syntax-checked and the
proxy is tested; **the Swift part has never been compiled and nothing has
been run on a Mac.** Expect the first build to need small fixes, and the
guest scripts to need adjusting as macOS 27 answers. That is what the first
hour is for.

## What each spike proves

| Spike | Question | Decides | Pass line |
|---|---|---|---|
| **S1** network without a card | In a guest with no network interface and rv's proxy on loopback, which tools get out: curl, git, Apple's URL loading, `swift package resolve`, Xcode's package resolution? | Piece 0.12 and question Q6 | Every tool passes in the cheapest mode that works, and its request shows in the proxy log. m1 = proxy variables are enough. m2 = the agent must also set the system proxy. m3/m4 = also a pretend interface. Nothing = a real card only rv can see. |
| **S2** Xcode in the guest | Can the host's Xcode and iOS Simulator runtime be copied in with no download and no click, and do `swift build`, `swift test` and `xcodebuild test` on a Simulator pass from an agent's session? | Piece 0.8, Q1 (project on the guest disk or shared), Q7, whether the image needs auto-login, whether Seatbelt can stay | All three pass with the project on the guest's disk. Recorded: copy and first-launch minutes, GB used, build seconds on guest disk against shared folder, with and without Seatbelt, with and without a logged-in user. |
| **S3** save, restore, snapshot cost | Does Apple let rv save this guest? What does one snapshot cost with a build and a Simulator running? Does a restored guest still work? | Pieces 0.7, 1.2, 1.3, Q5, gates G1 and G2 | Save and restore work with one device set. Restore to a usable agent under 6 s. Median snapshot under 5 s and under 6 GB. One state restores twice. 1 GB of output arrives intact. |
| **S4** a session that can open apps | Can a command started the way rv starts it today (root agent, through the guest's sshd) open apps, boot a Simulator, see the screen, use the keychain? Or must it start inside the logged-in session? | Whether protocol v2 (pieces 0.3, 0.4) keeps the sshd route or adds a second agent in the user's session | The table shows which of three session kinds passes each probe. |

Also folded in from the Tart review (ideas only, no code): today's USB
keyboard, USB pointer and entropy device are tested against the Mac keyboard
and trackpad set (S3 A and B); a second agent in the logged-in session (S4);
1 GB of output over the guest connection (S3 C); Xcode from a read-only
volume (first probe of S2).

## What this needs

- **Apple silicon Mac on macOS 27**, with **Xcode 27** selected (the macOS 27
  SDK is what makes unattended guest setup possible) and an **iOS Simulator
  runtime** installed in it.
- **About 110 GB free on one APFS volume** (90 GB at the least). An external
  APFS SSD is fine and is the simplest answer on a nearly full Mac.
  Budget: restore image 20 GB (deleted after setup), base image 30 GB, the
  lasting VM with Xcode and a runtime 40 GB, snapshots 30 GB at the peak
  (pruned between runs).
- **16 GB of memory or more.** The guest takes 4 CPUs and 8 GB while a spike
  runs. The 12 GB run in S3 is skipped below 24 GB.
- No other macOS virtual machine running (Apple allows two per Mac).
- The Mac awake and on power. Each long step wraps itself in, or should be
  run under, `caffeinate`.
- Download: about 20 GB once, for Apple's restore image, unless you pass a
  local `.ipsw`.

## What it touches on the Mac

Only two places: this checkout (`Packages/rv-microvm/.build`) and
`$SPIKE_ROOT`. It does not touch the installed rv, `~/.config/rv`, the real
`~/.config/rv/macvm` images, or any project. The guest has no network card
except in two named runs (image setup, and the S1 control run) and holds no
real secret. Deleting `$SPIKE_ROOT` removes everything.

The spike image is deliberately weaker than an rv image: its user logs in
automatically, has passwordless sudo, and its random password is kept in
`$SPIKE_ROOT/spike/password`. The guest agent on this branch allows many
sessions per boot, does not kill the user's processes when a session ends,
and can run a command with no Seatbelt. None of that goes near the product.

## The run, step by step

```sh
git fetch origin claude/project-thread-dauz0l
git worktree add ~/CodingProjects/.rv-wave1/macbox-spikes FETCH_HEAD   # or any fresh checkout
cd ~/CodingProjects/.rv-wave1/macbox-spikes
export SPIKE_ROOT=/Volumes/YourSSD/rv-macbox-spike     # any folder on the chosen volume, no spaces
K=Scripts/spikes/macbox
```

| # | Command | Time | Who | What happens |
|---|---|---|---|---|
| 0 | `$K/00-preflight.sh` | 1 min | anyone | Read only. Checks macOS, SDK, memory, disk, Xcode, the Simulator runtime. |
| 1 | `$K/01-build.sh` | 5 to 10 min | Claude | Builds `rv-macvm` and `rv-macvm-agent` from this branch into `$SPIKE_ROOT/bin`, signed ad hoc. First real compile: fix what it reports. |
| 2 | `$K/02-prepare.sh` | 45 to 75 min | **Chris, in Terminal** | Downloads the restore image, installs macOS unattended, creates the guest user, installs the agent. May show one "local network" prompt: allow it. |
| 3 | `$K/s2a-xcode.sh` | 30 to 45 min | Claude | S2 part 1. Xcode and the runtime go in. Saves the checkpoint `xcode`. |
| 4 | `$K/s1-network.sh` | 30 to 45 min | Claude | S1. Five modes, one credential run, one control run with a card. |
| 5 | `$K/s2b-build-test.sh` | 30 min | Claude | S2 part 2, and the no-login half of S4. |
| 6 | `$K/s4-apps.sh` | 20 min | Claude | S4. |
| 7 | `$K/s3-save-restore.sh` | 60 to 90 min | Claude | S3, A to E. |

Saturday: steps 0 to 4. Sunday: steps 5 to 7, reruns, the write-up. About six
hours of machine time in all, most of it unattended.

Every run writes `$SPIKE_ROOT/results/<run>.log`. Result lines start with
`@@`; `results/summary.txt` collects them. A probe is one line:

```
@@ row spike=S1 label=m1-env name=swift-package-resolve result=PASS detail="12s ..."
@@ save name=c3 memory_mib=8192 pause_seconds=0.21 save_seconds=3.90 clone_seconds=0.02 ... state_bytes=...
```

## Reading the results into the plan

- **S1.** Find the lowest mode where every row passes *and* the proxy log
  shows the request. `urlsession-explicit-proxy` passing while
  `urlsession-default` fails means Apple's stack works through a proxy but
  does not find it. `network-path` shows whether Apple's stack thinks it is
  offline. The m5 rows show which tools send a proxy password; the ones that
  do not need the shim. If the pretend interface is needed and DNS is the
  blocker (it points at nothing), the next thing to try is a tiny resolver
  on guest loopback.
- **S2.** `xcode-from-readonly-share` answers "Xcode on a read-only volume".
  Compare `xcodebuild-test-simulator` seconds between `guestdisk` and
  `share` (Q1), `noseatbelt` and `seatbelt` (choice 2), `login` and
  `nologin` (auto-login in the image).
- **S3.** `validate` lines say which device sets Apple accepts. From the
  `save` lines take the median `total_seconds` and `state_bytes` at each
  memory size. From the `restore` runs take `agent-ready seconds`. In the
  status rows after a restore: `ticker-alive` and `build-loop-alive` (does
  running work survive), `clock skew`, `share-read`, `share-write`,
  `relay-through-proxy`. `vm-main/bg-1.log` has one timestamp a second from a
  session held open across five saves: gaps are pause time, an early end
  means a pause breaks the connection. `exechash` must show 1073741824 bytes
  and the hash printed just above it.
- **S4.** Read the table by column: `login-sshd`, `login-sshd-seatbelt`,
  `login-guiagent`, `nologin-sshd`. If only `login-guiagent` opens apps, the
  plan gains a second agent and the image needs auto-login.

Write the numbers into the plan page's spike section and mark G0 passed or
failed per spike. Fallbacks are already on the page: no usable save means
warm start keeps the VM paused in memory and rewind ships disk-only.

## Driving the VM by hand

`rv-macvm spike` reads commands from stdin, so a terminal works too:

```sh
. $K/env.sh && . $K/lib.sh && sync_guest
$SPIKE_ROOT/bin/rv-macvm spike --root $SPIKE_ROOT --workspace $SPIKE_ROOT/ws --relay-port 18080
```

| Command | Effect |
|---|---|
| `exec CMD` | Run `zsh -c CMD` in the guest as user `rv`, print its output, then `@@ exec status= seconds= bytes=` |
| `exechash CMD` | The same, but print only the byte count and SHA-256 of the output |
| `bg CMD` | Run in a session of its own; output goes to `spike/vm-main/bg-N.log` |
| `save NAME` | Pause, save memory, clone disk, resume. Snapshot in `spike/snap-main/NAME` |
| `suspend NAME` | Pause, save, clone, stop, exit. Start again with `--restore-from NAME` |
| `pause`, `resume`, `sleep N`, `wait-agent N`, `note TEXT` | As named |
| `profile none` / `profile rv` | No Seatbelt, or rv's guest profile, for the next sessions |
| `agent root` / `agent gui` | The root daemon (through sshd) or the agent in the logged-in session |
| `relays on` / `relays off` | Whether sessions expose the `--relay-port` ports on guest loopback |
| `env NAME=VALUE`, `unenv NAME`, `cwd PATH` | For the next sessions. `{now}` in a command is the host's clock |
| `shutdown` | Clean guest shutdown (also at end of input). Keeps every write |
| `stop` | Hard stop. Use only when the disk will be replaced |

Flags: `--memory-mib`, `--cpus`, `--nat`, `--usb-input`, `--entropy`,
`--share TAG=/path[:ro]`, `--disk /image[:ro]`, `--fresh`, `--restore-from`,
`--validate-only`, `--exec-timeout`. In the guest, `$RVSPIKE` is the shared
folder and `guest/lib.sh` has `asroot`, `check`, `timed`, `mount_share`.

A fixed guest agent goes in without rebuilding the image: copy the new
`rv-macvm-agent` to `$SPIKE_ROOT/ws/bin-agent/` and run
`exec /bin/sh $RVSPIKE/guest/update-agent.sh`.

## When something does not work

- **Build errors in `Spike.swift` or `MacVMMachine.swift`.** Expected: fix
  and rerun step 1. The Virtualization calls used are `pause`, `resume`,
  `saveMachineStateTo(url:)`, `restoreMachineStateFrom(url:)`,
  `validateSaveRestoreSupport()`, `VZMacKeyboardConfiguration`,
  `VZMacTrackpadConfiguration`.
- **`prepare` stops at SSH.** The setup boot is the only one with a network
  card; the host reaches the guest over the Mac's shared network. Allow the
  local network prompt and run it again (it resumes the download).
- **`agent-ready failed`.** The guest did not boot to the agent within
  180 s. Boot once with `--nat` and look at `/var/log/rv-macvm-agent.log`
  through a session, or start again with `--fresh`.
- **`sudo` asks for a password.** `asroot` falls back to the kept password.
  If both fail, the image was prepared without `RV_SPIKE=1`: rerun step 2.
- **Auto-login did not take at setup.** `exec /bin/sh $RVSPIKE/guest/autologin.sh on`, then `shutdown` and boot again.
- **A save is refused.** That is a result. Record the reason, try the other
  device set (`--usb-input`, `--entropy`), and try without extra shares.
- **Disk fills.** `rm -rf $SPIKE_ROOT/spike/snap-main` between runs; the
  checkpoint `xcode` restores the lasting VM (`checkpoint load xcode`).

## Cleaning up

`rm -rf "$SPIKE_ROOT"` and `git worktree remove ~/CodingProjects/.rv-wave1/macbox-spikes`.
Keep `$SPIKE_ROOT/results` first: it is the evidence for G0.
