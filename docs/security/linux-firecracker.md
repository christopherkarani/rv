# The Linux box under Firecracker

On a Linux machine with KVM, a box is a Firecracker micro-VM. This page says
how one boots and what has been proved. `rv-microvm`, the program rv will call,
starts one. **No released rv does yet**: `rv box` on Linux still refuses. See
[the switch](#the-switch). A machine without KVM is offered
[a lighter box](linux-lighter-box.md).

## How a box boots

`FirecrackerMachine` (RVFirecracker) writes the configuration file Firecracker
reads with `--no-api --config-file`. It has no network card and no API
socket. The only way in or out of the VM is vsock.

| Part | What it is |
|---|---|
| Firecracker 1.16.1 | the upstream release, pinned by SHA-256 |
| Guest kernel 6.18.35 | the one the Mac's box uses, from Kata Containers 3.32.0, pinned by SHA-256 |
| Initramfs | two static programs: `rv-guest-init`, and `rv-guest-relay`, which it puts at `/.rv/rv-guest-relay` for root to change and everyone to run |
| Root disk | the pinned `rv-agent` image as one read-only EROFS file |
| `/.rv/rv-review` | with `rv review on`, the script that reviews the agent's code, copied in before each agent starts for root to change and everyone to run |

Firecracker's own tests cover guest kernels 5.10 and 6.1. rv uses 6.18 so
that one agent image has one kernel on both systems.

`rv-guest-init` is the VM's first process. It refuses to go on when it sees
any network interface but loopback, then puts a blank scratch disk over the
root image, so what a box changes in the image is gone when the VM ends. After
that it runs the commands the host sends over vsock. The wire is described at
the top of its source.

| Device | Holds | Writable | Kept |
|---|---|---|---|
| `vda` | the agent image | no | shared by every box |
| `vdb` | the project's copy | yes | yes |
| `vdc` | the home folder | yes | yes |
| `vdd` | build folders | yes | yes |
| `vde` | scratch | yes | one boot |
| `vdf` | the agent's sign-in | yes | yes |
| `vdg` on | add-ons, such as Swift | no | shared by every box |

## How a project gets in, and what is kept

`rv-microvm run --box-id` boots a project's box, or joins the one that runs.
One holder process owns the VM, the same code as on the Mac (`RVBoxHost`).

Firecracker shares no folders, so files are copied:

- **The project.** rv keeps a private copy with secrets masked and names it
  with `--source`. `TreeArchive` sends it as one tar stream over vsock into a
  folder only root can enter. Then `rv-box-init`, the image's own setup
  program, copies it in on a first start and merges your later changes after
  that, as on the Mac. Links arrive as links and none is followed. Sockets,
  pipes, devices and build folders stay behind. A file that changes while it
  is read, or a folder that cannot be read whole, stops the start.
- **Home files** for one agent arrive the same way, readable in the box and
  removed once they are in the agent's home.
- **What the agent changed** leaves as a tar archive that rv reads. The
  project's folder on the host is never written from here.

Three disks are kept per project under `~/.config/rv/microvm/projects/<id>`:
the project, the home and build folders. They are sparse files only the user
can read. The box formats them, and rv never mounts or parses one on the
host. A flush in the box reaches the host's disk (`cache_type` `Writeback`).

Two VMs on one disk would destroy it. A lock on `disks.lock` is handed to
Firecracker's own process, so it lasts as long as anything can still write,
even when rv's holder was killed.

A box that is asked to end stops its programs, writes its disks out and
restarts the VM, which ends Firecracker. After 20 seconds rv kills it.

## How a box reaches rv's services, and rv the box

The same relays as on a Mac (`BoxRelays`), one unix socket each in a folder
only the user can enter: rv's proxy, gateway and MCP bridge, spare lanes for
agents that join, and gh's way to GitHub's API. They decide what a connection
may reach. Between a socket and the box is vsock (`VsockDoors`):

| Vsock port | Direction | Leads to |
|---|---|---|
| 1 to 65535 | from the box | rv's service with that number, when this run relays it |
| 65537 | from the box | gh's relay, when this run has a gateway |
| 65792 to 65800 | from the box | the lanes of joining agents |
| 65536 | into the box | the ports a box opened, for `BoxPortForwarder` |
| 131072 + a port | into the box | that published port |

A connection to any other port of the host is refused, because no socket has
its name. In the box `rv-guest-relay` runs as root and gives each service its
usual address on loopback. It answers the host and nobody else in the VM.

Firecracker cannot say over vsock that one side stopped sending, and it drops
what the host has not read two seconds after the guest closes. So relayed
bytes travel in frames, an empty one marks an end, and the host closes first
(`RelayFrames`, and the top of `rv_guest_relay.c`). A connection that breaks
off without the mark is closed on both sides.

Where this machine's one way out is another proxy (`HTTPS_PROXY`), rv's proxy
asks that one ([runtime-boundary.md](runtime-boundary.md), "Outer proxy").
Programs in the VM trust the certificates of rv's image, not of this machine,
so a proxy that opens TLS itself is refused by them.

A port that a program in the box opens stays in the box until you say yes; see
"A box's dev server in your browser".

## Rest, stepping away, undo and crashes

These are the Mac's own code in `RVBoxHost`; only the machine under it differs.

- **Rest.** A box nobody typed in for five minutes, and that uses under three
  percent of a processor, is stopped with `SIGSTOP`: no processor time, its
  memory kept. The first key wakes it with `SIGCONT`, and rv then sets its
  clock from the host's.
- **Stepping away.** Ctrl-] then d leaves an agent running, and the next run in
  that project comes back to it.
- **Undo.** The box keeps a snapshot before each turn of the agent, inside the
  VM. `rv-microvm turn` lists them and takes the last one back.
- **A crash.** When the VM dies, every terminal in it ends with a failure.
  When the holder is killed, the VM goes with it. Either way the disks keep
  what was written, and the next start repairs their journals in the VM and
  brings home what the crash left behind.

## Claude's sign-in

Claude Code signs itself in inside the box and keeps its login in one folder
of this host, `~/.config/rv/microvm/claude-login`, which every project's box
has at `/rv/claude-login`. One sign-in serves them all, as on a Mac. rv
shares the folder. It never opens the login, and never copies one from box to
box.

A Mac shares the folder with virtiofs. Firecracker has no such device, so rv
serves it itself, over vsock:

- The guest's kernel mounts it as FUSE. `rv-guest-relay --share` hands the
  kernel's messages to the host as they are, and the answers back.
- `FolderShare` answers them from the folder: `FuseWire` reads and writes the
  messages, `SharedFolder` does the file work. Nothing is cached on either
  side, so a login that one box renewed or rv removed is so for all of them
  at the next look.

The guest may be hostile, root included. What it can do is what a box can do
to that folder on a Mac: read, replace or delete the login that is there.
Beyond that:

- A name is one name. A slash, `..` or a zero byte is refused, every call on
  the host is relative to the open folder, and a link is never followed.
- The host makes files and empty folders for it, all of them the user's alone
  (0600 and 0700). Links, devices and pipes are refused, and those that are
  there already are not shown.
- One box makes at most 64 entries of at most 1 MiB, has 64 files open and 256
  known, one connection, and one message of at most 16,464 bytes at a time.
  A message that is not FUSE ends the share.
- rv serves only a folder that is this user's, closed to everyone else and no
  link. In the guest it is mounted `nosuid,nodev,noexec`.

`FolderShareTests` and the fuzz harness in `Fuzz/FolderShare` hold rv to
this, and `Scripts/firecracker-box-proof.py` tries it from inside a box.

`rv auth claude logout` deletes the file (`BoxClaudeSignIn`, the one place on
the host that touches a login), for running boxes too. A Claude that is
running keeps what it has already read until it ends.

## Limits on Firecracker itself

Firecracker runs as the user, without root and without its jailer. A guest
that broke out of the VM would be that user, so rv puts the process in a cage
of its own first. `FirecrackerLimits` writes the request and
`rv-isolation-exec --confine --vsock` applies it. The cage needs Landlock ABI
4 (Linux 6.7). Below it nothing starts.

| Firecracker may | How the rest is refused |
|---|---|
| read its binary, its configuration, the kernel, the initramfs, the image and add-ons | Landlock: no other file or folder |
| write this box's own disks | Landlock |
| use `/dev/kvm` | Landlock; from ABI 5 also `ioctl` on any other device |
| bind the VM's vsock socket | the connector binds that one path and refuses every other |
| connect to `<socket>_<port>` while rv listens there | the connector makes the connection itself, and only the port is taken from what was asked |
| start threads | the seccomp filter refuses `fork`, `vfork` and any `clone` that is not a thread |
| signal its own threads | Landlock from ABI 6, the connector below it |

It gets no internet, netlink, vsock or datagram socket, no io_uring, no
descriptor of rv's, no environment and no core dump. It ends when the rv
process that started it does. Firecracker's own seccomp filters stay on top.

The connector is the helper process itself, Firecracker's parent. It works
the same on every kernel from ABI 4. Landlock alone would confine Unix sockets
only from ABI 9, and until then an escaped Firecracker could have reached the
user's container daemon or SSH agent.

What the cage does not cover:

- the kernel. A guest that takes over the host kernel through KVM is outside
  every limit here;
- the machine's resources. Nothing caps the VM's CPU or disk use beyond its
  own size;
- a host where the helper may not copy a child's sockets
  (`kernel.yama.ptrace_scope` 2 or 3, or a container without
  `CAP_SYS_PTRACE`). The box does not start there, and says why.

`Sources/rv-c/tests/vmm_cage_test.sh` runs the full list with a probe in
Firecracker's place. `Scripts/linux-kernel-e2e.sh` runs a shorter one on each
pinned kernel.

## Where the files come from

`rv-microvm prepare` gets three files into `~/.config/rv/microvm/images`, each
named by its SHA-256. It is the only part that uses the network.

| File | From | Checked |
|---|---|---|
| Firecracker | its own release, pinned in `FirecrackerPins` | hashed at download and before every boot |
| guest kernel | an rv release, the pin from `FirecrackerPins` | the same |
| agent image (and add-ons) | an rv release, pinned in `agent-image.json` | hashed at download; before a boot its inode, size and times must be what they were then |

rv never runs a `firecracker` from `PATH`. The VM's startup program is not
downloaded: it is installed beside `rv-microvm`. A Linux release carries both,
as `rv-microvm-<target>` and `rv-guest-init-<target>.cpio`
(`Scripts/release.sh`). The release workflow checks that they are for the
right processor, that the startup programs need no libraries, and that
`rv-microvm` runs on the oldest glibc rv supports.

The `agent-image` workflow makes the kernel and image files with
`Packages/rv-microvm/image/build-linux.sh`, from the image digest already
pinned, and publishes them as the GitHub release `agent-image-<version>`. It
is started by hand and never replaces a release. The agent image is pinned
since `2026.12.2`; the Swift add-on is not published for Linux yet. Until one
is pinned, an image built here can be installed with `rv-microvm prepare
--image <reference> --load <folder>`. Once it is pinned, `--load` takes only
the same bytes, and `build-linux.sh --published` fetches those. CI starts its
boxes from them. A new image version starts without a pin: take the old
`linux` files out of `agent-image.json` with it.

## `rv workspace` on Linux

`rv workspace` works on Linux with [the switch](#the-switch) on, and it is
what `rv box` and the agents are built on. What differs from the Mac:

- **Every command runs in the project's box**, from rv's own image. There is
  no cage, no image of your own and no macOS guest, so `--microvm` takes only
  rv's image and `--macvm` is refused. A command that is no agent has the seat
  `shell`: the same VM, without an agent's settings or login.
- **Commands share the VM.** It ends with the last one, and the next command
  waits for that and starts it again. In a git project, a command that starts
  beside another works in a git worktree of its own, and its work comes back to
  your repository as the branch `rv/shell-<n>`, with a last commit for what it
  had not committed.
- **The project stays in use.** Nothing is mounted over it. What a command
  changed arrives when the workspace closes, deletions too.
- **A close that can't land keeps the work.** When you and the box changed the
  same file, nothing is written, the box's files stay in
  `~/.config/rv/boxes/<id>/kept-<token>`, and rv prints that path. The host
  ends either way, so the project can be opened again at once. `rv workspace
  leftovers` lists every such folder with its project.
- **A close waits for the VM.** What a command wrote is in the VM until it
  ends. A close ends whatever still runs there as a closed terminal would,
  takes its work into the copy, and lands that once the VM is off. The next
  box is a new copy of the project, so it opens only without the last one's
  VM: rv ends one that outlived its host, puts its work into the copy that is
  kept, and refuses to open after 20 seconds with it still there. Either way
  the next VM starts from the project for every name, whatever was kept.
- **What the host has to say reaches you.** A host has no terminal. While it
  opens a project, the `rv` that started it reads its stderr through a pipe and
  shows the lines that are meant for a person: a key rv masked, a file it left
  out, work it kept from a box that died. Once the project is open the host
  writes to nobody.
- **`rv workspace run --timeout` is refused** until a box has a time limit.

`rv workspace upload`, `download` and the `rv workspace` screen are still
refused on Linux. `rv box` needs none of them.

## Opening a box with `rv box`

With [the switch](#the-switch) on, `rv box` opens a box in the project's
nearest folder with a `.git`, as on the Mac. It differs in these points:

- **The wall is the VM.** `rv box`, `rv box -- <command>` and
  `rv box --linux` are the same box. `--mac` and `rv box setup mac` are
  refused, because a Mac box needs a Mac.
- **`rv box` alone is `bash` in the VM.** The Mac opens the `rv workspace`
  screen there, which Linux does not have.
- **Without the VM nothing starts by itself.** rv never falls back to a weaker
  wall, whatever the reason. Before it downloads or copies anything it asks
  `LinuxWallChoice` whether this machine can run the VM, and looks at the
  memory and the disk. If not, it says why and the one step that would change
  it (`LinuxBoxBlock`): turn on virtualization, join the `kvm` group, reinstall
  rv, use a machine with more memory, free some space. Then it offers
  [the lighter box](linux-lighter-box.md), which starts only after a yes, each
  time. `--lighter` asks for it by name.
- **What runs in the VM comes from rv's image.** A bare name is looked up
  there, never on your own `PATH`.
- **Keys come from a profile that holds only secrets.** One that also shares
  files of this machine is refused when you name it and passed over when you
  don't, as for every VM box.

The work comes home when the last command in the box ends. Ctrl-C while a box
starts stops the start, closes the box if this start opened it, and leaves the
project as it was. rv notices that only once the VM is up.

## Opening an agent

`rv claude`, `rv codex`, `rv agy`, `rv opencode` and `rv pi` open the agent
that rv's image holds, in the same box and by the same rules. They differ
from a Mac in these points:

- **`rv opencode` is a box command here.** On a Mac it starts your own OpenCode
  in the cage unless you ask for a box. Linux has no such cage, so
  `--executable` and `--workspace` are refused.
- **The files rv lays out for an agent stay for as long as it runs.** Most are
  copied into the box's home at the start. Claude Code reads its list of MCP
  servers where rv put it, in `/run/rv/home-stage/<run>`, which is mounted
  read-only. A Mac serves the folder from its own disk. Here it is copied into
  the VM, and goes when the agent ends.
- **MCP servers of this computer.** One that only this computer can run, from
  your home or a package folder such as `/home/linuxbrew`, never runs in the
  box (`HostOnlyPlaces`). rv can run it here and hand the box a stand-in, once
  the approvals custodian is installed. Without it rv says once that the server
  is off in boxes and that `sudo rv mcp custodian install` lets boxes reach it.
- **rv asks in the terminal.** Where a Mac shows a sheet, rv asks for your
  login password, which `rvd` checks. A wrong one is no answer: rv asks again
  at the next start.
- **Keys come from the Secret Service**, through `secret-tool`. The box gets
  stand-ins, and rv's gateway puts the key in on its way out.

## When a box asks you

Some requests leave a box only after your yes: a push to a protected branch,
publishing a package, a change at AWS, a large upload to a site rv hasn't
seen, and whatever an `approve` rule of yours holds. On a Mac rv's own window
asks. Here you answer at a terminal:

    rv box asks               what waits, and for which project
    rv box approve [<id>]     let exactly that request through, once
    rv box decline [<id>]     refuse it

The agent is told that its request waits and which command you run. It waits 20
seconds by itself. After that it has to send the same request again, within a
minute of your yes. An ask waits 15 minutes.

- **`rvd` holds the ask and checks the password.** `rv box approve` shows what
  rvd holds and sends your login password with the fingerprint of what you
  saw. rvd compares the fingerprint, checks the password as for `rv
  proposals`, writes the outcome to the audit trail and only then says yes. No
  record, no yes. A no needs the password too, so that no other program
  answers for you.
- **The yes is for one request.** It is bound to the method, site, path, body
  and headers (a push: to the branch and commits), to the agent that asked and
  to its box, and is spent by the first request that matches.
- **The box's host asks over `rvd`'s socket.** Each end reads from the kernel
  which file the other one runs, and goes on only with rv's own
  `rv-workspace-host` and `rvd` from the same install (`LinuxPeerIdentity`).
  rvd reads it again for every message, and asks the host whether the agent
  still runs before and after it decides. When the host ends, its asks do too.
- **Every failure is a no.** No `rvd`, one that is slow or was replaced by an
  update, a full list (16 for a box), an agent that ended: the request is
  refused, as every one of them was before.
- **This tells programs apart, not intentions.** Another program of yours can
  start rv itself, as anywhere on Linux. It can't answer without your password.
- **rv's guard refuses `rv box approve` and `rv box decline` to an agent** that
  runs on this computer.

After an `rvd` restart what waited is gone, and the box's next request asks the
new one. rvd takes each host once: when only their connection broke, that box
can't ask until rvd or the box starts again.

## Rewinding a running box

`rv undo` in the project of an open box takes back the agent's last turn, in
the box, and `rv term` shows the box's turns and changes and rewinds to any of
them. Both ask the box through `rv-microvm turn`, as on a Mac, and only for a
person at a terminal. The project does not change. `rv term` also starts an
agent again (`e`) and lands a run's files (`h`): it hands the terminal to
another `rv`, which stays in its process group. A program outside the group
would be stopped at its first question.

## A box's dev server in your browser

When something in the box starts to listen on a port, rv asks once per port
and project whether it may open on this computer. A yes opens the same port on
`127.0.0.1` and nowhere else, and is remembered, as on a Mac. These differ:

- **The question is in the terminal.** A Mac shows a dialog. Here the question
  takes the terminal of the agent you last typed to, on a screen of its own,
  and works over SSH. What the agent prints meanwhile comes after it.
- **Only `y` or `n` and then Enter answers.** You may be typing to the agent
  when the question appears, so keys from its first half second don't count,
  nor does the line they began. Esc and Ctrl-C put it off to the box's next
  start, as do two minutes without an answer.
- **It waits for someone to ask.** When nobody is at a terminal, for example
  because you stepped away, the question comes when you are back. A command
  whose input or output is not a terminal is never interrupted, so its ports
  stay in the box.
- **`rv` itself opens the page**, with `/usr/bin/xdg-open`, because it runs in
  your desktop session. Without `DISPLAY` or `WAYLAND_DISPLAY` it opens none,
  and you have the address from the question. Over SSH, forward the port:
  `ssh -L 3000:localhost:3000 host`.

`rv-microvm` tells `rv` which page to open with a mark in the terminal's
stream (`BoxPageMark`). It breaks any such mark that the box prints, so only a
yes opens a page. Other users of this computer can reach a port on `127.0.0.1`,
as with any dev server you start yourself.

## Ending a box on Linux

`rv box list`, `rv box done`, `rv box close`, `rv box tidy` and `rv undo` after
a box work on Linux with [the switch](#the-switch) on, and bare `rv` and `rv
status` name the open boxes. They find boxes in the home of your account, as
on the Mac, and not in `HOME`.

The project stays in use while a box is open, so ending one compares three
versions of each file: as the box started, as the box left it, and as it is in
your project now.

- **Changed only in the box:** it lands.
- **Changed in both:** with `rv box done` and `rv box close` yours stays, and the
  box's version is put beside it as `<name>.from-box`. (`rv workspace close`
  writes nothing at all.)
- **Commits land as commits.** `.git` is compared like every other folder. Git
  also changes files there when it only looks, so two kinds are judged by what
  they mean. An index counts as changed when what is staged in it changed
  (`GitIndex`), not when `git status` has noted new times. A note that git only
  keeps for itself, such as `COMMIT_EDITMSG`, a reflog or `FETCH_HEAD`
  (`GitNotes`), stays yours when both sides have a new one.
- **When both sides committed on one branch**, that branch is a file both
  changed: yours stays, and the box's commits are on `<branch>.from-box`.
- **A box whose host died** lands nothing, because nobody was there to say its
  work was finished. `rv box close` ends it and names the folder under
  `~/.config/rv/boxes` that keeps the work. `rv box tidy` and `rv uninstall`
  never delete such a folder.

`rv undo` puts back every file a landing changed, after it asks.

## What `rv doctor` says

With [the switch](#the-switch) on, `rv doctor` checks what a box needs and
what boxes have left, as on the Mac:

- **Whether a box can start here.** It names the first thing in the way (no
  KVM, a `/dev/kvm` you may not open, a kernel older than 6.7, a missing or
  unpaired `rv-microvm`) and the step that would change it. These are the
  checks `rv box` makes (`LinuxBoxBlock`), so the two never disagree. Where a
  [lighter box](linux-lighter-box.md) can start, it says that too.
- **Less than 10 GB of free disk**, and an agent image that is missing or
  older. A first box downloads its image by itself, so rv looks for the image
  only where a project has had a box.
- **A run that never finished.** On the Mac its changes wait in a disk image.
  Here only a finished run lands, so the fix is `rv box close <path>`, which
  ends it and says where its work is kept.
- **Kept copies**: folders under `~/.config/rv/boxes` with work that is not in
  the project. rv only names them, because nobody but you can say whether that
  work is still needed. `--json` has them as `leftovers.kept_copies`.
- **A box's VM or helper that nothing uses** is turned off after a yes. The
  Mac's keeper, which does that by itself, has no timer on Linux yet.

Without the switch it says that `rv box` isn't on Linux yet and what this
machine could run.

## Installing, updating and removing

`install.sh` takes the two files with the guard, checks both against the
release's SHA256SUMS and places them together or not at all: an older release
that has only one of them leaves the box out, and a file that is not the
released one stops the installation. An update that fails puts the old pair
back.

**An update waits for open boxes.** A box's host and `rv` check each other by
the installed file itself, so a host from before an update can no longer be
reached by the new `rv`, and its box could not land. While a host that belongs
to this installation is running, `install.sh` stops before it downloads or
replaces anything, names the project, and says `rv box close --all`. A repair
is not held up: it replaces nothing a box uses.

**`rv uninstall` lands boxes first.** Every project whose box is not closed is
settled the way `rv box close` does it. For one whose host has died, rv starts
a host, which recovers it and never lands the copy by itself. If a copy of the
work is kept, `rv uninstall --purge` leaves `~/.config/rv/boxes` in place and
prints each copy's path with its project (`ProjectCopiesLeft`). A folder rv
can't read counts as work.

## The switch

`LinuxBoxSupport` (RVDomain) lists the parts of `rv box` that work on Linux:
opening a workspace, the box itself, its agents, landing, terminals, dev
servers, and what rv does on a machine that can't run one. Every place that
refuses a part asks it. The list is empty, and a part joins it when its proof
runs in CI.

To work on them, build with the switch on:

    RV_LINUX_BOX=1 swift build

That opens all of them, in a debug build only. A release build ignores it, and
nothing opens a part once rv is built. `rv --version` ends in
`(rv-linux-box-switch build)` there, `Scripts/release.sh` refuses to run with
the variable set, and `Scripts/check-no-test-owner-presence.sh` refuses a
release that has that text in it.

## The root image and mkfs.erofs

`Scripts/build-erofs-utils.sh` builds a pinned mkfs.erofs 1.9.1. Ubuntu
24.04's 1.7.1 must not be used. From the agent image's tar archive it wrote
some small files that neither `fsck.erofs` nor the kernel could read back,
with every compression setting tried. The 1.9.1 image was compared with the
archive file by file: all 31,528 files matched.

## What is proved, and where

`Scripts/firecracker-e2e.sh` boots the box and checks it from the host.
`.github/workflows/firecracker-e2e.yml` runs it on a hosted x86-64 runner
(ledger row BOX-05). The checks are in `Scripts/firecracker-e2e/checks.py`:
commands and a terminal, exit statuses, the user, disk order, the read-only
image, no network, the one host port rv serves, and clean disks after the VM
ends. Firecracker runs under the limits above, and a probe under the same
limits must get at nothing outside the box. A second boot with a network card
must be refused; it runs without the limits, which would refuse the tap device
first.

`Scripts/firecracker-box-e2e.sh` starts boxes the way rv will, through
`rv-microvm`, from an empty home (ledger row BOX-06, the same workflow). The
checks are in `Scripts/firecracker-box-proof.py`: what arrives and with which
modes, a real terminal, two agents at once, later starts, the paths an agent
must not be able to change, the archive for rv, a changed kernel file, and
clean disks with no process or folder left behind. Stand-ins for rv's services
check the relays: megabytes both ways, forty requests at once, a joining
agent's lane, `gh` itself, ports into the box, and that nothing else of the
host answers. Two projects run beside each other and share nothing, a person
steps away and comes back, a turn is undone while the agent runs, the VM and
the holder are each killed, and a quiet box rests and wakes. A file in the
place of Claude's login is written in one project's box, read and changed in
another's at the same time, and gone for both once rv deletes it; a hostile
box gets no further than that folder. Nobody has signed in to Claude for real
in a box on Linux yet.

`LinuxBoxLaunchTests` takes a box from the launch of its agent to its work in
the project, with a script in the place of `rv-microvm`. `ProjectCopyReviewTests`
checks that what the review shows is what lands, over random edits on both
sides.

`Scripts/firecracker-workspace-e2e.sh` is the two together (ledger row BOX-07,
the same workflow): `rv`, its workspace host and `rv-microvm` from a
debug build with the switch on, used as a person uses them. The checks are in
`Scripts/firecracker-workspace-proof.py`: what a command prints and returns, a
terminal, that the project is untouched until the close and has every change
after it, a close while a command runs, a second command beside the first, a
close that is refused, and a host that is killed.

`Scripts/firecracker-commands-e2e.sh` runs the same and then ends boxes with
`rv box done`, `rv box close` and `rv undo` (ledger row BOX-08, the same
workflow). The checks are in `Scripts/firecracker-commands-proof.py`: files and
commits made in the box, on your side and on both, taking a landing back, a
box whose host died, and what `rv doctor` says with a box open, cut off and
closed. These commands work in the home of the account, so it
refuses to run from an account that has an rv.

It then goes on to `Scripts/firecracker-start-proof.py` (ledger row BOX-09),
which opens boxes with `rv box`: a command and a shell, a second terminal in
the same box, HTTPS through rv, Ctrl-C during a start, a file hard-linked to a
store outside the project, and what must be refused before anything starts.

`Scripts/firecracker-agents-proof.py` comes next (ledger row BOX-10). It
starts all five agents by rv's names and compares their versions with the
image's, opens Claude Code at a terminal and ends it with Ctrl-C, looks for a
stored key in the box and finds only its stand-in, and starts Claude with an
MCP server that only this computer can run. No agent is signed in, and none is
asked for work.

`Scripts/firecracker-turns-proof.py` (ledger row BOX-12) rewinds a running box
with `rv undo` and with `rv term`'s keys, reads its changes there, and reopens
a finished run's agent from it. A shell stands in for the agent and marks its
turns with the command an agent's hooks run.

`Scripts/firecracker-ports-proof.py` (ledger row BOX-13) starts a web server in
a box and answers the question about its port with a yes, a no and other
words. It reads a page from this computer, looks at the addresses the port
listens on, opens the next box to see the answer remembered, and prints rv's
own page mark from inside the box. A script takes the browser's place.

`Scripts/firecracker-asks-e2e.sh` comes last (ledger row BOX-15). A program in
a box sends a request that an `approve` rule holds. The check reads it with `rv
box asks`, answers with a wrong password, without a terminal and then properly,
and counts what reached the provider, which is a server on localhost: one
request for one yes, none after a no, none without `rvd`. Nobody can type a
login password there, so `rv` and `rvd` are
[test-owner-presence](test-owner-presence.md) builds.

Not proved:

- **An agent at work.** All five start and end in a real VM, but nobody has
  signed one in there or given it a task (ledger row BOX-11 for Claude).
- **An MCP server through rv's gateway.** That needs the approvals custodian.
  With a real VM, only what rv says and does without one is tried.
- **An agent's first start setting rv up.** The proof turns that off
  (`CI=1`), to leave the account it runs in alone.
- **The refusals of a machine that can't run the VM.** GitHub's runners can, so
  there only `LinuxBoxBlockTests` and `BoxHostTests` check them. The one for a
  machine without KVM was also seen from the real program.
- **arm64.** The parts are pinned, and the kernel and init boot under QEMU,
  but hosted arm64 runners have no KVM. Nothing has run under Firecracker on
  arm64.
- **An independent look at the limits, the relays, the sign-in and the line to
  `rvd`.** They were tested by the author, the limits with a probe that asks
  for what an escaped guest would. Nobody else has reviewed them yet.
