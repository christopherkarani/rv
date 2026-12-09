---
title: Admitted secret reads — no host-side secret read without admission
version: 1.0
date_created: 2026-12-10
owner: rv architecture run ad8a835f (candidate 01)
tags: [architecture, secrets, security, type-system]
---

# Introduction

CONTEXT.md says every path that reads a secret value to hand it on goes through `SecretRelease`, and that all definitions are admitted before any is read. In code this is a convention, not a property. `SecretResolver.resolve` and `.prefetch` are `public var` closures, so any module holding a resolver can read any source without admission. One caller already got the order wrong: `rv keep --from` read the vault and live-probed the key before checking the organization policy. That bug is fixed separately on branch `fix/keep-from-admit-before-read`. This spec makes "read without admission" fail to compile outside `RVIsolation`.

## 1. Purpose & Scope

In scope:
- Two host-side read entry points on `SecretRelease` that admit before resolving. One serves scan (`rv secrets scan`, hook run, leak keep, key scan targets); one serves `keep --from`.
- A narrow public reader for rv's own Keychain items (MCP OAuth token store).
- Moving `SecretResolver.resolve` and `.prefetch` to `internal` access.

Out of scope:
- `SecretResolver.version`. It reads a change marker, never a value, so it stays public (used by `KeysForget`).
- `SecretRefusal` → text wording. Research showed each mapping (launch lease, CLI check, header, stdio gateway) is written for a different audience on purpose, so it is not consolidated.
- `RuntimeResourceManifest.keychainEnvironment`. It is already inside `RVIsolation`, its `KeychainReader` is internal, and `profileKeychainRefusal` guards it before the call.
- `SecretGateway*` files. PR #704 touches `SecretGatewayProtocol`.

Audience: implementer and reviewer agents. Assumption: the keep --from ordering fix has merged to main before T2 starts.

## 2. Definitions

- **Admission**: the pure check run before any provider read. It covers an invalid organization policy (`ManagedPolicyState.invalidReason`) and the organization source rule (`SecretOrganizationRules`); for release targets it also covers gateway-only and expiry.
- **Host-side read**: reading a secret value into the rv process on the host for inspection (scan) or verification (keep --from), without delivering it to a cage, stdio server or header.
- **Owned Keychain item**: a Keychain item that rv itself writes and reads (the MCP OAuth token store, service `keychainService` in `MCPOAuth.swift`). It is not a user secret definition, so no organization source rule applies.
- **Resolver**: `SecretResolver` (`Sources/RVIsolation/SecretProviders.swift:61`), the effect port that reads provider values.

## 3. Requirements, Constraints & Guidelines

- **REQ-001**: `SecretRelease` gains `public func scanValues(_ definition: SecretDefinition) -> Result<HostScan, SecretRefusal>`, where `public struct HostScan { public let values: [SecretValue]; public let unreadable: [SecretRefusal.Reason] }` keeps per-read outcomes (an OAuth refresh token can read while its client secret fails: one value plus one skip line, as `scannableValues` does today). The outer failure is only for refusals before any read (revised 2026-12-10 after T1 found the flat type would drop a value or a skip line). It returns `.failure(.policyInvalid)` when the policy is invalid, and `.failure(.refused(secret:, .organizationPolicy(rule)))` when the source rule (the rule `sourceViolation` applies today, target `.header` source half) refuses. Both refusals happen without calling the resolver. Otherwise:
  - for an `.oauth` source it reads the refresh token and the client secret (when present) as `.keychain` sources and never mints a token;
  - for every other source it reads the source and returns `definition.credentialParts(value)`, or `.refused(secret:, .unusableCredentials)` when that is nil.
- **REQ-002**: `SecretRelease` gains `public func readSource(_ source: SecretSource, named name: String) -> Result<SecretValue, SecretRefusal>` for `keep --from`. It checks the invalid policy and the source-kind rule for `source` before resolving. The full definition does not exist yet; the existing post-build `SecretOrganizationRules.violation` check in `SecretsFrom` (delivery rule) stays where it is.
- **REQ-003**: `SecretResolver.resolve` and `SecretResolver.prefetch` become `internal` (stored `var`, readable and settable inside `RVIsolation` and by `@testable` RVIsolation tests). `SecretResolver.init` and `SecretResolver.live` stay `public`, so every test target can still construct fakes. `SecretResolver.version` stays `public`.
- **REQ-004**: `RVIsolation` gains a public reader for owned Keychain items over a CLOSED set of items: `public enum OwnedKeychainItem { case mcpOAuthTokens(server: String) }` (the service string lives in RVIsolation) and `public enum OwnedKeychain { public static func read(_ item: OwnedKeychainItem) -> SecretValue? }`. It must not accept an arbitrary service/account, or it would become the public read-anything path once T4 lands (review finding F2, 2026-12-10). `MCPOAuthTokenStore.live` uses it instead of building a `SecretResolver`; `MCPOAuthTokenStore.keychainService` keeps its value and name, sourced from RVIsolation.
- **REQ-005**: After T4, no file outside `Sources/RVIsolation` calls `.resolve(` or `.prefetch(` on a `SecretResolver`. Today's callers to migrate:
  - `RVCLI/Keep/SecretsFrom.swift:63`
  - `RVCLI/Commands/SecretsCommand.swift:612, :619` (`scannableValues`)
  - `RVMCP/MCPOAuth.swift:737`
  - `Tests/RVCLITests/SecretsCommandTests.swift:41` (test fake delegating to `.live(...).resolve`)
- **SEC-001**: Fail closed. An invalid policy or a refused source reads nothing, mints nothing and probes nothing. No new allow path; no refusal is dropped compared to main.
- **SEC-002**: The scan path keeps its "never mint an OAuth token" behaviour (minting would rotate the token).
- **SEC-003**: `scannableValues` keeps its per-secret skip semantics. A refused or unreadable secret becomes a `skipped` line; it does not fail the whole scan, except for an invalid policy, which still fails the whole scan as today.
- **CON-001**: Swift 6.4, SwiftPM. RVCLI, RVMCP and RVIsolation are in one package, so `package` access would not restrict RVCLI. Use `internal`.
- **CON-002**: No change to user-visible wording, except where the keep --from fix already changed it.
- **CON-003**: Do not touch `SecretGateway*.swift`, `SessionSupervisor.swift` or `WorkspaceSessionSupervisor.swift` (open PRs #702, #703, #704).
- **GUD-001**: Keep `scanValues` / `readSource` beside `release` in `SecretRelease.swift`. Reuse `SecretOrganizationRules`; do not duplicate the rule table.
- **PAT-001**: Follow the counting fake `Provider` pattern in `Tests/RVIsolationTests/SecretReleaseTests.swift:37-62` for admission-before-read assertions.

## 4. Interfaces & Data Contracts

```swift
// Sources/RVIsolation/SecretRelease.swift (additions)
extension SecretRelease {
    /// Host-side read for scanning: admits the source, never mints OAuth.
    public func scanValues(_ definition: SecretDefinition) -> Result<HostScan, SecretRefusal>
    /// Host-side read of a bare source, for `keep --from`, before a definition exists.
    public func readSource(_ source: SecretSource, named name: String) -> Result<SecretValue, SecretRefusal>
}

// Sources/RVIsolation/SecretProviders.swift (access change)
public struct SecretResolver: Sendable {
    var resolve: @Sendable (SecretSource) -> Result<SecretValue, SecretResolutionError>      // was public
    public var version: @Sendable (SecretSource) -> String?
    var prefetch: @Sendable ([SecretSource]) -> [Int: Result<SecretValue, SecretResolutionError>] // was public
    public init(resolve:version:prefetch:)   // unchanged
    public static func live(environment:home:) -> SecretResolver  // unchanged
}

// Sources/RVIsolation/OwnedKeychain.swift (new)
public enum OwnedKeychainItem: Sendable { case mcpOAuthTokens(server: String) }
public enum OwnedKeychain {
    public static func read(_ item: OwnedKeychainItem) -> SecretValue?
}
```

Callers after migration:

| Caller | Before | After |
|---|---|---|
| `SecretsCommand.scannableValues` | own `invalidReason` + `sourceViolation` checks, then `resolver.resolve` | `SecretRelease(resolver:, managed:).scanValues(secret)`; maps `.failure` to the same skip line text |
| `SecretsFrom.run` | `environment.resolver.resolve(source)` | `SecretRelease(...).readSource(source, named: name)` |
| `MCPOAuthTokenStore.live` | `SecretResolver.live(...).resolve(.keychain(...))` | `OwnedKeychain.read(.mcpOAuthTokens(server:))` |

## 5. Acceptance Criteria

- **AC-001**: Given an invalid organization policy, when `scanValues` or `readSource` is called, then it returns `.policyInvalid` and the fake provider records zero reads.
- **AC-002**: Given a policy that forbids the definition's source kind, when `scanValues` or `readSource` is called, then it returns `.refused(.organizationPolicy(.source(kind:)))` and records zero reads.
- **AC-003**: Given an `.oauth` definition, when `scanValues` is called, then it reads exactly the refresh token and client secret keychain sources and never the `.oauth` source itself.
- **AC-004**: Given the T4 tree, `grep -rnE '\.(resolve|prefetch)\(' Sources --include='*.swift'` shows no SecretResolver call outside `Sources/RVIsolation`. A compile-time check: a scratch file in RVCLI calling `resolver.resolve(...)` fails to build (verified once by the implementer, not committed).
- **AC-005**: `swift test --filter` for RVIsolationTests secrets suites, RVCLITests `SecretsCommandTests` / `SecretsFromTests` / leak keep / keys suites, and RVMCPTests `MCPOAuthTests` all pass, with no expectation rewritten except the moved fake in `SecretsCommandTests.swift:41`.
- **AC-006**: `rv secrets scan` output for a fixture configuration is byte-identical before and after T2 (golden comparison in an existing or new CLI test).

## 5b. Tickets (task graph)

| id | title | depends-on | exclusive-writes | acceptance | review-hint |
|---|---|---|---|---|---|
| T1 | Add `SecretRelease.scanValues` and `readSource` with admission-first tests | none | `Sources/RVIsolation/SecretRelease.swift`, `Tests/RVIsolationTests/SecretReleaseTests.swift` | AC-001, AC-002, AC-003 | 101–1499 |
| T2 | Route scan and keep --from through the new entry points | T1, keep --from fix merged | `Sources/RVCLI/Commands/SecretsCommand.swift`, `Sources/RVCLI/Keep/SecretsFrom.swift`, `Tests/RVCLITests/SecretsCommandTests.swift`, `Tests/RVCLITests/VaultReferenceTests.swift` | AC-006; existing scan/keep tests pass unchanged | 101–1499 |
| T3 | Owned Keychain reader for the MCP OAuth token store | none | `Sources/RVIsolation/OwnedKeychain.swift` (new), `Sources/RVMCP/MCPOAuth.swift`, `Tests/RVMCPTests/MCPOAuthTests.swift` | `MCPOAuthTokenStore.live` builds no `SecretResolver`; MCPOAuthTests pass | ≤100 / 101–1499 |
| T4 | Make `SecretResolver.resolve` / `.prefetch` internal | T2, T3 | `Sources/RVIsolation/SecretProviders.swift`, `Tests/RVCLITests/SecretsCommandTests.swift` (fake at :31-41 only), any test fake that calls the closures outside `@testable` | AC-004, AC-005 | ≤100 |

T1 and T3 can run in parallel. T2 waits for the keep --from fix to land on main (it edits `SecretsFrom.swift`).

## 6. Test Automation Strategy

- **Test Levels**: Unit (`SecretReleaseTests` admission table with a counting fake provider); CLI-level (`SecretsCommandTests`, `SecretsFromTests`); module (`MCPOAuthTests`).
- **Frameworks**: Swift Testing (`@Test`, `#expect`), as the neighbouring suites use.
- **Test Data Management**: in-memory fakes only; no real Keychain. Do not add `captureStdout` tests (they race).
- **CI/CD Integration**: existing macOS and Linux gates. Linux has no Keychain: `OwnedKeychain.read` must compile on Linux (returning nil, as `MCPOAuthTokenStore.live` does today under `#else`).
- **Coverage Requirements**: every new branch in `scanValues` / `readSource` has a test.
- **Performance Testing**: none; reads are per-command.

## 7. Rationale & Context

- The decision report (run ad8a835f, candidate 01) found the read path to be a public closure with four outside callers, one of which read before admitting. Moving admission next to the only code allowed to resolve turns the CONTEXT.md invariant into an access-control fact.
- `internal` rather than an `AdmittedSource` token: there is no second module that needs raw reads once MCP OAuth has its owned-item reader, so the token adds ceremony without extra safety. Revisit if a new module needs raw provider reads.
- Wording is excluded because the four mappings speak to different audiences (a launch lease error, a CLI check line, an HTTP header refusal, a stdio gateway notice). Merging them would change user-visible text for no structural gain.

## 8. Dependencies & External Integrations

### Infrastructure Dependencies
- **INF-001**: macOS Keychain (Security framework) through `KeychainReader`. Unchanged; only who may call it changes.

### Technology Platform Dependencies
- **PLT-001**: Swift 6.4 toolchain (`swift-tools-version: 6.4`), macOS and Linux targets.

### Compliance Dependencies
- **COM-001**: Organization (managed) policy semantics in `Sources/RVPolicy/ManagedPolicy.swift`. Admission must match `SecretOrganizationRules` exactly.

## 9. Examples & Edge Cases

```swift
// Invalid policy: nothing is read.
let provider = Provider(value: { _ in .success(SecretValue("v")) })
let release = SecretRelease(resolver: provider.resolver, managed: .invalid("bad signature"))
#expect(release.scanValues(defn) == .failure(.policyInvalid("bad signature")))
#expect(provider.reads == 0)

// OAuth source under scan: two keychain reads, no mint.
// definition.source = .oauth(refreshToken: kc("rt"), clientSecret: kc("cs"), …)
// → provider.readSources == [.keychain("rt"), .keychain("cs")]

// OAuth with no client secret: one read.
// keep --from with a forbidden source kind: refused before resolve, before the live key check.
```

## 10. Validation Criteria

- All acceptance criteria hold on the final tree.
- `Scripts/preflight.sh` passes.
- Reviewer confirms no admission branch was weakened, compared against `main` with the keep --from fix applied.

## 11. Related Specifications / Further Reading

- CONTEXT.md, "Secrets" (Secret release, Release target, Secret refusal).
- Decision report: swift-functional-evolution-rv-20261209-234331.html (candidate 01).
- Branch `fix/keep-from-admit-before-read` (prerequisite bug fix).
