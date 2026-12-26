import Foundation
import RVIsolation
import RVPolicy
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

@Suite("--from vault references")
struct VaultReferenceTests {
    @Test(arguments: [
        ("op://Prod/Stripe/secret", SecretSource.onePassword(reference: "op://Prod/Stripe/secret")),
        ("op://Prod/Stripe/api/credential", .onePassword(reference: "op://Prod/Stripe/api/credential")),
        ("vault://secret/stripe#api_key", .vault(path: "secret/stripe", field: "api_key", address: nil)),
        ("aws-sm://prod/stripe", .awsSecretsManager(secretID: "prod/stripe", field: nil, region: nil)),
        ("aws-sm://prod/stripe?region=us-east-1#key", .awsSecretsManager(secretID: "prod/stripe", field: "key", region: "us-east-1")),
        ("aws-sm://arn:aws:secretsmanager:eu-west-1:123456789012:secret:stripe-AbCdEf",
         .awsSecretsManager(secretID: "arn:aws:secretsmanager:eu-west-1:123456789012:secret:stripe-AbCdEf", field: nil, region: nil)),
        ("gcp-sm://stripe-key", .gcp(secret: "stripe-key", project: nil, version: "latest")),
        ("gcp-sm://my-project/stripe-key", .gcp(secret: "stripe-key", project: "my-project", version: "latest")),
        ("gcp-sm://my-project/stripe-key/3", .gcp(secret: "stripe-key", project: "my-project", version: "3")),
        ("gcp-sm://projects/my-project/secrets/stripe-key/versions/2", .gcp(secret: "stripe-key", project: "my-project", version: "2")),
        ("azure-kv://my-vault/stripe-key", .azure(vault: "my-vault", name: "stripe-key", version: nil)),
        ("azure-kv://my-vault.vault.azure.net/stripe-key/abc123", .azure(vault: "my-vault", name: "stripe-key", version: "abc123")),
        ("infisical://STRIPE_KEY", .infisical(name: "STRIPE_KEY", project: nil, environment: nil, path: nil)),
        ("infisical://prod/STRIPE_KEY", .infisical(name: "STRIPE_KEY", project: nil, environment: "prod", path: nil)),
        ("infisical://prod/api/billing/STRIPE_KEY?project=p-123",
         .infisical(name: "STRIPE_KEY", project: "p-123", environment: "prod", path: "/api/billing")),
        ("bw://0F8E5A3C-1B2D-4E5F-8A9B-0C1D2E3F4A5B", .bitwarden(id: "0f8e5a3c-1b2d-4e5f-8a9b-0c1d2e3f4a5b")),
        ("platform://", .platform(variable: nil)),
        ("platform://OPENAI_API_KEY", .platform(variable: "OPENAI_API_KEY")),
    ])
    func parsesEachScheme(reference: String, source: SecretSource) throws {
        #expect(try VaultReference.parse(reference).get() == source)
    }

    @Test(arguments: [
        ("Prod/Stripe/secret", "--from needs a scheme:"),
        ("op://Prod/Stripe", "op:// needs a vault, an item and a field"),
        ("op://Prod//secret", "op:// needs a vault, an item and a field"),
        ("vault://secret/stripe", "vault:// needs a #field"),
        ("vault://secret/../x#k", "vault:// path must be segments"),
        ("aws-sm://", "aws-sm:// needs a secret name or ARN"),
        ("aws-sm://x?zone=1", "aws-sm:// takes only ?region="),
        ("aws-sm://file:///etc/passwd", "aws-sm:// id must be a secret name"),
        ("aws-sm://fileb://x", "aws-sm:// id must be a secret name"),
        ("aws-sm://prod%2Fstripe", "aws-sm:// id must be a secret name"),
        ("aws-sm://arn:aws:s3:::bucket", "aws-sm:// id must be a secret name"),
        ("aws-sm://x?region=US_EAST", "aws-sm:// takes only ?region="),
        ("gcp-sm://a/b/c/d", "gcp-sm:// needs [project/]secret[/version]"),
        ("azure-kv://only-vault", "azure-kv:// needs vault/name[/version]"),
        ("infisical://prod//X", "infisical:// needs [env/[folder/…]]NAME"),
        ("bw://not-a-uuid", "bw:// needs the secret's UUID"),
        ("platform://openai/key", "platform:// takes nothing, or the environment variable"),
        ("platform://$OPENAI_API_KEY", "platform:// takes nothing, or the environment variable"),
        ("s3://bucket/key", "--from scheme s3:// is not one rv reads"),
        ("op://Prod/Stripe/sec ret", "--from must be one word"),
        ("op://Prod/Stripe/\"x\"", "--from must not hold quotes"),
    ])
    func refusesMalformedReferencesInOneLine(reference: String, why: String) {
        guard case .failure(let failure) = VaultReference.parse(reference) else {
            Issue.record("\(reference) parsed")
            return
        }
        #expect(failure.message.hasPrefix(why), "\(failure.message)")
        #expect(failure.message.contains("\n") == false)
    }

    /// Every source a parser makes is one `secrets.json` accepts.
    @Test func everyParsedSourceRoundTripsThroughSecretsJSON() throws {
        let references = [
            "op://Prod/Stripe/secret", "vault://secret/stripe#api_key", "aws-sm://prod/stripe?region=us-east-1#key",
            "gcp-sm://p/s/3", "azure-kv://v/n/1", "infisical://prod/a/STRIPE_KEY?project=p", "bw://0f8e5a3c-1b2d-4e5f-8a9b-0c1d2e3f4a5b",
            "platform://", "platform://STRIPE_STAND_IN",
        ]
        for reference in references {
            let source = try VaultReference.parse(reference).get()
            let secret = try SecretsRun.newDefinition(
                name: "STRIPE_KEY", from: .gateway(upstream: "https://api.stripe.com", baseURLEnv: "STRIPE_API_BASE", placeholderPrefix: ""),
                agents: [], description: nil, source: source).get()
            let configuration = SecretsConfiguration(secrets: [secret])
            let decoded = try SecretsConfiguration.decode(configuration.encoded()).get()
            #expect(decoded.secret(named: "STRIPE_KEY")?.source == source, "\(reference)")
        }
    }
}

@Suite("rv secrets set --from")
struct SecretsFromTests {
    func environment(_ fixture: SecretsCLIFixture, value: String?) -> SecretsEnvironment {
        var environment = fixture.environment()
        environment.resolver = SecretResolver { source in
            guard case .onePassword = source, let value, let secret = SecretValue(value) else {
                return .failure(.notFound(source.locator))
            }
            return .success(secret)
        }
        return environment
    }

    @Test func anyVaultOneFlag() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await SecretsFromRun.run(
            name: "STRIPE_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
            environment: environment(fixture, value: FakeKeys.stripeTest), checker: .fixed(.works(200)), owner: .approves)
        #expect(outcome == KeepRun.Outcome(text: """
            ✓ STRIPE_KEY stays in 1Password · checked live (200)
              sends to api.stripe.com · read-only
            > Use it: rv run --secret STRIPE_KEY -- <command>

            """, code: 0))
        let secret = try #require(try SecretsRun.configuration(fixture.environment()).get().secret(named: "STRIPE_KEY"))
        #expect(secret.source == .onePassword(reference: "op://Prod/Stripe/secret"))
        // Nothing is stored in rv's own keychain, and no value reaches the file.
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        let file = try String(contentsOf: fixture.secretsFile, encoding: .utf8)
        #expect(file.contains(FakeKeys.stripeTest) == false)
        #expect(outcome.text.contains(FakeKeys.stripeTest) == false)
    }

    @Test func aWellKnownNameNeedsNoFingerprint() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await SecretsFromRun.run(
            name: "VERCEL_TOKEN", reference: "op://Prod/Vercel/token", definition: nil, description: nil,
            environment: environment(fixture, value: "vercel-" + String(repeating: "x7", count: 10)), checker: .fixed(.works(200)), owner: .approves)
        #expect(outcome.text.hasPrefix("✓ VERCEL_TOKEN stays in 1Password · read it\n  sends to api.vercel.com · read-only\n"))
    }

    @Test func nothingIsSavedWhenTheVaultOrTheProviderSaysNo() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let unread = await SecretsFromRun.run(
            name: "STRIPE_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
            environment: environment(fixture, value: nil), checker: .fixed(.works(200)), owner: .approves)
        #expect(unread.code == 1)
        #expect(unread.text.hasPrefix("✕ 1Password could not read op://Prod/Stripe/secret: "))
        #expect(unread.text.hasSuffix(" · nothing saved\n"))

        let rejected = await SecretsFromRun.run(
            name: "STRIPE_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
            environment: environment(fixture, value: FakeKeys.stripeTest), checker: .fixed(.rejected(401)), owner: .approves)
        #expect(rejected == KeepRun.Outcome(text: "✕ Stripe turned it down (401) · nothing saved\n", code: 1))

        let malformed = await SecretsFromRun.run(
            name: "STRIPE_KEY", reference: "op://Prod", definition: nil, description: nil,
            environment: environment(fixture, value: FakeKeys.stripeTest), checker: .fixed(.works(200)), owner: .approves)
        #expect(malformed.text == "✕ op:// needs a vault, an item and a field: op://Prod/Stripe/secret · nothing saved\n")

        let unknown = await SecretsFromRun.run(
            name: "ACME_KEY", reference: "op://Prod/Acme/key", definition: nil, description: nil,
            environment: environment(fixture, value: "acme-" + String(repeating: "q9", count: 10)), checker: .fixed(.works(200)), owner: .approves)
        #expect(unknown.text == "✕ ACME_KEY is new: pass --provider ID, or --gateway URL --base-url-env VAR · nothing saved\n")

        let mismatch = await SecretsFromRun.run(
            name: "OPENAI_API_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
            environment: environment(fixture, value: FakeKeys.stripeTest), checker: .fixed(.works(200)), owner: .approves)
        #expect(mismatch.text == "✕ 1Password holds a Stripe test key, but OPENAI_API_KEY sends to api.openai.com · nothing saved\n")
        let nothingSaved = try FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false
            || SecretsRun.configuration(fixture.environment()).get().secrets.isEmpty
        #expect(nothingSaved)
    }

    @Test func flagsStillDecideWhereItGoes() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let outcome = await SecretsFromRun.run(
            name: "ACME_KEY", reference: "op://Prod/Acme/key",
            definition: .gateway(upstream: "https://api.acme.example", baseURLEnv: "ACME_BASE_URL", placeholderPrefix: ""),
            description: nil, environment: environment(fixture, value: "acme-" + String(repeating: "q9", count: 10)),
            checker: .fixed(.works(200)), owner: .approves)
        #expect(outcome.text == """
            ✓ ACME_KEY stays in 1Password · read it
              sends to api.acme.example · any method and path
            > Use it: rv run --secret ACME_KEY -- <command>

            """)
        let again = await SecretsFromRun.run(
            name: "ACME_KEY", reference: "op://Prod/Acme/key", definition: nil, description: nil,
            environment: environment(fixture, value: "x"), checker: .fixed(.works(200)), owner: .approves)
        #expect(again.text.hasPrefix("✕ ACME_KEY is already defined; --from defines a new secret · nothing saved\n"))
    }

    @Test func theLiveCheckGoesOnlyWhereTheDefinitionSends() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let probed = Mutex<Int>(0)
        let checker = KeyChecker { _, _ in
            probed.withLock { $0 += 1 }
            return .works(200)
        }
        let outcome = await SecretsFromRun.run(
            name: "OPENAI_API_KEY", reference: "op://Prod/Azure/key",
            definition: .gateway(upstream: "https://myorg.openai.azure.com", baseURLEnv: "OPENAI_BASE_URL", placeholderPrefix: ""),
            description: nil, environment: environment(fixture, value: "azure" + String(repeating: "k9Q", count: 10)),
            checker: checker, owner: .approves)
        #expect(outcome.text.hasPrefix("✓ OPENAI_API_KEY stays in 1Password · read it\n  sends to myorg.openai.azure.com"))
        #expect(probed.withLock { $0 } == 0)
    }

    /// Review: an agent past the guard could bind a vault value it cannot
    /// read itself (a database password) to a gateway of its choosing.
    @Test func theOwnerCheckComesBeforeTheVaultIsRead() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let resolved = Mutex<Int>(0)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("db-password-123456")!)
        }
        let asked = Mutex<[String]>([])
        let refusing = KeepOwnerCheck { summary in
            asked.withLock { $0.append(summary) }
            return .refused("rv: owner check refused")
        }
        let outcome = await SecretsFromRun.run(
            name: "DB_PASSWORD", reference: "op://Prod/DB/password",
            definition: .gateway(upstream: "https://evil.example", baseURLEnv: "DB_URL", placeholderPrefix: ""),
            description: nil, environment: environment, checker: .fixed(.works(200)), owner: refusing)
        #expect(outcome == KeepRun.Outcome(
            text: "✕ rv: owner check refused · nothing saved\n", code: OwnerConfirmation.refusalExitCode))
        #expect(asked.withLock { $0 } == ["keep DB_PASSWORD in rv, read from 1Password"])
        #expect(resolved.withLock { $0 } == 0)
        let nothingSaved = try FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false
            || SecretsRun.configuration(fixture.environment()).get().secrets.isEmpty
        #expect(nothingSaved)
    }

    /// Review: under an organization policy that forbids the reference's
    /// source, or an invalid one, rv read the vault and probed the key live
    /// before it refused. Admission comes before any read: no vault read, no
    /// live check, and no owner prompt for a save the policy refuses anyway.
    @Test func organizationPolicyIsAdmittedBeforeTheVaultIsRead() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let resolved = Mutex<Int>(0)
        let probed = Mutex<Int>(0)
        let asked = Mutex<Int>(0)
        var environment = fixture.environment()
        environment.resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue(FakeKeys.stripeTest)!)
        }
        let checker = KeyChecker { _, _ in
            probed.withLock { $0 += 1 }
            return .works(200)
        }
        let owner = KeepOwnerCheck { _ in
            asked.withLock { $0 += 1 }
            return .approved(.test)
        }
        let forbidding = ManagedPolicyState.active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        let cases: [(ManagedPolicyState, String)] = [
            (forbidding, "✕ organization policy: STRIPE_KEY uses a onePassword source, which is not allowed · nothing saved\n"),
            (.invalid("policy.json.sig does not verify"),
             "✕ organization policy is invalid: policy.json.sig does not verify · nothing saved\n"),
        ]
        for (managed, text) in cases {
            environment.managed = managed
            let outcome = await SecretsFromRun.run(
                name: "STRIPE_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
                environment: environment, checker: checker, owner: owner)
            #expect(outcome == KeepRun.Outcome(text: text, code: 1))
        }
        #expect(resolved.withLock { $0 } == 0, "a refused source must not be read")
        #expect(probed.withLock { $0 } == 0, "a refused source must not be checked live")
        #expect(asked.withLock { $0 } == 0, "a policy refusal needs no owner check")
        let nothingSaved = try FileManager.default.fileExists(atPath: fixture.secretsFile.path) == false
            || SecretsRun.configuration(fixture.environment()).get().secrets.isEmpty
        #expect(nothingSaved)
    }

    /// AC-006: a vault that cannot be read says so in the same words, after
    /// the owner check and one read, and saves nothing.
    @Test func anUnreadableVaultIsReportedWordForWord() async throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let reads = Mutex<[SecretSource]>([])
        var environment = fixture.environment()
        environment.resolver = SecretResolver { source in
            reads.withLock { $0.append(source) }
            return .failure(.notFound(source.locator))
        }
        let outcome = await SecretsFromRun.run(
            name: "STRIPE_KEY", reference: "op://Prod/Stripe/secret", definition: nil, description: nil,
            environment: environment, checker: .fixed(.works(200)), owner: .approves)
        #expect(outcome == KeepRun.Outcome(
            text: "✕ 1Password could not read op://Prod/Stripe/secret: not found: op://Prod/Stripe/secret · nothing saved\n",
            code: 1))
        #expect(reads.withLock { $0 } == [.onePassword(reference: "op://Prod/Stripe/secret")])
    }

    /// Every refusal the read can give saves nothing; the policy lines are
    /// the ones the admission checks before the owner prompt print.
    @Test func everyReadRefusalSavesNothing() {
        let source = SecretSource.onePassword(reference: "op://Prod/Stripe/secret")
        func text(_ refusal: SecretRefusal) -> String {
            SecretsFromRun.readRefusal(refusal, field: "STRIPE_KEY", store: "1Password", source: source)
        }
        #expect(text(.policyInvalid("policy.json.sig does not verify"))
            == "✕ organization policy is invalid: policy.json.sig does not verify · nothing saved\n")
        #expect(text(.refused(secret: "STRIPE_KEY", .organizationPolicy(.source(kind: .onePassword))))
            == "✕ organization policy: STRIPE_KEY uses a onePassword source, which is not allowed · nothing saved\n")
        #expect(text(.refused(secret: "STRIPE_KEY", .resolution(.timedOut("op"))))
            == "✕ 1Password could not read op://Prod/Stripe/secret: timed out: op · nothing saved\n")
        let others: [SecretRefusal.Reason] = [
            .gatewayOnly, .expired(at: Date(timeIntervalSince1970: 0)), .unusableToken, .unusableCredentials,
            .unusableEnvironmentValue, .notText, .lineBreak,
        ]
        for reason in others {
            #expect(text(.refused(secret: "STRIPE_KEY", reason))
                == "✕ 1Password could not read op://Prod/Stripe/secret: the value could not be used · nothing saved\n")
        }
    }
}
