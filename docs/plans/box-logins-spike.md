# Spike 3.0: agent logins held by rv, through the gateway

Status: desk spike, Dec 8 2026. No live sign-in was run from this
environment; every "verify" line below is a one-command check for a Mac
with the CLI installed. Plan pieces: 3.0 to 3.6 of the box-first plan.

Settled, not reopened here: rv holds Claude subscription logins (Chris,
with his lawyer's confirmation). This page answers the technical half for
Claude, and both halves (technical and terms) for Codex and Antigravity.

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

## Claude Code: fits, with one gap to verify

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
