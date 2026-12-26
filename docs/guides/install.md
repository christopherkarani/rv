# Install and first run

This guide puts rv on one machine, wires it into the agents already there,
and shows how to try it without stops (`rv observe`). It ends with how to
remove rv again.

How this was checked: every command and flag below was run with `--help`
on a Linux build of this branch, and the Linux outputs shown were captured
from that build, except the outputs of `rv test` and of the refusal with
`rvd` down, and the `rv observe` and `rv pause` text, which were copied
from the source. The installer was read, not run against a release (see
"Release status"). macOS-only parts (Keychain, RVApprovals.app, Touch ID,
the judge weights) were taken from the source and have not been run.

## Release status: read this first

- The newest published release is **v0.3.3** (December 2026). Its
  macOS binaries carry rv's Developer ID signature and are notarized, and
  its `SHA256SUMS` is signed with rv's release key (`SHA256SUMS.sig`).
- The guides describe the code on the release branch, which may be ahead
  of v0.3.3. `curl … | sh` installs the newest published release.
- `install.sh` checks every download against the release's `SHA256SUMS`,
  and `SHA256SUMS` itself against rv's pinned release key. A release
  without `SHA256SUMS.sig` is refused unless you set
  `RV_INSTALL_ALLOW_UNSIGNED=1`.

  [SECURITY.md](../../SECURITY.md#release-integrity) shows how to check a
  release by hand.

## Requirements

| | macOS | Linux |
| --- | --- | --- |
| OS | macOS 15 or later | x86_64 or aarch64 with **glibc 2.35 or later** (Ubuntu 22.04+, Debian 12+, Fedora 36+, RHEL/Rocky/Alma 10+). musl (Alpine) is refused. |
| Hardware | Apple Silicon (arm64) only | x86_64 or aarch64 |
| Runtime directory | none | `rvd` keeps its socket in `$XDG_RUNTIME_DIR`, or `/run/user/<uid>` when that is unset. A login manager (logind) makes `/run/user/<uid>`. On a host with none (containers, WSL without systemd, `su`/`sudo -u` logins) it must exist, owned by you, mode 0700, or `XDG_RUNTIME_DIR` must name such a directory, for `rvd` and for your agents. Only root can create it: `sudo install -d -m 0755 /run/user && sudo install -d -m 0700 -o $(id -u) /run/user/$(id -u)`. `/run` is usually a tmpfs, so make it again after a reboot or container restart. |
| Libraries | none extra | libcurl and libsqlite3 (the installer names the package for your distribution) |
| Storing secret values | the login Keychain | `secret-tool` (package `libsecret-tools`), a D-Bus session bus and an unlocked keyring (GNOME Keyring, KWallet, KeePassXC) |
| `rv run` | as shipped | kernel 5.9 or later, and `rv-isolation-exec` beside `rv` (the installer puts it there) |
| Caged MCP servers (`sandbox`) | Seatbelt, as shipped | **kernel 6.7 or later with Landlock** (ABI 4) and seccomp filters; tested on x86-64 only |
| MCP trust and approvals | RVApprovals.app, installed by the installer | systemd, PAM, and `sudo rv mcp custodian install` (see below) |
| Owner checks (`rv host mode … off`, `rv uninstall`, `rv observe on`) | Touch ID or your password | your login password; the account needs a local password |

To check a Linux machine before you start:

```bash
getconf GNU_LIBC_VERSION
```

```bash
uname -r
```

An account with no usable password (an SSH-key-only cloud user, root in a
container) cannot pass rv's owner check: `passwd -S` shows `L` or `NP`
for it. rv says so instead of prompting. Give the account a password
(`sudo passwd $USER`) if you need to approve owner actions on it.

## Install

The installer writes only to your home directory (`~/.local/bin`, and on
macOS `~/Applications` and `~/.config/rv/models`), then runs `rv setup`.

```bash
curl -fsSL https://rykanv.com/install | sh
```

rv guards from the start. To run your first days without stops, turn
observe on afterwards: see [Try rv without stops](#try-rv-without-stops).

The URL above is the one the README gives; it is expected to serve the
repository's `install.sh`. You can also download `install.sh` from the
release page and run `sh install.sh` yourself.

Installer settings, all environment variables:

| Variable | Effect |
| --- | --- |
| `RV_INSTALL_MODE` | Only for old scripts. `observe` and `enforce` are both accepted and both install rv guarding; `observe` prints that watch mode is gone. Any other value is refused before anything is downloaded. |
| `RV_INSTALL_VERSION` | Pin a release tag instead of the latest. |
| `RV_INSTALL_MODELS=1` | macOS: also download the on-device judge's weights (about 649 MB). Without it they are not downloaded; `rv auto` gets them when you turn the judge on. |
| `RV_INSTALL_NO_MODELS=1` | Cancels `RV_INSTALL_MODELS=1`. |
| `RV_INSTALL_SKIP_LINUX_CHECKS=1` | Skip the glibc and library probes. Use only if you know the machine qualifies. |
| `RV_INSTALL_SKIP_CHECKSUMS=1` | Skip the `SHA256SUMS` check. Do not use this. |
| `RV_INSTALL_ALLOW_UNSIGNED=1` | Install files that fail the signature rules once those are switched on. |

What it does, in order:

1. Refuses anything but macOS 15+ on arm64 or Linux on x86_64/aarch64
   (`rv: macOS 15 Apple Silicon, or Linux aarch64/x86_64`).
2. On Linux, stops when `XDG_RUNTIME_DIR` is unset, it is not run as
   root, `/run/user/<uid>` does not exist, and you cannot write to
   `/run/user` (so `rvd` could not create it either), and prints the root
   command that makes it. It refuses musl, glibc older than 2.35, or a missing libcurl or
   libsqlite3, before downloading anything, and prints the package
   command for Debian/Ubuntu, Fedora/RHEL, openSUSE and Arch.
3. Downloads the release's files and checks each against `SHA256SUMS`.
4. Puts `rv`, `rv-cli`, `rvd` and `rv-workspace-host` in `~/.local/bin`,
   plus on Linux `rv-isolation-exec`, the Swift runtime libraries and,
   when the release has it, `rv-mcp-custodian`; on macOS
   `~/Applications/RVApprovals.app` when the release has it, and the judge
   weights if you set `RV_INSTALL_MODELS=1`. Files are staged first, so a
   failed copy leaves the previous install intact.
5. Runs `rv setup`.

The judge is off by default. Nothing loads or scores its weights until you
opt in with `"judge": {"mode": "shadow"}` (log
only) or `"live"` in `~/.config/rv/config.json`.

On macOS the installer also checks that rv's executables, the Swift
runtime dylib and RVApprovals.app carry rv's Developer ID signature, and
asks Gatekeeper (`spctl`) whether Apple notarized each of them but the
dylib. (The packs bundle and other downloads are covered by the signed
`SHA256SUMS`.) A bare binary cannot carry a stapled notarization
ticket, so Gatekeeper looks the ticket up online: a Mac that cannot reach
Apple (offline, or behind a proxy that blocks Apple's notarization
service) is refused with `Gatekeeper does not accept <file> as notarized`.
`RV_INSTALL_ALLOW_UNSIGNED=1` does not skip this check; install while the
Mac can reach Apple.

Make sure `~/.local/bin` is on your `PATH`.

## What `rv setup` does and asks

```text
rv setup [--force] [--json] [--robot] [--plain] [--no-color]
```

Plain `rv setup` asks you nothing. It:

- finds the agents ("hosts") already on the machine and writes rv's hook
  into each one's config. Hosts rv knows: Claude Code, Codex, Cursor,
  Grok, OpenCode, Pi, Hermes, OpenClaw, Antigravity and Muse. Hosts that
  are not installed are skipped. `--force` replaces a hook slot another
  tool occupies and keeps a `*.bak` copy;
- asks Claude Code, Codex, Hermes and OpenClaw whether they run that hook,
  because their own settings can keep it off. Hermes and OpenClaw keep a new
  plugin off until it is turned on, so rv runs `hermes plugins enable
  rv-guard` or `openclaw plugins enable rv-guard`. Both commands rewrite the
  agent's settings file without its comments; rv first keeps a copy beside
  it (`config.yaml.rv-backup-<time>`). What only you can do, such as
  trusting the hook in Codex (`/hooks`), setup says at the end, and it does
  not count that agent as guarded;
- installs and starts the daemon `rvd`, which every hook asks:
  - macOS: a LaunchAgent, `dev.rv.evaluate`;
  - Linux with a systemd user manager: the user unit
    `dev.rv.evaluate.service`, kept running (`Restart=always`);
  - Linux without one (WSL without systemd, containers, OpenRC/runit):
    it starts `rvd` directly and tells you it will not survive logout or
    reboot, and what to add to your shell profile
    (`rv service start >/dev/null`). When `XDG_RUNTIME_DIR` is unset and
    `/run/user/<uid>` is missing and only root can create it, it starts nothing, wires no hook, and
    prints the root command that makes the directory;
- **macOS only:** registers RVApprovals.app as the LaunchAgent
  `dev.rv.mcp-custodian` when the app is in `~/Applications`.

Older versions had a watch mode (`rv setup --observe`, `rv watch`). It is
gone. `rv setup --observe` is still accepted, but it installs rv guarding
and says so, and `rv watch` changes nothing. `rv setup` also moves a stored
`guard.mode: observe`, or an agent's stored `observe`, back to guarding,
unless an organization policy pins guarding.

### Key custody: where rv keeps what an agent must not reach

rv runs as you, and so does your agent. Anything rv keeps in a file you
can read, the agent can read too. So rv keeps two kinds of things outside
your files:

| What | macOS (from source, not run) | Linux |
| --- | --- | --- |
| Secret **values** (`rv secrets add`) | the Keychain, service `rv.secrets` | the Secret Service keyring through `secret-tool`; the hook guard refuses an agent's own `secret-tool` and Secret Service D-Bus calls |
| The MCP **approvals key** (signs `mcp.json`, tool pins and approvals) | the data-protection keychain behind RVApprovals.app; using it asks for Touch ID or your password | a system service you install once with `sudo rv mcp custodian install`; signing asks for your login password at your terminal |

`rv setup` does not install the Linux custodian. Without it the MCP
gateway does nothing useful on Linux: `mcp.json` is never trusted and
`rv mcp serve` starts no servers (see [the MCP gateway guide](mcp-gateway.md#before-you-start-the-approvals-key)).

To install it on Linux (needs systemd and PAM): the custodian will not
install from a directory your account can write, because root would then
run whatever the agent left there. Copy rv into a root-owned directory
and install from there:

```bash
sudo cp -R ~/.local/bin /opt/rv
```

```bash
sudo /opt/rv/rv mcp custodian install
```

```bash
rv mcp custodian status
```

The full threat model is in
[docs/security/mcp-linux-custodian.md](../security/mcp-linux-custodian.md).
Releases before v0.2.2 do not ship `rv-mcp-custodian`.

### Owner authentication

Commands that weaken rv ask for proof that you, not the agent, are at the
keyboard: `rv observe on`, `rv pause`, `rv host mode <host> observe|off`,
`rv uninstall`, `rv packs disable`, `rv safety`, `rv allowlist add`, and
others. On macOS that is Touch ID or your password; on Linux it is
your login password, checked by `rvd` with the system's `unix_chkpwd`.
Five wrong passwords in ten minutes lock checks for ten minutes. Every
attempt is an `owner.action` record in the audit log.

When `rvd` is not running, rv confirms at the terminal instead, and only
when stdin and stdout are both a terminal. From a script or an agent's
shell you get, for example:

```text
rvd is not running, so your password cannot be checked by rvd. Confirming locally instead.
To set rv to observe for claude, rv needs you at an interactive terminal while rvd is down (stdin and stdout must both be a terminal). Run it yourself in a terminal, or repair rvd with `rv setup`.
✕ Device-owner authentication required.
```

## Check that it works

Run these yourself, in your own terminal, not through the agent.

```bash
rv test --json 'git reset --hard'
```

```text
{"decision":"deny","harm":"throws away changes you haven't committed","pack_id":"core.git","reason":"git reset --hard destroys uncommitted changes","rule_id":"core.git:reset-hard","schema":"rv.test.v1"}
```

`rv test` exits 1 for a deny and 0 for an allow. It evaluates the command;
it never runs it. Without `--json` it prints a card for people, piped or
not, so pass `--json` in scripts.

```bash
rv doctor
```

`rv doctor` checks the service, every host's hook, the packs and the
config, and prints a `fix:` line for each problem. Exit status is
non-zero when something is wrong. A machine where rv was not set up looks
like this (Linux, abridged):

```text
  Service
  ◦  not installed  unavailable
                    dev.rv.evaluate · launch-agent missing · local packs ready
                    fix: run ~/.local/bin/rv setup

  Hosts
  ◦  Claude       absent-file
                  fix: rv setup
  ◦  Codex        missing
  ...
  Packs
    core.filesystem · core.git · system.disk
    extras off

  Problems
  ◦  rvd not found at ~/.local/bin/rvd; hooks have no daemon to ask
     fix: reinstall rv (curl -fsSL https://rykanv.com/install | sh)
```

`missing` means that agent is not installed; `absent-file` means it is
installed and rv's hook is not in its config yet. After a good setup the
service reads as running and each installed host as wired. `rv doctor
--json` gives the same as a JSON document for scripts.

`rv doctor` also sends a test `rm -rf ~` through each agent's hook and asks
the agent whether it runs that hook. "Codex isn't asking rv" means the hook
works and Codex never calls it; the finding says why and what to do
([more](troubleshooting.md#an-agent-never-asks-rv)). `rv doctor
--details` adds when each agent last asked rv.

```bash
rv host list
```

```text
antigravity  block  missing
claude  block  absent-file
codex  block  missing
...
```

Each line is a host, its effective mode (`block`, `observe` or `off`) and
its hook wiring. `rv service status` says whether `rvd` is running
(`state running` or `state down`).

## Try rv without stops

`rv observe on` lets every command run and logs what rv would have
stopped. Use it to learn what rv will stop in your team's workflow.

**While it is on, rv protects nothing.** Commands that read your secret
files or change rv's own files run too, and when `rvd` is down or too slow
to answer, the command runs unchecked. To loosen rv and keep those
protected, use `rv pause` (below).

1. Turn it on, in your own terminal:

   ```bash
   rv observe on
   ```

   ```text
   ◐ Observing. rv stops nothing until you turn it off.
     every command   checked as usual, then run
     would-stops     rv log, with the rule and why
     rvd down        commands run unchecked, noted in rv doctor
   > rv observe off
   ```

   It asks for Touch ID or your password, so an agent cannot turn it on.
   An organization policy refuses it, and turns it off if it was on.
2. Use your agents normally for a few days.
3. Review what would have been stopped:

   ```bash
   rv observe
   ```

   It shows the latest ones; `rv log` has them all. `rv blocks --json` is
   the same record for scripts: observed rows carry `"observed": true` and
   `"would_be": "deny"` or `"ask"`, and `"session"`, the agent session id,
   when the host sent one. In the audit log they are `command.observed`
   records.
4. Ask why any one of them would stop:

   ```bash
   rv why 'terraform destroy'
   ```

5. Guard again. This needs no owner check:

   ```bash
   rv observe off
   ```

It stays on until you turn it off. The switch is `"guard": {"observe":
"all"}` in `~/.config/rv/config.json`. rv ignores it when that file is a
symlink, is not owned by you, or can be written by your group or others.

### Loosen rv for a while

```bash
rv pause 10m
```

`rv pause` takes 1 minute to 1 hour, asks for the owner check, and rv comes
back on its own (`rv pause --end` brings it back now). Commands run and
are logged, but rv's own protection, its config directory, your secret
files and the worst deletes (your home folder, `/`) still stop.

### One agent at a time

```bash
rv host mode cursor observe
```

```bash
rv host mode cursor off
```

```bash
rv guard cursor
```

`observe` lets that one agent's commands run and logs them, with rv's own
files, your secret files and the worst deletes still protected, until you
change it or run `rv setup`. `off` removes that agent's rv hooks, and
`rv setup` then skips it. Both loosen, so both ask for the owner check. A
host set `off` before an organization gate arrived stays unwired until you
run `rv setup`.

`rv guard cursor` is `rv host mode cursor block`. Going back to `block`
from `observe` or `off` is yours to make permanent: at your terminal it
asks for the owner check. An agent can block another agent for an hour at
most; anything else it asks for waits for you as a proposal.

### One agent on observe and a stopped `rvd`

This part is about `rv host mode <host> observe`, not `rv observe on`,
which stops nothing. A host on observe lets a call through when `rvd` is
absent, so observe also raises the bar on the common ways to stop or
replace `rvd`: `launchctl`/`systemctl` stops of rv's job, `pkill`/`killall` of `rvd`, `kill` of a pid looked up
from `rvd`, launching a second `rvd`, Linux D-Bus stops, and writes to
rv's binaries, LaunchAgent, systemd unit or socket dir become "run it in
Terminal". This check is **lexical, not a boundary** — it reads the
command text, so it raises the bar but a determined agent can still get
past it. It applies to observe only; a guarding host already stops every
call while `rvd` is absent.
Residual (not caught): `kill` by a numeric pid, or a pid or path held in
a variable or file; interpreter or script forms (a `python`/`node`
subprocess, `bash -c "$(… | base64 -d)"`, a script file, a make/npm
script); and a renamed or symlinked `launchctl`. When `rvd` is not
running (absent, or stopped), hooks let the call run in every mode and
write a miss note (`~/.config/rv/hook-misses.jsonl`) so `rv doctor` can
show the gap. When `rvd` is running but does not answer (slow, or the
connection drops), the call stops, as it does for a daemon that fails
its identity check or a malformed reply. `RV_HOOK_WHEN_DOWN=deny` stops
calls with `rvd` not running too; with `RV_HOOK_WHEN_DOWN=ask` an absent `rvd` gets Claude Code's
own prompt in an attended session in a prompting permission mode (a
block everywhere else), and under observe it runs unchecked and unlogged
(with a notice on stderr) instead of prompting. `"hookAskWhenDown":
false` in `config.json` only turns Claude Code's prompt into a block and
does not stop the observe step-aside. "Absent" is
platform-specific: on **macOS**, rv's launchd service is not registered
(discovery XPC returns INVALID) — the job stays registered while launchd
restarts `rvd`, so a restarting `rvd` is *not* absent; on **Linux**, the connect to
`/run/user/<uid>/rv/evaluate.sock` fails with `ENOENT`/`ECONNREFUSED` and
`XDG_RUNTIME_DIR` is unset or equals `/run/user/<uid>`. An organization
gate that pins enforcement overrides a stored observe. `rv pause` has no
such step-aside: while `rvd` is absent, calls stop as usual.

## Uninstall

```bash
rv uninstall
```

It asks for owner authentication, removes rv's hooks from every host,
stops and removes the `rvd` service, and deletes the files `install.sh`
put in `~/.local/bin` and `~/Applications/RVApprovals.app`, plus
`config.json` and the policy (the policy ceiling too), allowlist, analytics
and denial files in `~/.config/rv`. If `rvd` is not running you confirm at the terminal
instead.

It keeps your own data, so a reinstall picks it up: secret definitions
(`secrets.json`) and the values rv stored in the Keychain or the Secret
Service keyring under the service `rv.secrets`, `mcp.json` and its trust,
pin, review and approval files, `managed-state.json` (so an organization
policy older than the last one you had is still refused), on macOS the OAuth tokens `rv mcp connect`
stored in the Keychain (service `rv.mcp.oauth`, one item per server), the
audit log and `audit.key`, the judge weights, rvd's log (`~/.local/state/rv`, or `~/Library/Logs/rv` on macOS)
and the MCP server caches. It prints each kept path, the number of stored
secret values and where they are, and the commands that remove them by
hand, because no `rv` is left to do it: first the stored values, with
one `secret-tool clear service rv.secrets account NAME` per value on Linux
or one `security delete-generic-password -s rv.secrets -a NAME` per value
on macOS, plus on macOS one `security delete-generic-password -s
rv.mcp.oauth -a SERVER` per MCP server's OAuth tokens, then `rm -rf` of
the kept directories. Only when `secrets.json` cannot be read is the
secret command service-wide, deleting every item in `rv.secrets`.

```bash
rv uninstall --remove-models   # also delete the judge weights in ~/.config/rv/models
rv uninstall --purge           # also delete all of rv's data and the values it stored
```

`--purge` deletes the secret values rv stored (only a definition whose
source is the `rv.secrets` item named after the secret itself, the one
`rv secrets add` writes; never a value kept by 1Password, Vault or another
provider, nor any other Keychain item) and, on macOS, the MCP OAuth
tokens under `rv.mcp.oauth`, then all of `~/.config/rv`
including the audit log, its key and the judge weights, rvd's log
directory, the MCP caches, and on Linux `/run/user/<uid>/rv` (and
`$XDG_RUNTIME_DIR/rv` when that is set to another directory; a runtime
directory holding anything but rvd's `evaluate.sock` is left and named). A value it
cannot delete (no session bus, a locked keyring) is named on stderr,
`secrets.json` stays so it can be found, and the command exits non-zero
after removing everything else; so does a config directory it could not
list or remove. It enters none of those directories
through a symlink: one that is a symlink, or whose parent resolves
somewhere other than its place under your home, is left as it is and
named, and the command exits non-zero. When `~/.config/rv` itself is such
a path, the values its `secrets.json` names are not deleted either.

On Linux, if you installed the custodian:

```bash
sudo /opt/rv/rv mcp custodian uninstall
```

This keeps the keys in `/var/lib/rv-mcp-custodian`; add `--purge` to
delete them and the `rv-mcp-custodian` account, which voids every grant
and signature.
