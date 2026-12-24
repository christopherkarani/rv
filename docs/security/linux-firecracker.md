# The Linux box under Firecracker

On a Linux machine with KVM, a box is a Firecracker micro-VM. This page says
how one boots and what has been proved. **No rv command starts one yet**:
`rv box` on Linux still refuses, and nothing here changes that.

## How a box boots

`FirecrackerMachine` (RVIsolation) writes the configuration file Firecracker
reads with `--no-api --config-file`. It has no network card and no API
socket. The only way in or out of the VM is vsock.

| Part | What it is |
|---|---|
| Firecracker 1.16.1 | the upstream release, pinned by SHA-256 |
| Guest kernel 6.18.35 | the one the Mac's box uses, from Kata Containers 3.32.0, pinned by SHA-256 |
| Initramfs | one static program, `rv-guest-init` (`Sources/rv-guest-init`) |
| Root disk | the pinned `rv-agent` image as one read-only EROFS file |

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
image, no network, and clean disks after the VM ends. A second boot with a
network card must be refused.

Not proved:

- **arm64.** The parts are pinned, and the kernel and init boot under QEMU,
  but hosted arm64 runners have no KVM. Nothing has run under Firecracker on
  arm64.
- **Limits on Firecracker itself.** It runs here as an ordinary process of
  the user. Until rv confines it, a guest that breaks out of Firecracker is
  that user.
