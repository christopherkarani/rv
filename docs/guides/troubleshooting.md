# Troubleshooting

The messages you are most likely to meet, what causes each, and what to
do. Run the fixes in your own terminal, not through the agent: several of
them need you present, and the agent's shell cannot prove that.

How this was checked: message texts were copied from the source (the
hook clients, the gateway and the CLI); those marked "seen" were also
produced by a run on Linux.

## Agent tool calls are blocked

When rv cannot decide, the hook blocks the call or, in one Claude Code
case below, asks you through Claude Code's own prompt. It never quietly
allows it, unless you loosened rv yourself: under `rv observe on`, a call
`rvd` cannot answer in time runs unchecked, and so does a call from an
agent set to observe (`rv host mode <host> observe`) while `rvd` is
absent. See [Try rv without stops](install.md#try-rv-without-stops).

In Claude Code, when rv could not check a call at all (rvd not reachable,
slow, or dropped the connection, or the rv process ran past 15 s), you
may get Claude Code's own permission prompt instead of a block. It shows
the command (or the file path) first, on one line, with line breaks and
invisible or direction-changing characters shown escaped (`\n`, or `\u`
and four hex digits) and a typed backslash shown doubled. You are asked
only when the whole command (or path), escaped, fits in 300 characters.
A longer one is blocked instead, with the daemon message and **`The command or path is too long to show in full for approval, so rv blocked it instead of asking.`**
After the command, the prompt shows
**`rv could not check this call (<layer>). An agent can cause this by stopping or overloading rvd. Approve only if you expected it.`**
followed by one of the daemon messages below. Claude Code answers this
prompt the way it answers any permission prompt. That is you, or whatever
the session hands prompts to: an SDK `canUseTool` callback, a
`--permission-prompt-tool`, a `PermissionRequest` hook or a mod. Anything
that can type into your terminal (`tmux send-keys`, `osascript`
keystrokes) can answer it too. Choosing "Yes, don't ask again" writes a
persistent Claude Code allow rule; rv's deny still wins once `rvd`
answers again.

This prompt is opt-in. By default (build 29) a call rv cannot check
because `rvd` is not running runs, and rv writes a miss note to
`~/.config/rv/hook-misses.jsonl` so `rv doctor` can show how long it
wasn't checking. Set `RV_HOOK_WHEN_DOWN=deny` to stop those calls
instead, or `RV_HOOK_WHEN_DOWN=ask` to get this prompt, and then only
when `rvd` is absent (a slow or dropped connection stops).

To never get this prompt, add `"hookAskWhenDown": false` at the top level
of `~/.config/rv/config.json`, or set `RV_HOOK_WHEN_DOWN=deny`. rv reads
that file from your passwd home. Only a missing file, or a JSON object
without the key or with `"hookAskWhenDown": true`, keeps the prompt.
Any other value (`"false"`, `0`, `null` and so on) blocks, and so does a
file rv cannot use (a symlink, unreadable, not a regular file, over
1 MiB, `NaN` or `Infinity`, or not one valid JSON object without
duplicate keys). `"hookAskWhenDown"` affects only this Claude Code prompt.
For an agent set to observe it does not stop an unreachable `rvd` from
letting calls run unchecked; only `RV_HOOK_WHEN_DOWN=deny` does that.
Neither changes `rv observe on`; turn that off with `rv observe off`.

The call is blocked instead, with the daemon message, when any of these
holds:

- `RV_HOOK_WHEN_DOWN=deny` is set, or `config.json` sets
  `"hookAskWhenDown"` to anything but `true`, or exists but cannot be
  used;
- the command or path, escaped, is longer than 300 characters;
- the permission mode is `bypassPermissions` or `dontAsk`, or the hook
  request names no mode or one rv does not know;
- Claude Code does not report the session as attended
  (`CLAUDE_CODE_SESSION_ATTENDED` is not `1`, as in an ordinary
  `claude -p` run). This is a heuristic, not a boundary against anything
  that can start Claude Code: an agent can start `claude -p` so that it
  reports an attended session;
- rv's reply is anything other than one of the three daemon messages
  (unreachable, did not answer in time, connection dropped), written
  with exit 0;
- the host is Cursor or any host other than Claude Code.

**`rv blocked this action without giving a reason. Run `rv doctor`.`**
The host got a block with no reason; rv puts this text in when a reason
is empty. Run `rv doctor` and look at the Problems section.

**`✕ rv stopped this · rv wasn't running, so nothing ran`**
`rvd` is not running and you set `RV_HOOK_WHEN_DOWN=deny` (or `ask`, on
a host without a prompt). Without that setting the call runs instead,
with `rv did not check this: rvd is not running, so it ran unchecked.`
on stderr. The stop's `again` line tells the agent to run the
same command again in about 5 seconds, while rvd's supervisor brings it
back. Each such stop or unchecked run is noted (time, agent, reason; never the command) in
`~/.config/rv/hook-misses.jsonl`, and `rv doctor` counts them.

```bash
rv service status
```

```bash
rv setup
```

On Linux without a systemd user manager, `rvd` stops at logout or
reboot; `rv setup` says so and names the line to add to your shell
profile (`rv service start >/dev/null`).

**`✕ rv stopped this · rv couldn't finish reading this in time, so nothing ran`**
`rvd` was still reading the command when its 7 s hook budget ran out,
so it answered with a stop rather than let the hook's own wait run out.
A very long command (thousands of chained parts) can do this. Split it
into shorter commands.

**`rv is observing: rvd did not answer, so this ran unchecked. rv doctor shows why.`**
**`RV observe mode: daemon unavailable, so this call was allowed without being checked or logged. Run `rv doctor`.`**
The same `rvd` problem while you observe: the call ran instead of
stopping. The first is `rv observe on`, the second one agent set to
observe. Fix `rvd` as above, or guard again with `rv observe off` or
`rv guard <host>`.

**`✕ rv stopped this · rv was too slow to answer, so nothing ran`**
**`rv did not answer within 15s; the daemon may be busy or stopped. Run `rv doctor`.`**
`rvd` is busy or hung. The command was stopped (whatever
`RV_HOOK_WHEN_DOWN` says: a running `rvd` that does not answer is a
stop), and the agent is told to retry in about 5 seconds. If it keeps happening, `rv doctor` times rvd
(20 checks shaped like a hook call) and offers a restart; `rv doctor
--report` writes a redacted bundle to send us. Or:

```bash
rv service restart
```

**`✕ rv stopped this · rv's background service failed its identity check`**
**`✕ rv stopped this · rv's background service sent a reply rv can't read`**
An old `rvd` is still running after an upgrade. `rv service restart`;
if that does not fix it, `rv setup`.

**`✕ rv stopped this · rv's background service stopped or crashed`**
**`✕ rv stopped this · rv lost its connection before it answered`**
`rvd` went away while it was being asked. `rv service restart`; if it
happens again, `rv doctor`.

**`rv is not installed at <path>. Reinstall rv or run `rv setup`.`**
**`rv at <path> could not be started: … Run `rv doctor`.`**
**`rv exited with code N without a usable decision. Run `rv doctor`.`**
The hook points at a binary that is gone or broken. Reinstall, then
`rv setup`.

**Any other `✕ rv stopped this · …`**
That is rv working. If you meant the command, run it yourself in your own
terminal; rv doesn't use codes. `rv why '<command>'` shows which rule
stopped it and a safer way. `rv unlock` and `rv allow-once` do nothing but
say this.

## An agent never asks rv

**`Codex isn't asking rv`** (or another agent, in `rv doctor` or `rv setup`)
rv's hook is in place and stops what it should, but the agent's own settings
keep it from running, so rv checks nothing that agent does. The finding says
why, and what to do:

- **Codex** runs a hook only once you trust it, and asks again when an
  upgrade of rv changed the hook. In Codex, type `/hooks` and trust rv.
- **Claude Code** drops a whole settings file over one value it can't read,
  and rv's hook with it; `claude doctor` lists what it refused.
  `disableAllHooks` switches every hook off: in your settings, in a project
  folder's (`rv doctor` names the folders) or in your organization's.
- **Hermes and OpenClaw** keep a new plugin off until it is turned on. `rv
  setup` does that, and so does your yes in `rv doctor`. An OpenClaw Gateway
  that is already running loads the plugin after `openclaw gateway restart`.
- **A variable** such as `CLAUDE_CONFIG_DIR` or `CODEX_HOME` sends the agent
  to another folder, where rv's hook isn't. rv wires only the usual one.

**`Claude Code didn't say whether it runs rv's hook`**
Its `claude doctor` gave no report rv can read. 2.1.250 and later give one;
run `claude update`, then `rv doctor`. rv has no way to ask Cursor, Grok, Pi,
OpenCode, Antigravity or Muse: `rv doctor --details` says when each last asked
rv, which is the best sign there is.

## `rv` commands refuse

**`Device-owner authentication required.`** with
**`To …, rv needs you at an interactive terminal while rvd is down (stdin and stdout must both be a terminal)`**
You ran a loosening command (`rv host mode … off`, `rv uninstall`, …)
from a script or an agent's shell while `rvd` was down. Run it yourself
in a terminal, or `rv setup` first.

**An account that cannot pass the owner check**
SSH-key-only users and root in containers often have a locked password
(`passwd -S` shows `L` or `NP`). rv says so instead of prompting. Set a
password with `sudo passwd $USER`.

**`✕ Could not store NAME (no secret store: …install libsecret-tools and a keyring such as gnome-keyring)`**
Linux needs `secret-tool`, a D-Bus session bus and an unlocked keyring.
Over SSH with no desktop session there is usually no unlocked keyring;
use a source that does not need one (1Password, Vault, a cloud secret
manager) in `secrets.json`. A first `set` has already saved the
definition: once a keyring is available, run the same command again, or
`rv secrets add NAME`, to store the value.

**`✕ Rv-isolation-exec is not installed beside rv, so the command cannot be started suspended until its placeholders are bound; reinstall rv.`**
Linux `rv run` needs the helper next to `rv` in `~/.local/bin`.
Reinstall. A kernel older than 5.9 also cannot run it.

**`✕ The secrets gateway's peer check could not tell which process held a test connection here, …; refusing to launch`**
rv could not tell which process owns a connection, so it cannot bind
placeholders to your command. On Linux this happens with `/proc`
mounted `hidepid`, or in a different pid namespace. Run outside such a
container, or remount `/proc` without `hidepid`.

## The MCP gateway

**`✕ mcp.json was edited outside rv (no rv signature); review it, then run `rv mcp trust`; not launching MCP servers`**
Serve refuses to start anything because `mcp.json` changed outside rv
(or was never signed). Read it, then `rv mcp trust`, then restart your
MCP host.

**`… MCP gateway trust is unavailable without a key custodian this agent cannot read (macOS, or Linux after `sudo rv mcp custodian install`) …`** (seen)
On Linux, install the custodian (see [Install](install.md#key-custody-where-rv-keeps-what-an-agent-must-not-reach)).
On macOS, RVApprovals.app is missing from `~/Applications`: reinstall
and run `rv setup`.

**Serve refuses to start for other reasons** (each line begins
with `✕`):

| Message | Fix |
| --- | --- |
| `mcp.json defines no servers; see `rv mcp import`` | Add servers, or `rv mcp onboard --host <host>` |
| `mcp.json is invalid: …` | The rest of the line names the key; see [mcp.json](mcp-gateway.md#mcpjson-by-example) |
| `mcp.json is unsafe (…); it must be a regular file only you can write` | `chmod 600 ~/.config/rv/mcp.json`; no symlink |
| `<name> asks for a sandbox, but the MCP server sandbox is unavailable on this host (…); `rv mcp serve` will not run it uncaged` | Linux older than 6.7, or no Landlock or seccomp: run on a newer kernel, or remove the `sandbox` entry knowing it then runs uncaged |
| `organization policy requires a sandbox for <name>, but …` | Same, and the organization requires the cage |
| `<server> uses secret <name>, which secrets.json does not define` | `rv secrets add <name> …` |
| `<server> could not read secret <name>: …` | `rv secrets check <name>`; unlock the provider |
| `mcp.json changed while it was being checked; not launching MCP servers` | Start the host again |
| `rv cannot catch SIGINT, SIGTERM and SIGHUP here, so a signal would leave every MCP server running; not serving` | Linux only: rv could not set up how it hears signals (it needs one pipe, so usually rv is out of file descriptors). Close what holds them or raise the limit, then start the host again. Signals the parent left blocked are not the cause: serve unblocks the ones it handles |

**`[rv mcp] not starting MCP server <name>: sandbox: <name> needs a sandbox; add "sandbox" to its mcp.json entry`**
(or `… stays off the network; list the hosts it needs in sandbox.hosts`)
This host cages servers, and that server's entry has no `sandbox`, or
`"sandbox": {}` (which defaults to network on). rv does not start that
server; the others serve. Add `"sandbox": {"network": false}`, or list
the hosts it needs in `"hosts"`, then `rv mcp trust` and restart the MCP
host. `rv mcp check` names it too.

**The agent sees `MCP server <name> did not answer tool <tool> within 300 s; rv stopped waiting. The call may still have run, so check before calling it again.`**
The tool took longer than its server's `callTimeoutSeconds`. If the tool
is meant to run that long, raise `callTimeoutSeconds` for that server
(up to 86400) and re-trust. Check whether it ran before retrying: rv
asked the server to cancel but cannot make it stop. After a timeout rv
pings the server; a server that cannot answer while busy is then stopped
and restarted. rv's ping goes out even when a remote server is at its
request limit, so a full remote is judged like any other.

**`MCP server <name> is unavailable: it did not answer initialize within 60 s (its startTimeoutSeconds)`**
The server took too long to start. An `npx` server's first download is
a common cause. Raise its `startTimeoutSeconds` (up to 600). It stays
failed until the MCP host restarts serve. Until every server has started
or failed, every tool call waits, so one slow server holds up the rest.

**`MCP server <name> is unavailable: <why>; rv is restarting it. The call was not run; try it again in a few seconds.`**
The server exited, lost its connection or stopped answering, and rv is
bringing it back (after 1, 2, 4, 8, then 16 s). The call was refused, not
queued; retrying in a few seconds is safe. If it keeps happening, look at
serve's stderr for the reason, and at the server's own logs.

**`MCP server <name> is unavailable: it went away again after 5 restarts within 10 minutes, so rv stopped restarting it; restart the MCP client to start it again`**
The restart limit is five in any ten minutes. Fix the server, then
restart your MCP client.

**`Unknown tool: <tool>. MCP server <name> did not list it after rv restarted it; the call was not run.`**
After a restart, rv lets calls reach only tools the server lists again.
The server came back without that tool (a different version, a feature
flag, a failed plugin). Check the server; when it lists the tool again,
calls work. A tool whose definition changed asks again and needs
`rv mcp trust`.

**`MCP server <name> exited before answering tool <tool>. The call may have run, so check before calling it again.`**
The server crashed during the call. rv never re-sends it.

**`MCP server <name> already has 64 calls in flight, …`** or **`… has too many requests in flight; …`**
A remote server is not answering fast enough and rv stopped sending
more (the limits are per remote server). Wait for calls to finish; if it
does not recover, the remote is likely stuck. The second message, for an
approved call, ends `Its approval was used up, so it must be approved
again.`: that approval was spent on a call that was not sent.

**`rv paused this call: … Ask the user to run `rv mcp approve <id>` …`**
Your client cannot show rv's prompt. Run `rv mcp pending`, then
`rv mcp approve <id>` with the confirmation code from serve's stderr.

**Every tool asks, or tools show `[rv: this tool is not yet trusted …]`**
Tools are pinned only by `rv mcp trust`. Start the host once, run
`rv mcp trust`, then restart the host.

**`rv mcp serve` exits with status 1 saying the client stopped reading**
The MCP client took nothing rv wrote for 30 seconds. That is a client
problem; restart it.

## Collecting information for support

```bash
rv --version
```

```bash
rv doctor --json
```

```bash
rv audit verify --json
```

```bash
rv mcp check --json
```

None of these print secret values. Add your MCP host's log of serve's
stderr for gateway problems.
