import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("Box gateway defaults for .env keys")
struct BoxGatewayDefaultsTests {
    @Test("every box provider is in the catalog and its keys get a gateway")
    func everyBoxProviderResolves() throws {
        let catalog = try ProviderCatalog.shipped.get()
        for id in KnownSecretDefaults.boxProviders {
            let profile = try #require(catalog.profile(id: id), "\(id)")
            for credential in profile.credentials {
                let gateway = try #require(KnownSecretDefaults.boxGateway(for: credential.variable), "\(credential.variable)")
                #expect(gateway.baseURLEnv == credential.baseURLEnv)
                #expect(gateway.allow.isEmpty == false)
            }
        }
    }

    @Test("SDK base-URL variables and upstreams match what the SDKs read")
    func knownMappings() throws {
        let expected: [(String, String, String)] = [
            ("GROQ_API_KEY", "GROQ_BASE_URL", "https://api.groq.com"),
            ("TOGETHER_API_KEY", "TOGETHER_BASE_URL", "https://api.together.xyz"),
            ("GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL", "https://generativelanguage.googleapis.com"),
            ("GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "https://generativelanguage.googleapis.com"),
            ("OPENROUTER_API_KEY", "OPENROUTER_BASE_URL", "https://openrouter.ai/api/v1"),
            ("HF_TOKEN", "HF_ENDPOINT", "https://huggingface.co"),
            ("FIRECRAWL_API_KEY", "FIRECRAWL_API_URL", "https://api.firecrawl.dev"),
            ("RESEND_API_KEY", "RESEND_BASE_URL", "https://api.resend.com"),
        ]
        for (name, variable, upstream) in expected {
            let gateway = try #require(KnownSecretDefaults.boxGateway(for: name), "\(name)")
            #expect(gateway.baseURLEnv == variable, "\(name)")
            #expect(gateway.upstream == upstream, "\(name)")
        }
        #expect(KnownSecretDefaults.boxGateway(for: "RESEND_API_KEY")?.alsoBaseURLEnvs == ["RESEND_API_URL"])
    }

    @Test("box keys may read and POST, never PUT, PATCH or DELETE; an endpoint's own rule wins")
    func allowance() throws {
        let groq = try #require(KnownSecretDefaults.boxGateway(for: "GROQ_API_KEY"))
        #expect(groq.allow == KnownSecretDefaults.boxAPI)
        let cloudflare = try #require(KnownSecretDefaults.boxGateway(for: "CLOUDFLARE_API_TOKEN"))
        #expect(cloudflare.allow == [.preset(.readOnly)])
        // The well-known names keep their own least-privilege defaults.
        #expect(KnownSecretDefaults.boxGateway(for: "STRIPE_SECRET_KEY") == KnownSecretDefaults.gateway(for: "STRIPE_SECRET_KEY"))
    }

    @Test("keys of services whose SDKs take a base URL only in code, and publish tokens, stay placeholders")
    func notRedirected() {
        for name in ["MISTRAL_API_KEY", "SENDGRID_API_KEY", "TWILIO_AUTH_TOKEN", "SLACK_BOT_TOKEN", "NOTION_API_KEY",
            "NPM_TOKEN", "TWINE_PASSWORD", "CLAUDE_CODE_OAUTH_TOKEN", "DEMO_API_KEY"]
        {
            #expect(KnownSecretDefaults.boxGateway(for: name) == nil, "\(name)")
        }
    }
}
