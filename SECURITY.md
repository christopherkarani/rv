# Security Policy

rv is a fail-closed policy gate. A command that should be denied but is
allowed, a secret that reaches an agent, or a sandbox escape is a security
bug. Please report those privately.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting: open the
[Security tab](https://github.com/christopherkarani/rv/security) and choose
**Report a vulnerability**. Do not open a public issue or post details in
Discord.

Please include:

- the rv version (`rv --version`) and platform (macOS version or Linux distro)
- the host agent and hook involved, if any
- the smallest command, file path, or config that shows the problem
- what rv did and what it should have done

## Supported versions

Only the latest release gets security fixes. Upgrade by re-running the
installer.

| Version | Supported |
| ------- | --------- |
| 0.2.x (latest) | Yes |
| < 0.2 | No |

## Scope

In scope:

- gate bypasses: a destructive command or secret-file access that rv allows
- fail-open behavior: errors, malformed input, or corrupt config that
  produce `allow` instead of `deny` or `indeterminate`
- secret exposure: real secret bytes reaching an agent, a log, or the audit
  trail
- isolation escapes: Seatbelt, Landlock, egress proxy, or microVM boundaries
- forged or replayable allow-once codes, approvals, or audit entries

Out of scope:

- commands rv is not designed to gate (see the rule packs)
- attacks that require already running arbitrary code as your user outside
  any agent session
- denial of service against your own machine by your own user

## Release integrity

Every installer download is checked against the release's `SHA256SUMS`
before anything is unpacked. On macOS each binary must also carry a valid
Developer ID signature from rv's team (`release_team_id` in `install.sh`,
`5V273URY46`), and every one but the Swift runtime dylib must pass
Gatekeeper as notarized. Linux binaries carry no code signature, so the
release workflow signs `SHA256SUMS` with an SSH key (`ssh-keygen -Y sign`,
namespace `rv-release`) from the `RV_RELEASE_SSH_SIGNING_KEY` repository
secret and publishes `SHA256SUMS.sig`. The installer pins the public half
(`release_ssh_allowed_signers`) and refuses a release whose signature is
invalid, or missing unless `RV_INSTALL_ALLOW_UNSIGNED=1`. Another team's
signature is always refused; unsigned files only install with that
override. v0.2.2 is the first release signed both ways. To check a release
by hand:

```sh
printf '%s\n' "<release_ssh_allowed_signers from install.sh>" > allowed_signers
ssh-keygen -Y verify -f allowed_signers -I rv-release -n rv-release \
  -s SHA256SUMS.sig < SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```

Releases after v0.3.0 also carry GitHub build provenance (a Sigstore-signed
record of the workflow run and commit that built each file):

```sh
gh attestation verify rvd-darwin-arm64 --repo christopherkarani/rv
```

## Design notes

The threat model, boundary decisions, and audit evidence live in
[`docs/security`](docs/security).
