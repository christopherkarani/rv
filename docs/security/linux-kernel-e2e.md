# Linux kernel e2e

`Scripts/linux-kernel-e2e.sh` boots pinned Linux kernels under QEMU and runs
the real `rv-isolation-exec` trampoline on each one. CI runs it in
[`linux-kernel-e2e.yml`](../../.github/workflows/linux-kernel-e2e.yml). That
workflow is not a required check.

## What is kernel-dependent on Linux

Production Linux never runs a contained command. `prepareLandlock`
(`Sources/RVIsolation/LandlockApply.swift`) returns
`containedGuaranteesUnsupported` for every contained plan, and `spawn`
refuses any Landlock request before exec. Neither one asks the kernel
anything, so the host `swift test` run covers that refusal on any kernel.

What does depend on the kernel is `rv-isolation-exec`
(`Sources/rv-isolation-exec/main.c`), in two of its modes. The workspace
trampoline (`--workspace`, `Sources/RVIsolation/landlock_apply.c`) is
reachable only from tests: it closes inherited descriptors, sets
`NO_NEW_PRIVS`, requires Landlock ABI 3 or later, grants read and write
beneath the workspace, then execs. On any failure it exits 125 without exec.
ABI 1 and 2 are refused because they cannot handle `TRUNCATE`. The MCP
server cage (`--confine`: `landlock_confine.c`, `socket_filter.c`,
`proxy_connector.c`) is what `rv mcp serve` runs every local server in on
Linux 6.7 or later, what Firecracker runs in under a Linux box, and with
`--box` (`box_cage.c`) the wall of [the lighter box](linux-lighter-box.md); see
"MCP server confinement" and "Firecracker's confinement" below.

## Lanes

| Lane | Landlock | What the guest asserts |
| --- | --- | --- |
| 5.10 | none (ENOSYS) | valid argv exits 125, inner never runs, no write or truncate outside |
| 6.1 | ABI 2 | same refusal: no downgrade to a ruleset without TRUNCATE |
| 6.6 | ABI 3 (the floor) | enforcement (below); both confinements refuse |
| 6.8 | ABI 4 | enforcement; MCP and Firecracker confinement (below) |
| 6.12 | ABI 6 | enforcement; MCP and Firecracker confinement |
| 7.3 | ABI 11 | enforcement; MCP and Firecracker confinement |

Enforcement means that inside the workspace, write, read and mkdir succeed.
Outside it, write, read, readdir, mkdir and truncate fail with `EACCES`. A
workspace symlink pointing outside is denied, and so is a rename out of the
workspace. The inner sees `NO_NEW_PRIVS`. An fd opened outside before the
boundary is closed (`EBADF`). A missing inner exits 126.

Execing a binary outside the workspace also exits 126. Landlock needs
`READ_FILE` to exec a file, and the ruleset grants that only beneath the
workspace because there is no system read-only layer yet. So the guest runs
its probe from a copy inside the workspace. Once a read-only system layer
lands, the `exec-outside-workspace-denied` check is meant to flip.

The ABI 3+ lanes also check the argv lock (no arguments, a relative inner,
a missing `--`), a missing workspace and a non-canonical (symlinked)
workspace. Each must exit 125 and never exec. The 5.10 and 6.1 lanes skip
those cases: below ABI 3 the trampoline exits 125 for every argv, so they
could not tell the argv lock from the ABI refusal. Those lanes prove only the
refusal. The host script pins the exact number of checks each regime runs (8
below ABI 3, 24 at ABI 3, 117 from ABI 4), so a dropped case fails the lane.
The guest compares the live Landlock ABI with the lane's expected ABI, so a
kernel that boots with Landlock disabled fails its lane instead of quietly
testing the wrong regime. The kernel command line passes `lsm=landlock` so
the regime comes from the kernel version, not from the distro's LSM list.

## MCP server confinement

`rv-isolation-exec --confine` (the cage `rv mcp serve` puts each local MCP
server in; [mcp-linux-sandbox.md](mcp-linux-sandbox.md)) needs Landlock ABI
4. Below it (the 5.10, 6.1 and 6.6 lanes) a valid request exits 125 and the
inner never runs. From ABI 4 the guest checks, with listeners it holds
outside the cage:

- **Files and privileges.** A read and a write inside the granted paths
  succeed and outside them fail with `EACCES`; `NO_NEW_PRIVS` is set; a
  shared directory (`--temp`) is writable; a floor above the kernel's
  ABI, or below 4, exits 125 and runs nothing.
- **TCP.** A connection is refused without a port, made to the listed
  port on loopback, and refused on another port. With two ports listed
  (rv's proxy and its secrets gateway) both are reached; one port listed
  twice exits 125. The listed port also
  answers on a second address of the guest (`10.99.0.1`): reached outside
  the cage, refused inside it with the port listed and without. The
  inner's exit status comes back through the connector.
- **The routes Landlock's TCP rules miss.** An MPTCP `connect`, TCP fast
  open, MPTCP fast open, `listen` on a socket never bound, a UDP
  datagram and `io_uring_setup`: each succeeds outside the cage and is
  refused inside it (`EACCES`; `ENOSYS` for io_uring), with a port listed
  and without. The guest prints the three results per route
  (`INFO route`). A 32-bit system call (`int 0x80`) works outside the
  cage and kills the program inside it; one by the x32 table answers
  `ENOSYS`.
- **Unix sockets.** Another program's pathname socket, outside the write
  roots or in a shared one, is never reached. An abstract one is refused
  (`EACCES` at `socket` below ABI 9, `EPERM` from Landlock from it on). A
  datagram `socketpair` sent to another program's socket works outside
  the cage and is refused inside it. A socket in the inner's own write
  root, one in a write root nested in a shared directory, and one the
  inner makes itself are reached from ABI 9 and refused below it; a
  stream `socketpair` works on every lane. In the agent cage
  (`agent-*`) the inner's own sockets are reached on every lane and an
  abstract one from ABI 6; another program's abstract socket is refused
  (`EACCES`), and a thread flipping the address between an abstract name
  and another program's socket path never reaches that socket.
- **What only Landlock mediates** follows the lane's ABI: `ioctl` on a
  device the inner opens (`EACCES` from ABI 5) and a signal to PID 1
  (`EPERM` from ABI 6). So 6.8 shows both open, 6.12 and 7.3 neither.
- **The agent cage's options** (`agent-*`, the Linux box without KVM):
  `--device` carries `ioctl` on what it names on every lane; with
  `--listen loopback` the inner listens on `0.0.0.0:0`, finds itself on
  loopback and reaches its own listener, reaches the proxy port and not
  another loopback port (`ECONNREFUSED`), and reaches its own Unix
  sockets (in a write root and in a shared one) but not another
  program's, and cannot signal PID 1 (`EPERM` from the connector below
  ABI 6, from Landlock from it), by `kill` or by `fcntl(F_SETOWN)`, on
  every lane from ABI 4. `--listen` without a port exits 125. With `--box`
  it makes no namespace, opens no shared memory of another program, and
  changes the mode of its own files alone. The same cases run natively against the runner's own kernel in
  `Sources/rv-c/tests/agent_cage_test.sh`.

## Firecracker's confinement

`rv-isolation-exec --confine --vsock` is what Firecracker runs in under a
Linux box ([linux-firecracker.md](linux-firecracker.md)). The guest runs
`Sources/rv-c/tests/vmm_cage_probe.c` in Firecracker's place. Below ABI 4 the
request exits 125. From ABI 4 every lane must give the same answers (`vmm-*`):
it writes its own disk and nothing else, binds its own socket and no other,
reaches rv's relay and no other program's socket, makes no internet, vsock or
datagram socket, signals only itself, and starts threads but no process.
`Sources/rv-c/tests/vmm_cage_test.sh` holds the longer list, on the runner's
own kernel.

## Image route

Each guest is a pinned kernel plus a tiny initramfs. The initramfs holds
three static binaries built from the checkout: the trampoline,
`Scripts/linux-kernel-e2e/guest-init.c` running as PID 1, and Firecracker's
stand-in. There is no distro
userland. A cloud image would tie the userland's glibc to the kernel age (a
5.10-era image cannot run binaries built on 24.04) and would add a rootfs
download plus cloud-init boot time. The binaries are static because a
Landlocked inner cannot read shared libraries outside the workspace.

The kernels are Ubuntu mainline builds (upstream source with Ubuntu's generic
config). [`kernels.tsv`](../../Scripts/linux-kernel-e2e/kernels.tsv) pins
each `.deb` by SHA-256, cross-checked against the build's `CHECKSUMS` when it
was pinned. The script checks the hash on every run, cached or not.

## Running locally

On an x86_64 Linux host with `qemu-system-x86_64`, `cc` with static glibc
(`libc6-dev`), `cpio`, `binutils` and `curl` installed:

```sh
Scripts/linux-kernel-e2e.sh all        # or: 5.10 6.1 6.6 6.8 6.12 7.3
Scripts/linux-kernel-e2e.sh --accel tcg 6.12
```

The script uses KVM when `/dev/kvm` is readable and writable, and falls back
to TCG otherwise. Downloads are cached under `~/.cache/rv-kernel-e2e`. On
macOS, or on a non-x86_64 host, the script exits 2 with "Linux host
required" or "x86_64 host required".

To add a lane, append a row to `kernels.tsv` and to the workflow matrix.
