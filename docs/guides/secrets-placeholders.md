# Secrets placeholders

With rv, an agent, a script or an MCP server can call an API without ever
holding the API key. It holds a **placeholder**, a per-launch stand-in
such as `sk-rvph_161db642…`, and a base URL pointing at rv's gateway on
`127.0.0.1`. When a request leaves through the gateway, rv swaps the
placeholder for the real value, sends the request on to the one upstream
the secret allows, and removes the real value from anything that comes
back.

How this was checked: `rv secrets`, `rv run` and their refusals were run
on Linux, including the repository's end-to-end test
(`Scripts/linux-rv-run-e2e.sh`, 13 of 13 passed: real HTTPS upstream,
placeholder swapped, value never in the environment, placeholder refused
from outside the command), and so were placeholders for MCP servers
(`Scripts/linux-custodian-e2e.sh` with its proofs). Keys a cloud platform
adds were run against a stand-in for the platform, in the first script; no
real platform was tried. Storing a value in the Keychain (macOS) was taken
from the source and not run.

## 1. Store a secret

```text
rv secrets add <name> [--gateway <url> --base-url-env <var> | --provider <id> | --environment]
                     [--allow <rule>]... [--surface header|query|path]... [--placeholder-prefix <p>]
                     [--expires <date>|none] [--refresh <interval>|none] [--resource-profile <id>]
```

`<name>` is the environment variable the program reads. The value is read
from a hidden prompt, or from stdin when you pipe it. Values are 1 byte to
16 KiB with no NUL bytes. The value goes into the Keychain (macOS,
service `rv.secrets`) or the Secret Service keyring through `secret-tool`
(Linux); the definition goes into `~/.config/rv/secrets.json`, which holds
no values.

**A well-known name needs no flags.** `OPENAI_API_KEY`,
`ANTHROPIC_API_KEY`, `GITHUB_TOKEN`, `GH_TOKEN`, `STRIPE_SECRET_KEY` and
`VERCEL_TOKEN` get a curated upstream and least-privilege rules:

| Name | Upstream | Allowed by default |
| --- | --- | --- |
| `OPENAI_API_KEY` | `https://api.openai.com/v1` | `GET,POST /v1/**` |
| `ANTHROPIC_API_KEY` | `https://api.anthropic.com` | `GET,POST /v1/**` |
| `GITHUB_TOKEN`, `GH_TOKEN` | `https://api.github.com` | `github-read` (no GraphQL, so most `gh` subcommands need `--allow "POST /graphql"` too) |
| `STRIPE_SECRET_KEY` | `https://api.stripe.com` | `read-only` |
| `VERCEL_TOKEN` | `https://api.vercel.com` | `read-only` |

```bash
rv secrets add OPENAI_API_KEY
```

That writes this definition (captured from a run; note no value):

```json
{
  "name": "OPENAI_API_KEY",
  "source": {"keychain": {"service": "rv.secrets", "account": "OPENAI_API_KEY"}},
  "delivery": {"gateway": {
    "upstream": "https://api.openai.com/v1",
    "baseURLEnv": "OPENAI_BASE_URL",
    "placeholderPrefix": "sk-",
    "allow": [{"methods": ["GET", "POST"], "path": "/v1/**"}]
  }}
}
```

**Any other name needs a delivery**, or rv refuses:

```text
rv secrets set: ACME_API_KEY is new: pass --gateway URL --base-url-env VAR, or --environment
```

```bash
rv secrets add ACME_API_KEY --gateway https://api.acme.example --base-url-env ACME_BASE_URL --allow read-only
```

Or use a shipped provider profile (`rv secrets providers` lists them:
anthropic, openai, openrouter, github, vercel, stripe, npm, pypi);
`--allow` and `--surface` may only narrow a profile:

```bash
rv secrets add GITHUB_TOKEN --provider github
```

The flags that shape a gateway secret:

| Flag | Meaning |
| --- | --- |
| `--allow` | Methods and paths the placeholder may be spent on: a preset (`read-only`, `github-clone`, `github-read`, `github-push`) or `"GET,HEAD /repos/**"`. Repeatable. Without any rule (and no curated default) any method and path is allowed, and rv prints a note saying so. |
| `--surface` | Where in a request the placeholder may be swapped: `header` (default), `query`, `path`. A placeholder anywhere else, or twice on one surface, is refused with `403`. The body is never a surface. |
| `--placeholder-prefix` | Kept on the front of the placeholder, for SDKs that check a key's format (`sk-`). |
| `--expires` | `2026-12-31` or `2026-12-31T18:00:00Z`; past it launches fail and the gateway refuses. |
| `--refresh` | Re-read the value from its store this often in running sessions (`15m`, minimum `1m`). |
| `--environment` | Put the real value in the environment instead. Weaker; `rv run` refuses such secrets. |

`--allow`, `--surface` and the delivery apply only when the secret is
first defined. To change them later, edit `secrets.json`. Running
`rv secrets add NAME` again for an existing secret stores a new value,
which running gateway sessions use from their next request. So does
running the command that defined it again with the same flags; with
different flags it is refused.

Values can also come from 1Password, Vault, AWS Secrets Manager, GCP,
Azure, Infisical or Bitwarden, or an OAuth token minted by rv: write the
`source` in `secrets.json` by hand (`rv help secrets` lists the source
kinds). On Linux the Keychain-backed sources (`rv secrets add`,
`rv auth login`) need `secret-tool`; without it:

```text
✕ Could not store OPENAI_API_KEY (no secret store: rv keeps values in the Secret Service through secret-tool; install libsecret-tools and a keyring such as gnome-keyring); its definition was saved to secrets.json, but the value you gave was not stored: once the Secret Service keyring is available, run this command again or `rv secrets add OPENAI_API_KEY` to store it.
```

### When your cloud platform adds the key

Most servers and containers have no keyring, so rv can store no value
there. Many cloud platforms for agents don't want you to: they keep your
key outside the machine and add it to its requests on their way out. rv
works with that. The key is then in no file, variable or program on the
machine, rv included, and rv's own rules still hold: which paths, which
program, a record of every request.

Set the key up at your platform for the API's host. Then tell rv:

| Your platform | Tell rv |
| --- | --- |
| writes the key over a header of every request to that host (Vercel Sandbox, Docker Sandboxes, E2B, LangSmith) | `--from platform://` |
| gives the machine a stand-in in a variable, and swaps it on the way out (Claude Managed Agents, Docker's and E2B's custom secrets) | `--from platform://VARIABLE` |

```bash
rv secrets add OPENAI_API_KEY --from platform://
```

rv asks for you, as `rv secrets add` does, and then makes one harmless
request to the API, if it knows one. The API's answer is what shows that
the platform adds the key:

```text
✓ OPENAI_API_KEY stays with your platform · checked live (200)
  sends to api.openai.com · GET,POST /v1/**
```

An image has nobody to ask. Put the definition in its
`~/.config/rv/secrets.json` (mode 0600) instead, where an agent's edits
are refused:

```json
{"version": 1, "secrets": [{
  "name": "OPENAI_API_KEY",
  "source": {"platform": {}},
  "delivery": {"gateway": {
    "upstream": "https://api.openai.com/v1",
    "baseURLEnv": "OPENAI_BASE_URL",
    "placeholderPrefix": "sk-",
    "allow": [{"methods": ["GET", "POST"], "path": "/v1/**"}]
  }}
}]}
```

For the second kind the source is `{"platform": {"variable": "VARIABLE"}}`.
`rv run --secret OPENAI_API_KEY -- codex` and an MCP server's
`placeholders` then work as below. rv sends the word
`rv-platform-adds-this-key`, or the platform's stand-in, where the key
goes. If the API refuses it, the program gets `502` and a line that says to
set the key up at the platform.

What to know:

- **rv's rules hold only for programs that must go through rv.** The
  platform adds the key to any request that leaves the machine for that
  host. A program that can get out by itself (`rv run` is not a sandbox)
  gets the key added without rv. An MCP server's sandbox can't, unless
  you list the API's host in its `sandbox.hosts`. A box can: public HTTPS is
  open to it.
- rv can't take the key out of an answer that repeats it, because rv
  doesn't know it. It takes out the platform's stand-in.
- rv trusts the certificates the system trusts. A platform that answers
  for the API itself must have its own in the system's bundle.
- Only gateway delivery works: rv has no value for a variable, an MCP
  server's `secrets` or a header of `rv audit forward`.

Check what you have:

```bash
rv secrets list
```

```text
EXAMPLE_API_KEY  host $EXAMPLE_REAL_KEY  gateway → api.example.com via $EXAMPLE_BASE_URL  profiles: -  surfaces: header  allow: read-only
```

```bash
rv secrets check
```

```text
ok    EXAMPLE_API_KEY  fingerprint 24ee62e4197a514c  host $EXAMPLE_REAL_KEY
```

`check` reads each value from its store and prints a fingerprint, never
the value. `rv secrets remove NAME` deletes the definition and the
rv-stored value.

## 2. Run a command with placeholders: `rv run`

```text
rv run --secret <name> [--secret <name>]... -- <command> [args...]
rv run --all -- <command> [args...]
```

```bash
rv run --secret OPENAI_API_KEY -- codex
```

```bash
rv run --all -- claude
```

`--all` takes every secret that can be a placeholder and names on stderr
the ones it skips (environment-delivered ones, and ones limited to an
agent with `agents`). Everything after `--` is the command, `--help`
included.

### What the command sees

A run with a test secret, captured on Linux (the real value was in the
parent shell as `EXAMPLE_REAL_KEY`, and a copy of it inside `COPY_OF_IT`):

```text
rv run: removed COPY_OF_IT, EXAMPLE_REAL_KEY from the command's environment: each held or contained a selected secret's real value
rv run: EXAMPLE_API_KEY staged as placeholders for this command only. Not a sandbox: see `rv help run`.
EXAMPLE_BASE_URL=http://127.0.0.1:35027/s/EXAMPLE_API_KEY
EXAMPLE_API_KEY=ex-rvph_161db642c2cb04feb42bf78aae3d1bd7
```

So the command gets:

- the secret's variable set to a **placeholder**, made for this launch
  only;
- the base URL variable set to rv's gateway, `http://127.0.0.1:<port>/s/<NAME>`.
  Most SDKs read a base URL variable (`OPENAI_BASE_URL`); a client that
  does not must be pointed at it;
- your environment otherwise, minus: every variable the selected secrets
  set, the variable a `hostEnvironment` or `platform` source is read
  from, any variable whose value is
  a selected secret's real value or contains one 12 bytes or longer
  (`Bearer <token>`, a URL with the password in it), and `VAULT_TOKEN`
  when a selected secret comes from Vault. Removed names are listed on
  stderr. When it names a proxy for plain HTTP (`HTTP_PROXY`,
  `ALL_PROXY`), rv adds `127.0.0.1` to `NO_PROXY`, so that the program
  asks rv's gateway and not the proxy.

The command starts suspended, its placeholders are bound to its process
tree, and only then does it run. It gets the terminal when rv holds it
alone; SIGINT, SIGQUIT, SIGTERM and SIGHUP sent to rv are passed to it.
When it exits, rv revokes the placeholders, stops the gateway and kills
what is left of its process group.

Exit status: the command's own, or 128+N if signal N ended it. rv's own
codes: **125** rv refused and the command never started, **126** it could
not be started, **127** not found. For example:

```text
rv run: no secrets selected; pass --secret NAME (repeatable) or --all
rv run: secret NOPE is not defined in secrets.json
rv run: secret OPENAI_API_KEY: not found: keychain item rv.secrets / OPENAI_API_KEY
```

### How the swap works

1. The command sends its request to the base URL with the placeholder
   where the key goes (`Authorization: Bearer sk-rvph_…`).
2. The gateway checks the connection comes from the command or a process
   it started (on Linux by reading `/proc`), that the request matches the
   secret's `allow` rules, and that the placeholder sits only on allowed
   surfaces.
3. It replaces the placeholder with the real value and sends the request
   to the secret's `upstream`, over HTTPS, and nowhere else.
4. In the answer, an echoed real value (raw, percent-encoded or
   JSON-escaped) is turned back into the placeholder; base64 of it
   becomes `[rv:redacted]`; a compressed answer is refused with `502`.

What the program gets back when the gateway refuses:

| Status | Why |
| --- | --- |
| `403` | The placeholder came from a process outside the command's tree, the request is outside the `allow` rules, the placeholder is on a surface the secret does not allow, or it appears twice. |
| `400` | With `allow` rules, a path an upstream could read differently (`%2f`, `..`, `//`, …). |
| `502` | The upstream answered `401` (the stored value was rejected; no challenge is passed on), or answered compressed. Update the value with `rv secrets add`. |
| `408` | The client was too slow to send its request. |
| `503 gateway busy` | Too many connections at once. |

Each use is recorded as `secret.use` in the audit log, and each refusal
by the secret's own policy as `secret.misuse` (see [the audit
log](audit-log.md)).

## 3. Give an MCP server placeholders

A local MCP server in `~/.config/rv/mcp.json` normally gets the **real**
value of each secret in its `secrets` map, as an environment variable
(a `${secret:NAME}` in its arguments turns it off). To hand it a placeholder instead, list the secret under
`placeholders`:

```json
{
  "name": "llm-tools",
  "command": "llm-mcp",
  "placeholders": ["OPENAI_API_KEY"],
  "sandbox": {"network": false, "hosts": ["api.openai.com"]}
}
```

Rules, from the source:

- The server must have an enforced `sandbox` with `network` false
  (giving `sandbox.hosts` sets that for you). On Linux that needs a
  kernel rv can cage on (6.7 or newer), as every sandboxed server does.
- Local (`command`) servers only; a remote server with `placeholders` is
  rejected. A secret goes to a server one way: listing it both in
  `placeholders` and in `secrets` or `args` is rejected.
- Each listed secret must be in `secrets.json`, with gateway or
  `awsSigV4` delivery, an `https` upstream, no `agents`
  filter, no `approve` rules, and a source other than `hostEnvironment`.
  Otherwise that server is refused, with the reason on serve's stderr,
  and the other servers still start.
- `rv mcp trust` shows each placeholder, the variables it sets and the
  upstream its real value goes to, and signs nothing if `secrets.json`
  cannot be read or lacks a listed secret. `secrets.json` itself is not
  covered by the `mcp.json` signature, so once a server runs bound,
  `rv mcp serve` writes one stderr line per placeholder saying what it
  set and where the value goes. Read that line after you change
  `secrets.json`.
- A placeholder server is started suspended, bound, then resumed; only
  it and its live descendants can spend the placeholders, through
  serve's own gateway.

## App logins, once

`rv auth vercel login` imports the Vercel or
GitHub login you already have (CLI auth file, token variable, or
`gh auth token`; paste as fallback) into the Keychain as a gateway
secret, so agents use it through rv instead of logging in again.
On Linux rv keeps stored values in the Secret Service keyring (GNOME
Keyring, KWallet, KeePassXC) through `secret-tool` (package
`libsecret-tools`), which needs a session bus and an unlocked keyring;
the hook guard refuses an agent's own `secret-tool` and Secret Service
D-Bus calls, since that keyring has no per-app prompt.
`rv auth` / `check` report status and fingerprints, never values;
`rv auth <app> logout` removes it. Signing in and out are yours to run:
rv stops an agent that tries, as it does for `rv secrets set`.

## Vault addresses

A secret definition with an `address` is refused unless
`VAULT_ADDR` is set to the same origin: rv never sends your Vault token to a
server the environment does not name.

## What is protected and what is not

Protected:

- The real value is never in the program's environment, so it cannot
  print it, log it or paste it into a transcript.
- A placeholder is spent only from the process tree it was issued to,
  only toward its one upstream, only for requests the `allow` rules
  permit, and only while that program runs.
- Echoes of the value in answers are scrubbed.

Not protected:

- **`rv run` is not a sandbox.** The command runs as you, with your files
  and network. It can read anything your user can, which may include
  where the real value lives: a `.env` file, `~/.aws/credentials`, a
  signed-in password manager CLI, the keyring. It may be able to read its
  parent processes' environments, rv's included.
- Secrets you did not select pass through `rv run` unchanged.
- A process that leaves the command's tree in a way that reparents it can
  no longer spend the placeholders, but it is also not killed when the
  command exits.
- **An MCP server's cage does not stop it asking your keychain or a
  provider for the value itself** (the macOS cage allows Mach and XPC
  lookups). rv does not give it the value; it does not prevent every
  other way of getting it.
- `approve` rules (a human's yes per request) are refused outside a box or
  workspace: `rv run` refuses matching requests, and MCP placeholder
  servers with such rules are refused.

Limits you should know before relying on the gateway (details in
[Known limits](known-limits.md)):

- On **macOS** a `GET` or `HEAD` through the gateway can be sent to the
  upstream **up to three times**, credential included, when the upstream
  drops the connection before answering. macOS's networking library does
  this and has no setting to stop it. `POST`, `PUT`, `PATCH`, `DELETE` and
  `OPTIONS` are sent once, and on Linux every request is sent once.
- On **Linux** an answer **larger than 64 MiB** from an upstream faster
  than the gateway can forward it is **cut off**, without the chunked
  terminator, so the client sees an incomplete answer, never a complete
  one. On loopback a 256 MiB answer from an unthrottled upstream was cut
  after 32 MiB.
