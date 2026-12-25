# Spike 3.0: agent logins held by rv, through the gateway

Status: desk spike, Dec 8 2026. No live sign-in was run from this
environment; every "verify" line below is a one-command check for a Mac
with the CLI installed. Plan pieces: 3.0 to 3.6 of the box-first plan.

Claude update, Dec 10 2026: rv no longer holds the Claude login. Chris
chose Claude's own sign-in inside the box after re-reading Anthropic's
legal and compliance page ("developers may not collect, store, or
intermediate Claude.ai credentials or session tokens"; the same page allows
"an end user signing in to the unmodified Claude Code binary ... including
where a platform hosts Claude Code"). What replaced the setup-token design
is in "Claude Code: sign-in inside the box" below; the setup-token section
stays as the record of the earlier design. Codex and Antigravity are
unchanged.

## The shape every agent must fit

The box gets two things per login, never the token:

1. a placeholder `<prefix>rvph_<32 hex>` where the CLI reads its credential
   (an environment variable, or a file in the box home), and
2. a base URL pointing at rv's gateway, `http://127.0.0.1:<port>/s/<NAME>`,
   relayed into the VM's loopback.

The gateway swaps the placeholder for the real value only toward the
binding's upstream origin, only from the runtime the placeholder was leased
to, and scrubs the value from responses (`SecretGateway`). Refresh happens
host-side (`OAuthTokenMinter`, `SecretRefreshPolicy`), never in the box.

A CLI fits when (a) it reads its credential from somewhere rv can put a
placeholder, (b) it sends inference to a host it lets us override, and
(c) it does not need to talk to an auth host from inside the box.

## Claude Code: sign-in inside the box (current, Dec 10 2026)

- Claude Code runs its own `/login` inside the Linux micro-VM. rv runs no
  Claude sign-in, takes no token, stores nothing in its key store for
  Claude, leases nothing and swaps nothing. `rv login connect claude`
  refuses with one line saying so.
- Every box session gets `CLAUDE_SECURESTORAGE_CONFIG_DIR=/rv/claude-login`
  (`BoxClaudeLogin`). On Linux Claude Code keeps `.credentials.json` there
  (checked with Claude Code 2.1.332: `claude auth status` reads the file
  from that folder and nowhere else).
- `/rv/claude-login` is a virtiofs share of one Mac folder,
  `~/.config/rv/microvm/claude-login` (0700, owned by the user, checked by
  `lstat` before each boot). Every project's box mounts the same folder, so
  one sign-in serves every box on the Mac; history, settings and the rest
  of the home stay per project on the home disk.
- Linux, Dec 25 2026: the same folder and the same rules. Firecracker has no
  virtiofs, so rv serves the folder over vsock and the guest mounts it as
  FUSE (`FolderShare`; docs/security/linux-firecracker.md).
- rv on the Mac only `lstat`s `.credentials.json` (to print "Claude will ask
  you to sign in, once") and unlinks it on `rv login logout claude`. It
  never opens it.
- Sign-in and refresh hosts: `claude.ai`, `platform.claude.com` (token
  exchange) and `api.anthropic.com`, all through rv's egress proxy.
  `claude.com` joined `KnownDeveloperHosts`.
- A token an earlier rv kept (`CLAUDE_CODE_OAUTH_TOKEN` with rv's
  "Claude Code (subscription) login" description) is removed on the next
  `rv claude` and on `rv login logout claude`; one with any other
  description is the user's and stays.
- Limits: the cage (Mac-only projects) has no shared folder, so Claude asks
  there per box. The real login is readable inside the box, like on any
  machine where Claude Code runs. Remote Control and claude.ai connectors
  work again, since it is a normal `/login`.
- Verify on a Mac: sign in once in project A, quit, `rv claude` in project B
  starts signed in; two boxes open at once both keep working past a token
  refresh; `rv login logout claude` signs both out.

## Claude Code (earlier design, superseded): fits, with one gap to verify

| Question | Answer | Source |
|---|---|---|
| Where does the box read the login? | `CLAUDE_CODE_OAUTH_TOKEN`, a one-year OAuth token printed by `claude setup-token`. "It does not save the token anywhere." | [authentication][cc-auth], "Generate a long-lived token" |
| Plan needed | Pro, Max, Ultra, Team or Enterprise. Can't start Remote Control or fetch claude.ai connectors; local MCP servers work. | same |
| Precedence | Below `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY` and `apiKeyHelper`, above `/login` credentials. So the box must carry none of the first three. | [authentication][cc-auth], "Authentication precedence" |
| Header | `Authorization: Bearer <token>` (OAuth), which the gateway's `header` surface already swaps. | [Aperture passthrough][aperture]: "forwards whichever credential the client sends, including a Bearer OAuth token" |
| Base URL | `ANTHROPIC_BASE_URL` routes inference; Aperture documents subscriptions working through it. "Claude Code sends sign-in and token refresh requests straight to Anthropic, bypassing `ANTHROPIC_BASE_URL`." | [Aperture passthrough][aperture] |
| Refresh | None in the box: the setup token does not refresh. rv tracks its end date and asks for a new sign-in before it lapses. | [authentication][cc-auth] |
| `--bare` | Does not read `CLAUDE_CODE_OAUTH_TOKEN`. rv must not add `--bare`. | same |

Gap: anything Claude Code sends straight to `api.anthropic.com` (not via
the base URL) carries the placeholder through the egress proxy and gets a
401. With a setup token there is no refresh call, so the expected loss is
small (account/usage lookups). Verify on a Mac:

```sh
CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-rvph_00000000000000000000000000000000 \
ANTHROPIC_BASE_URL=http://127.0.0.1:9/s/CLAUDE_CODE_OAUTH_TOKEN claude -p hi --debug
```

and read which hosts it dials. If a needed call goes direct, the fallback
is the plan's "swap inside TLS for the provider's hosts only".

Decision for rv: `rv login connect claude` (and the first `rv claude`)
runs the official `claude setup-token` in the user's terminal and takes the
token it prints at a hidden prompt. rv never reads the Keychain entry or
`~/.claude/.credentials.json` that `/login` writes: that is the user's own
session and stays theirs (3.3).

## Codex: fits technically; OpenAI's terms need Chris's call

| Question | Answer | Source |
|---|---|---|
| Where is the login? | `auth.json` under `CODEX_HOME` (default `~/.codex`) when `cli_auth_credentials_store = "file"`; also `keyring`, `auto`, `ephemeral`. | [Codex auth][codex-auth] |
| Fields | `auth_mode` (`"chatgpt"`), `last_refresh`, `tokens.{access_token,id_token,refresh_token}`. | [CI/CD auth][codex-ci] |
| Refresh | "if `last_refresh` is older than about 8 days, Codex refreshes the token bundle before the run continues"; also refresh-and-retry on a 401. | [CI/CD auth][codex-ci] |
| Sharing | "Use one `auth.json` per runner or per serialized workflow stream. Do not share the same file across concurrent jobs or multiple machines." | [CI/CD auth][codex-ci] |
| Base URL | A custom provider with `base_url` and `requires_openai_auth = true` uses the ChatGPT sign-in; "useful when you access OpenAI models through an LLM proxy server". `openai_base_url` is ignored in a project-local config, so it goes in the box's `~/.codex/config.toml`. | [Codex auth][codex-auth], [advanced config][codex-adv] |
| Hosts | Inference with a ChatGPT login goes to `chatgpt.com/backend-api/codex`; refresh to `auth.openai.com/oauth/token` with Codex's public client id. Read from third-party clients, not OpenAI docs: verify. | [appam auth.rs][appam] |

How it fits: rv runs the official `codex login` once with `CODEX_HOME`
set to an rv-owned folder (`~/.config/rv/logins/codex`) and file storage,
moves the refresh token into rv's key store, and deletes that file. That
is rv's own session: the user's `~/.codex/auth.json` is never read, so
neither copy signs the other out (review finding 12). The box gets an
`auth.json` whose access and refresh tokens are placeholders,
`last_refresh` set to launch time (so Codex does not refresh for 8 days),
and an unsigned `id_token` carrying only the account id and plan claims
Codex reads. A refresh the box attempts anyway carries only a placeholder
and fails harmlessly; rv refreshes outside.

Verify on a Mac:

1. Codex accepts an unsigned `id_token` (it reads claims, it should not
   need the signature).
2. A custom provider with `requires_openai_auth = true` sends
   `Authorization: Bearer <access_token>` and `chatgpt-account-id` to our
   base URL.
3. `auth.openai.com/oauth/token` answers a form-encoded refresh with
   `token_type: "bearer"`. `OAuthTokenMinter` refuses an answer without
   it; if OpenAI omits it, the minter needs a per-source opt-out. Codex
   itself sends JSON, so the form body is the other thing to check.

Terms (OpenAI): the [Sign in with ChatGPT terms][siwc] (effective Nov 4,
2026) govern apps that integrate ChatGPT sign-in. They require persistent
token storage to be "local and under the user's control", requests to
"originate from the user's local runtime or a remote runtime only that user
controls", and forbid "Pooling, transferring, reselling, gifting, or
sharing ChatGPT plan usage or Authentication Tokens". rv on the user's Mac,
keeping the token in the user's Keychain and spending it only for the
user's own Codex, fits the storage and runtime rules as read. Two points
are not covered by any OpenAI text found: whether rv refreshing with
Codex's own client id counts as using Codex's app identity ("Use your app's
own name during sign-in"), and whether these terms apply at all when the
sign-in is Codex's own flow, run by the official binary. OpenAI's own
guidance is that "the right way to authenticate automation is with an API
key." Recommendation: ship the API-key path for Codex now (placeholder
plus base URL, no terms question), and put the ChatGPT-login path behind
Chris's decision with the same lawyer.

## Antigravity CLI (`agy`): API key only, until Google says otherwise

| Question | Answer | Source |
|---|---|---|
| Google sign-in | Token profile in the OS keyring (Keychain, Secret Service, Credential Manager); no file fallback described. Headless: prints a URL, takes a pasted code. | [agy install][agy] |
| API key | Set `modelProvider` to `gemini` in `~/.gemini/antigravity-cli/settings.json` and export `GEMINI_API_KEY`. "Only setting a `GEMINI_API_KEY` environment variable on its own has no effect." It does not load `.env` files. | [agy install][agy] |
| Base URL | "To send model requests to a different Gemini-compatible endpoint, set the `GOOGLE_GEMINI_BASE_URL` environment variable." | [agy install][agy] |
| Header | Gemini API keys travel in `x-goog-api-key`, a header the gateway swaps. | Gemini API |

Terms (Google): the revised Antigravity terms, section 6 (reported Dec 2,
2026), allow running the unmodified harness headless and from a third-party
interface, and ban using "entitlements or credentials (such as OAuth
tokens) provided by the Antigravity service" in third-party software
outside the official runtime, modifying or bypassing the runtime, and using
the harness as a model proxy ([InfoWorld][infoworld]). rv holding the
Antigravity OAuth token and swapping it at a gateway is the use the terms
name. Recommendation: `agy` boxes ship with the Gemini API key path
(placeholder plus `GOOGLE_GEMINI_BASE_URL`, settings file staged). The
subscription sign-in would have to happen inside the box, in agy's own
keyring, which the box does not have today. Decision for Chris.

## What 3.1 to 3.6 build from this

| Piece | Built on this page's answer |
|---|---|
| 3.1 | `rv login connect claude|codex|agy`: official sign-in in the user's terminal, value into rv's key store. The first `rv box <agent>` with no login held offers the same flow. |
| 3.2 | Provider profiles `claude-login`, `codex-chatgpt`, `gemini`; the swap is pinned to each provider's own host. |
| 3.3 | rv never imports `~/.claude`, `~/.codex/auth.json` or agy's keyring entry; its sessions are its own and only it refreshes them. |
| 3.4 | `github:git` placeholder, path-scoped to this project's remote; ssh remotes rewritten to https. |
| 3.5 | Canary: a real-looking token never appears in staged box files, guest environment, or helper argv. |
| 3.6 | Box home staging of identity, agent settings, memory files, skills and MCP config, minus credentials and rv's own files. |

[cc-auth]: https://code.claude.com/docs/en/authentication
[aperture]: https://tailscale.com/docs/aperture/how-to/use-passthrough-mode/claude-subscriptions.md
[codex-auth]: https://learn.chatgpt.com/codex/auth
[codex-ci]: https://learn.chatgpt.com/docs/auth/ci-cd-auth
[codex-adv]: https://learn.chatgpt.com/docs/config-file/config-advanced.md
[appam]: https://docs.rs/crate/appam/latest/source/src/llm/openai_codex/auth.rs
[siwc]: https://openai.com/policies/sign-in-with-chatgpt-terms/
[agy]: https://antigravity.google/docs/install.md
[infoworld]: https://infoworld.com/article/4255695/google-limits-antigravity-bans-to-the-coding-tool-spells-out-banned-agent-setups.html
