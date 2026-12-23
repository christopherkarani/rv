# The MCP gateway

`rv mcp serve` sits between your agent (the MCP client) and your MCP
servers. The agent talks to rv over stdio as if rv were one MCP server;
rv starts or connects to the real servers, applies a per-tool policy
(allow, ask, deny) to every call, keeps tool definitions pinned to what
you reviewed, and writes every call to the audit log.

How this was checked: the commands, flags and config keys below were run
with `--help` and read from the source on this branch; config limits,
defaults and every message quoted were taken from the source. On Linux
the repository's custodian end-to-end test
(`Scripts/linux-custodian-e2e.sh`) was run here and passed 40 of 40:
untrusted `mcp.json` refused, `rv mcp trust` with a password, serve with
no terminal, an unpinned tool asking, pinning, an approval granted once,
a replayed grant refused, a rolled-back `mcp.json` refused, and the audit
chain. Timeouts, restarts and the remote-server limits were not run here;
their behaviour and messages come from the source and its tests.
RVApprovals.app, Touch ID and the Seatbelt cage (macOS) were not run.

## Before you start: the approvals key

The gateway trusts `mcp.json` only if it carries rv's signature, and only
a key the agent cannot use can make that signature.

- **macOS:** RVApprovals.app holds the key; the installer puts it in
  `~/Applications` and `rv setup` registers it.
- **Linux:** install the custodian once, from a root-owned copy of rv
  (see [Install](install.md#key-custody-where-rv-keeps-what-an-agent-must-not-reach)),
  then check:

  ```bash
  rv mcp custodian status
  ```

Without a custodian, every trust command refuses with:

```text
rv mcp trust: MCP gateway trust is unavailable without a key custodian this agent cannot read (macOS, or Linux after `sudo rv mcp custodian install`): rv's signing key here is a file any process running as you can read, so rv cannot tell its own mcp.json from another program's edit; mcp.json stays untrusted and `rv mcp serve` will not launch servers from it
```

## mcp.json by example

The file is `~/.config/rv/mcp.json`. It must be a regular file only you
can write, at most 1 MiB, at most 128 servers. Unknown keys are errors.

```json
{
  "version": 1,
  "servers": [
    {
      "name": "files",
      "description": "Local filesystem tools for this repo",
      "command": "npx",
      "args": ["-y", "@example/files-mcp", "/home/dev/projects/acme"],
      "env": {"FILES_MCP_LOG": "warn"},
      "tools": {
        "allow": ["read_file", "list_directory"],
        "ask": ["write_file"],
        "deny": ["delete_*"]
      },
      "sandbox": {"network": false, "writable": ["/home/dev/projects/acme"]},
      "startTimeoutSeconds": 120
    },
    {
      "name": "tickets",
      "url": "https://mcp.tickets.example.com/mcp",
      "headers": {"Authorization": "Bearer ${secret:TICKETS_TOKEN}"},
      "tools": {"allow": ["search_*", "get_ticket"], "ask": ["create_ticket"]},
      "callTimeoutSeconds": 60
    },
    {
      "name": "fetcher",
      "command": "/usr/local/bin/fetch-mcp",
      "secrets": {"FETCH_API_KEY": "FETCH_API_KEY"},
      "tools": {"allow": ["fetch"]},
      "sandbox": {"hosts": ["api.fetch.example.com"]}
    }
  ]
}
```

- **`files`** is a local stdio server, caged with no network and one
  extra writable directory.
- **`tickets`** is a remote server over streamable HTTP. rv sends the
  header; the agent never sees it. `${secret:NAME}` takes the value from
  a secret in `secrets.json`.
- **`fetcher`** is a caged server whose only way out is rv's allowlist
  proxy, to `api.fetch.example.com` on port 443. It gets the **real**
  value of `FETCH_API_KEY` in its environment (`secrets`); to give it a
  placeholder instead see [Secrets placeholders](secrets-placeholders.md#3-give-an-mcp-server-placeholders-macos-only)
  (macOS only).

### Server keys

| Key | Local | Remote | Meaning |
| --- | --- | --- | --- |
| `name` | yes | yes | 1 to 64 of `A-Z a-z 0-9 . _ -`; unique |
| `description` | yes | yes | Shown in reviews |
| `command`, `args` | yes | no | What to run; found on `PATH` through `/usr/bin/env`. A `${secret:NAME}` in `args` turns the server off: `ps` shows arguments to every user. Use `secrets` |
| `env` | yes | no | Literal, non-secret environment values |
| `secrets` | yes | no | `{"VAR": "SECRET_NAME"}`: the server gets the real value in `VAR`, and rv scrubs it from what the server returns |
| `placeholders` | yes | no | Secret names handed as placeholders (macOS only) |
| `url` | no | yes | `https://…` (plain `http` only to localhost); no credentials, secret-looking parts or fragment in it |
| `headers` | no | yes | Up to 32; values may hold `${secret:NAME}`; rv sets protocol headers itself |
| `transport` | no | yes | `http` (streamable HTTP, default) or `sse` (the older HTTP+SSE transport) |
| `tools` | yes | yes | `allow`, `ask`, `deny`: lists of globs (`*` any run, `?` one character) or argument rules |
| `sandbox` | yes | no | `network`, `writable`, `hosts`; see below |
| `startTimeoutSeconds` | yes | yes | 1 to 600, default **60** |
| `callTimeoutSeconds` | yes | yes | 1 to 86400, default **300** |

Top-level keys: `version` (must be 1), `servers`, `direct` (servers you
allow outside rv), `blocked` (servers never to run), `toolMode`
(`direct`, or `search` to show the client only `rv_search_tools` and
`rv_call_tool`). `defaultDecision` and `tools.default` are accepted but
ignored: a tool no rule names is always denied.

### Tool policy

- The strictest matching rule wins: deny over ask over allow. A tool no
  rule names is **denied** and hidden from the agent.
- A rule object decides by argument:
  `{"tool": "query", "when": {"/db": {"==": "prod"}}}`, with operators
  `==`, `!=`, `<`, `>`, `in`, `glob`. A rule never matches an argument
  the call left out.
- An organization policy can only make a decision stricter.
- A tool rv has not pinned (see "Trust") always asks, even if allowed.
- Your own `ask` rule runs the call and logs it (`mcp.call`, policy
  `ask`, reason `ask: ran without asking; logged`); nobody is prompted.
  An `ask` still goes to a person when the tool is not pinned, when the
  config file was not written through rv, or when it comes from an
  organization policy. `deny` always refuses.

### The cage (`sandbox`)

Where the host can cage a server (macOS always; Linux 6.7 or later with
Landlock and seccomp), **every local server needs a `sandbox` entry and
must stay off the network**. Either set `"network": false`, or list the
hosts it needs in `"hosts"` (which turns the network off for everything
else). `"network"` defaults to `true` when you leave it out, so
`"sandbox": {}` is refused:

```text
<name> stays off the network; list the hosts it needs in sandbox.hosts
```

| Key | Meaning |
| --- | --- |
| `network` | `false` for no network at all |
| `hosts` | Up to 32 exact DNS names, reached on port 443 through rv's allowlist proxy; no scheme, port, wildcard or IP |
| `writable` | Extra absolute or `~/` paths the server may write |

A caged server can always write its scratch directory
(`~/.cache/rv-mcp/<name>` on Linux, `~/Library/Caches/rv-mcp/<name>` on
macOS), the temp directory, `/dev`, `~/.npm` and `~/.cache`. It cannot
read credential stores (`~/.ssh`, `~/.aws`, `~/.config/gh`, keyrings,
browser profiles, `~/.netrc`, …), other agents' MCP configs, or rv's own
config. On Linux, `writable` paths must exist and not be symlinks, and a
server whose `env` sets `LD_*` or `GLIBC_TUNABLES` is refused. The full
Linux list is in
[docs/security/mcp-linux-sandbox.md](../security/mcp-linux-sandbox.md).

On Linux older than 6.7 there is no cage: a server **with** a `sandbox`
entry is refused, a server **without** one runs uncaged with a warning,
and under an organization `requireSandbox` no local server runs.
Remote servers are never caged.

## Getting servers into mcp.json

You can write `mcp.json` by hand and then trust it. Or let rv find what
your agents already have, in every host it knows:

```bash
rv mcp add --preview
```

```bash
rv mcp add
```

- `rv mcp add [<host>]` reads each host's MCP config (it never starts a
  server), says how many servers it found and how many do not run
  through rv, gives one line for each server it has to leave out and
  why, and shows every host config entry it would rewrite, before and
  after, with environment and header values masked. With one
  confirmation (you present, at your own terminal) it imports the
  servers, moves literal credentials into rv keys by name, and points
  the hosts at `rv mcp serve`, keeping a copy of each file first in
  `~/.config/rv/backups`. `--preview` changes nothing. `claude` is
  short for `claude-code`.
- `rv mcp remove <server>` takes one server away from every agent and
  every open box, with no restart: a call it is answering finishes first
  (at most a minute). It says who used the server, asks once, needs you
  present, and deletes the sign-in rv kept. Its key stays in `rv keys`.
  `rv mcp add <server>` brings it back; rv keeps the setup of a server
  that is not on its checked list in `~/.config/rv/mcp-kept.json` (names
  of keys, never values). With no name it asks which one.
- `rv mcp remove <host>` puts back every entry `rv mcp add` (or
  `rv mcp setup`) rewrote in that app that is still as rv wrote it;
  `--apps` does it for every app. The reviewed servers and their keys
  stay in `mcp.json` and the Keychain.
- rv writes exactly the rewrites you confirmed: if a host file changes
  after rv showed it, nothing is rewritten and rv says which file. A
  host file rv will not rewrite (comments it would lose, a symbolic
  link, bytes it cannot read) leaves only its own servers, each with
  the reason. A server whose name `mcp.json` already uses for a
  different server is left too: rename one. Codex servers are marked
  `◐ needs you` with the one `codex mcp` command to run; rv does not
  rewrite TOML, so they have no undo.
- The backups and rv's undo record (`~/.config/rv/mcp-setup.json`) keep
  the original entries, credentials included, readable only by you.
- Agents can run `--preview`, never `add` or `remove` themselves.
  `rv mcp setup` is owner-only too, and so is `rv mcp onboard` except
  with `--dry-run`: `--rv-path` picks the program every routed server
  launches.
- `rv mcp import --host <host>` copies a host's servers into `mcp.json`
  (literal credentials move into the Keychain or keyring); it needs you
  present.
- `rv mcp setup --host <host>` rewrites the host's own config so each
  server runs as `rv mcp serve --server <name>`; `--undo` restores the
  entries it changed. Restart the host afterwards.
- `rv mcp onboard --host <host>` does both for one host.
- Imported servers start with every tool on **ask**: their calls run and
  are logged. Add `allow` or `deny` rules as you review them.
- Imported local servers are **sealed**: `"sandbox": {"network": false}`,
  plus the package registry of a launcher named bare (`npx`) or by a path
  in `/bin`, `/usr/bin`, `/usr/local/bin`, `/opt/homebrew/bin` or
  `/opt/local/bin`. npm-style launchers (`npx`, `npm`, `pnpm`, `pnpx`, `yarn`, `bun`,
  `bunx`) get `registry.npmjs.org`; `uvx`, `uv` and `pipx` get `pypi.org`
  and `files.pythonhosted.org`. Any other host the server needs goes in
  `sandbox.hosts`, then `rv mcp trust`. These registries accept uploads
  as well as downloads: `registry.npmjs.org` takes `npm publish`, so a
  server that holds a registry token could publish with it. Remove the
  host once the package is cached if the server does not need it.
- A server that takes a credential in its arguments (a literal, a
  `${VAR}`, or a shell's `$VAR`) is not imported: `ps` shows arguments to
  every user. Have it read the credential from its environment.
- `rv mcp trust` and `rv mcp onboard` need you at a terminal. Without
  one (an agent's shell) they stop at once with the command to run
  yourself.

Hosts: Claude Code, Claude Desktop, Cursor, Codex, OpenCode, Gemini,
Antigravity, VS Code, Windsurf, Muse. `rv mcp check` exits 1 if any
server bypasses rv, is unreviewed or blocked, or has no usable sandbox;
run it in CI or from your MDM.

## Trust: `rv mcp trust`

Any edit to `mcp.json` that rv did not make leaves it untrusted, and
`rv mcp serve` then starts nothing:

```text
✕ mcp.json was edited outside rv (no rv signature); review it, then run `rv mcp trust`; not launching MCP servers.
```

```bash
rv mcp trust
```

It prints the whole file as a review (every server, command, argument,
variable, secret binding, rule, writable path and host, plus a SHA-256),
then asks for you: Touch ID or your password on macOS, your login
password on Linux. It refuses without a terminal, and a pseudo-terminal
an agent opens cannot answer. On success: `trusted mcp.json; rv signs it
again on every change it makes`.

Trust also pins **tool definitions**. rv never pins on its own:

1. Start your MCP host once, so `rv mcp serve` lists each server's tools.
   Serve says on stderr how many are not trusted yet:

   ```text
   rv mcp: 3 tools on files are not yet trusted; run `rv mcp trust`
   ```

2. Run `rv mcp trust`. It shows every field of every new or changed tool
   definition and pins exactly what it showed:
   `pinned 4 MCP tool definitions; rv serves them unchanged as trusted`.
3. **Restart your MCP host.** A running serve keeps the pins it started
   with.

Until a tool is pinned, and whenever its definition changes from the pin
(a "rug pull"), the agent sees only its name, an empty input schema and
this description, and every call asks:

```text
[rv: this tool changed since the user trusted it; its description and parameters are hidden until the user runs `rv mcp trust`; every call needs the user's approval]
```

A tool that was never pinned starts `[rv: this tool is not yet trusted by
the user; …` instead, with the same ending.

A tool whose name is longer than 64 bytes or uses anything outside
`A-Z a-z 0-9 _ . -` is hidden and cannot be called; serve names one such
tool per server on stderr.

## Running it: `rv mcp serve`

```text
rv mcp serve [--server <name>]...
```

Your MCP host starts this, not you: it speaks MCP on stdin and stdout.
Without `--server` it serves every server in `mcp.json`. A host set up by
`rv mcp setup` runs one serve per server. When one serve has more than
one server, tool names are prefixed with the server's: `files__read_file`.

At start it reads your host configs once and warns (on stderr and in the
audit log) when servers bypass the gateway:

```text
rv mcp: host MCP configs hold 2 entries rv does not govern (1 bypass the gateway, 0 blocked in mcp.json but still run, 1 unreviewed); run `rv mcp check` to see them
```

It never stops serving because of that.

### In a box

`rv claude` and the others reach the servers in `mcp.json` from inside the
box, except the ones that control your Mac:

- A server that clicks and types on your screen (such as
  `open-computer-use`) is off in every box. `rv mcp <server> on box` turns
  it on for the box of the folder you are in, from its next start;
  `rv mcp <server> off box` takes it back.
- Playwright, Chrome DevTools and Puppeteer servers run inside the box and
  open its own Chromium, never your Mac's browser. The box has one when its
  folder has a `package.json`; `rv browser` shows it.

## Approvals

A call that needs a person (an unpinned tool, an `ask` from an
organization policy or from a config file rv did not write) is held for
one. Your own `ask` rules run and are logged instead (see "Tool policy").

**In the client**, when it supports MCP elicitation, the agent's host
shows rv's prompt with the exact arguments:

```text
Should rv allow MCP server tickets to run tool create_ticket?
Arguments: {"title":"Rotate staging keys"}
```

and an "Allow this call once" checkbox. Only that call, with exactly
those arguments, runs. A prompt not answered within 5 minutes expires
and the call is not run. Note that whoever controls the host can answer
this prompt; see [Known limits](known-limits.md).

**Out of band**, when the client cannot show a prompt, the agent gets:

```text
rv paused this call: tickets tool create_ticket needs the user's approval. Ask the user to run `rv mcp approve rv-…` in their own terminal (or `rv mcp approve rv-… --always`), then call the tool again with the same arguments.
```

and serve's stderr shows a confirmation code for it. In your own
terminal:

```bash
rv mcp pending
```

```bash
rv mcp approve <id>
```

`approve` shows the server, tool, argument names and argument digest,
asks you to type the confirmation code, then asks for Touch ID or your
password (macOS) or your login password (Linux). It prints `approved
tickets create_ticket once; the agent can retry the same call`. The
grant runs that call once; the same call again asks again. `--always`
also adds the tool to the server's `allow` list. `rv mcp deny <id>`
refuses it.

## Signing in to a remote server

`rv mcp add` signs in to a remote server that uses OAuth before it adds
anything, so a sign-in that fails leaves nothing behind. When a sign-in
runs out, `rv mcp fix <server>` signs in again. rv keeps, sends and
refreshes the token. `rv mcp connect` is the same sign-in with every
option:

```text
rv mcp connect <server> [--client-id <id>] [--scope <s>] [--no-browser] [--forget]
```

```bash
rv mcp connect tickets
```

rv finds the server's authorization server, registers a client (or uses
`--client-id`), opens your browser (`--no-browser` prints the URL
instead) and waits up to 300 seconds for the redirect on
`http://127.0.0.1:<port>/callback`. The sign-in page may be on another
host than the server (RevenueCat's is), but the page you sign in on and
the address that receives the sign-in must be the same host. rv refuses
a server that splits them, because a fake server could show you a real
sign-in page and collect the result. Tokens are kept in the Keychain on
macOS (service `rv.mcp.oauth`) and in
`~/.config/rv/mcp-oauth/<server>.json` (mode 0600) on Linux. On Linux
that file is readable by anything running as you, the agent included.
`--forget` deletes them. It refuses for a local server, for an untrusted
`mcp.json`, and for a server that already sends an `Authorization`
header from `mcp.json`.

## Time limits

| Limit | Default | Where |
| --- | --- | --- |
| A server must answer `initialize` | 60 s | `startTimeoutSeconds`, 1–600 |
| A `tools/call` may go unanswered | 300 s | `callTimeoutSeconds`, 1–86400; each progress notification restarts it |
| A call in all, even with progress | 10 × `callTimeoutSeconds` (50 min by default) | not configurable |
| A `tools/list` page | 30 s | not configurable |
| A server must answer rv's `ping` after a call timed out | 10 s | not configurable |
| The client must take what rv writes | 1 MiB per 30 s | not configurable |

Until every server has answered `initialize`, failed, or run out its
start time, every `tools/list` and `tools/call` waits, so one slow server
holds back all tools. These clocks stop while the machine sleeps.

## What the agent sees when things go wrong

These are the exact error texts rv returns to the client (JSON-RPC error
`-32603` unless noted). rv never sends a call twice.

| Situation | What the agent gets | What happened to the call |
| --- | --- | --- |
| Server did not start in time | `MCP server files is unavailable: it did not answer initialize within 60 s (its startTimeoutSeconds)` | not run; the server stays failed for the session |
| Call timed out | `MCP server files did not answer tool write_file within 300 s; rv stopped waiting. The call may still have run, so check before calling it again.` | rv asks the server to cancel; it cannot make it stop |
| Call hit its total limit | `MCP server files did not finish tool write_file within its total limit of 3000 s; rv stopped waiting. …` | as above |
| Server exited mid-call | `MCP server files exited before answering tool write_file. The call may have run, so check before calling it again.` | may have run |
| Call while it restarts | `MCP server files is unavailable: process exited; rv is restarting it. The call was not run; try it again in a few seconds.` | not run |
| Tool gone after restart | `Unknown tool: write_file. MCP server files did not list it after rv restarted it; the call was not run.` (code `-32602`) | not run |
| Restart limit reached | `MCP server files is unavailable: it went away again after 5 restarts within 10 minutes, so rv stopped restarting it; restart the MCP client to start it again` | not run |
| Policy denies | `rv policy denies files tool delete_all. Do not retry; ask the user if you need it.` (a tool error) | not run |
| Prompt declined | `The user declined tickets tool create_ticket in rv's approval prompt. Do not retry unless the user asks.` | not run |
| Audit log unwritable | `rv could not write the audit record for files tool read_file; the call was not run` | not run |
| 64 calls in flight to one remote | `MCP server tickets already has 64 calls in flight, the most rv sends a remote server at once; the call was not run. Try it again once one of them has finished.` | not run |
| about 160 requests in flight to one remote | `MCP server tickets has too many requests in flight; tool search_tickets was not run. Try it again once some have finished.` (an approved call adds ` Its approval was used up, so it must be approved again.`) | not run; an approved call's audit row is declined, keeping its approval id |

### Crashes and restarts

A server that was ready and then goes away is started again. "Goes away"
means it exits, ends its HTTP session (404), loses its connection under a
request, stops reading its input, or does not answer rv's `ping` within
10 s after one of its calls timed out. A server that handles one request
at a time cannot answer that ping while it is still busy with a slow call,
so it is stopped too and what it was running is cut off.

- It is restarted after 1, 2, 4, 8, then 16 s, **at most 5 times in any
  10 minutes**; after that it stays failed until the client restarts
  `rv mcp serve`. The window slides, so a server that dies every two
  minutes or so is restarted for as long as serve runs, and its secrets
  are resolved again each time (which can mean a provider unlock prompt
  each time).
- A server that never became ready is not restarted.
- A restart must start and answer `initialize` within the server's
  `startTimeoutSeconds`, counted once rv has reaped its last process (rv's
  own wait for that, up to 7 s, does not use it up), and its listing must
  be complete within 2 minutes; otherwise the try counts toward the five.
- A restart uses the `mcp.json` serve verified when it started, not the
  file on disk now. The restarted server is listed again before any call
  reaches it: a changed tool asks again, an approval for the old
  definition does not carry over, and only tools that server lists again
  can be called.
- The client gets `notifications/tools/list_changed` when the server goes
  and when it is back.

Serve's stderr shows each step:

```text
rv mcp: MCP server files is gone (process exited); restarting it in 1 s
rv mcp: MCP server files is back
```

### Limits per remote server

Each remote server has its own limits: at most **64 calls** and about
**160 requests of any kind** (calls, cancels, listings, pings,
notifications) in flight; a 401 retry or a legacy SSE server's first
messages can pass the 160 briefly. On Linux each request is a
connection, so several saturated remotes add up. Past either limit, rv
does not send the request: a call ends not run (the messages above; an
approved call's approval is used up, so it must be approved again), a
listing page fails, and a notification is dropped with a line on stderr
(a cancel still closes the call it names). Nothing already in flight is
touched. rv's own ping always goes out (one at a time), so a full remote
that stopped answering is still found hung. A notification's (or
reply's) POST is let go at most 30 s after it is sent and 5 s after its
response starts, on rv's own timer (a normal response ends first and is
never cut), and a call's event-stream reply is closed once its answer is
in, so neither holds a place. A remote
that has more than 128 MiB of its output waiting for the gateway is
stopped and restarted. A streamable HTTP answer over 64 MiB ends only the
call it answers.

## Stopping serve

Serve ends when the client closes its input. It also catches SIGINT,
SIGTERM and SIGHUP (a terminal's Ctrl-C, a closed terminal, a host's
process-group kill) and stops its servers itself: each server's input is
closed and it has 2 s to exit on its own, then SIGTERM goes to its
process group, and SIGKILL 1 s later if it is still running. A second
signal kills what is left at once. A signal while serve is still
planning its servers (a secret provider's unlock prompt, say) ends serve
at once, with no server started. Serve then exits with 128 plus the
signal; it exits 1 if the client stopped reading for 30 s. Each call
still in flight gets a last audit record ("gateway stopped; the call may
still have run"). A server rv stops while serving (hung, or not reading
its input) gets SIGTERM, then SIGKILL 2 s later.

What a server started in a session of its own (`setsid`) or outside rv
(the container of a `docker run` server) is not reached by those signals.

## Useful commands

```bash
rv mcp list
```

```bash
rv mcp check
```

```bash
rv audit --kind mcp.call --since 24h
```

## Full behaviour reference

The complete rules for how `rv mcp serve` starts, times out, restarts and
stops servers, moved here from the project README.

`rv mcp serve` puts every MCP server behind one
gateway with per-tool allow/ask/deny, human approval for `ask`, and
a full audit trail. `rv mcp check` fails if any server bypasses rv.
A server that does not answer `initialize` within its
`"startTimeoutSeconds"` in mcp.json (1 to 600, default 60), or answers it
with an error, is stopped and fails for the session; until every server
has settled, every `tools/list` and `tools/call` waits, so one slow
server's start limit holds back every tool. When a server leaves a
`tools/list` page unanswered for 30 s (not configurable), the listing
ends with the pages it already returned; a `tools/call` unanswered for the server's
`"callTimeoutSeconds"` in mcp.json (1 to 86400, default 300; each
progress notification for the call restarts it) fails with an error
and is never sent again: rv asks the server to cancel and stops
waiting; it cannot make the server stop. Progress cannot
keep a call open past 10 times its `"callTimeoutSeconds"` in all
(50 minutes by default); a tool that legitimately runs longer needs a
larger `"callTimeoutSeconds"`. These limits run on a clock that stops
while the machine sleeps and ignores changes to the time of day.
Stopping a local server sends SIGTERM, then SIGKILL 2 s later if it is
still running. Each local server runs as the leader of its own process
group and both go to the whole group, while its leader is not yet
reaped, so what it started in a session of its own (`setsid`), or
outside rv (the container of a `docker run` server), is not stopped by
them. A terminal's Ctrl-C or a host's process-group kill reaches
serve, not the servers: every `rv mcp serve` catches SIGINT, SIGTERM
and SIGHUP and stops its servers itself (a second signal kills them at
once). A server starts with every signal at its default, even one rv
inherited ignored; it cannot `setsid()` itself (its children can); and
a launcher that starts the real server and exits counts as the server
exiting. On Linux a server inherits only descriptors 0, 1 and 2.
A server that was ready and then goes away (it exits, ends its
session, loses its connection, stops reading its input, or does not
answer rv's `ping` within 10 s after a call timed out, which a server
that handles one request at a time cannot do while busy with a slow
call, so whatever it was running is cut off) is started again after 1,
2, 4, 8, then 16 s, at most 5 times in any 10 minutes, then stays
failed. The 10 minutes slide: a server that goes away every two minutes
or so is restarted for as long as serve runs, its secrets resolved
again each time. One that was never ready is not restarted. A restart
must start and answer `initialize` within its `"startTimeoutSeconds"`
(counted once rv has reaped its last process), or it counts toward
that cap. It is started from the mcp.json serve verified at start and
listed again before any call reaches it: a changed tool asks, an
approval for the old definition does not carry over, and only tools
that server lists again can be called (others are refused and
audited). The client is told its tools changed. A call in flight is
never sent again: it fails saying it may have run, and a call made
while the server is coming back is refused at once; a prompt accepted
then, or one the client cancels, is audited as declined. An answer a
server wrote just before it exited that rv has not read 1 s later is
dropped, and its call counts as may have run. On Linux each POST to a
remote server goes on a connection of its own, since libcurl would
send a request again when a kept-alive connection drops before its
answer. A remote server is never slowed down: once more than 128 MiB
of what it sent waits for the gateway, rv stops it (and restarts it as
above). Each remote server has at most 64 calls, and about 160
requests of any kind, in flight (a retry or a legacy stream's first
messages can pass it briefly); past that a request is not sent (a call
ends not run, and an approved call's approval is used up), though rv's
own ping always goes out. A signal
while serve plans its servers (a secret provider's
unlock prompt, say) ends serve at once. A client that takes nothing rv
writes for 30 s ends `rv mcp serve` with exit status 1 (on a blocking
pipe a client must take at least 1 MiB per 30 s, about 35 KiB/s).
Each `rv mcp serve` process also warns once at start, on stderr and in
the audit log, when host configs bypass the gateway, run a server
mcp.json blocks, or hold unreviewed servers (a host set up by
`rv mcp setup` runs one serve per server).
Tool definitions are pinned only by `rv mcp trust`, which shows every
field it pins: a tool that is new or changed since you trusted it
always asks and reaches the agent as its name, rv's marker saying it
is not trusted and an empty object schema, nothing else.
A tool whose name is longer than 64 bytes or uses any character
outside `A-Z a-z 0-9 _ . -` (a `/` or `:`, say) is hidden and cannot be
called, pinned or not; `rv mcp serve` names one such tool per server
on stderr. Start
your MCP host once so `rv mcp serve` queues the tools, run
`rv mcp trust`, then restart the host (a running serve keeps the pins
it started with). Tool result text is forwarded byte for byte;
rendering it safely is the MCP host's job. Keys that differ only by
Unicode normalization (NFC/NFD) count as duplicates, so such a message
is dropped.
*Platform support:* gateway trust and approvals need a key custodian
the agent cannot read. On macOS that is RVApprovals.app. On Linux it is
a system service you install once with `sudo rv mcp custodian install`,
run from a copy of rv that only root can write (systemd and PAM; see
[the custodian's threat model](../security/mcp-linux-custodian.md)):
signing then asks for your login password at your terminal. Without a
custodian rv's signing key is a file any process running as you can
read: mcp.json is never trusted, `rv mcp serve` launches no servers,
and `rv mcp trust` and `rv mcp approve` refuse. The MCP server sandbox
is Seatbelt on macOS and, on Linux 6.7 or later, Landlock with a
seccomp socket filter
([what it closes and what it leaves](../security/mcp-linux-sandbox.md)).
Where a host has a sandbox every local server needs a `sandbox` entry
and runs in it. Where it has none (an older Linux kernel), servers that
ask for one, or that an organization policy with `requireSandbox`
covers, are refused rather than run uncaged; a server with no `sandbox`
entry runs uncaged with a warning.
