import Foundation
import RVDomain
import RVPolicy

/// Where a secret's real value lives. rv reads it host-side and never
/// stores it; a `platform` value it never even reads.
public enum SecretSource: Sendable, Equatable {
    case keychain(service: String, account: String)
    case hostEnvironment(variable: String)
    /// `op://vault/item/field`, read with the 1Password CLI.
    case onePassword(reference: String)
    /// Vault KV. `address` defaults to `VAULT_ADDR`; the token comes from
    /// `VAULT_TOKEN` or `~/.vault-token`.
    case vault(path: String, field: String, address: URL?)
    /// AWS Secrets Manager via the AWS CLI. `field` picks a key from a JSON secret.
    case awsSecretsManager(secretID: String, field: String?, region: String?)
    /// Infisical via `infisical secrets get`. `environment` is the Infisical env slug.
    case infisical(name: String, project: String?, environment: String?, path: String?)
    /// Bitwarden Secrets Manager via `bws secret get`. `id` is the secret UUID.
    case bitwarden(id: String)
    /// Google Secret Manager via `gcloud secrets versions access`.
    case gcp(secret: String, project: String?, version: String)
    /// Azure Key Vault via `az keyvault secret show`.
    case azure(vault: String, name: String, version: String?)
    /// An AWS CLI profile's credential set, read with
    /// `aws configure export-credentials`. Only `awsSigV4` delivery spends it.
    case awsProfile(profile: String)
    /// A short-lived OAuth access token minted from credentials in the
    /// Keychain. Only `gateway` delivery spends it.
    case oauth(OAuthSource)
    /// The cloud platform this machine runs on adds the key to requests on
    /// their way out, so rv never has it. The gateway sends a stand-in
    /// where the key goes: rv's own (`SecretPlatformKey.standIn`), which
    /// the platform writes over, or the platform's, read from `variable`,
    /// which the platform swaps. Only `gateway` delivery spends it.
    case platform(variable: String?)

    public var kind: SecretSourceKind {
        switch self {
        case .keychain: .keychain
        case .hostEnvironment: .hostEnvironment
        case .onePassword: .onePassword
        case .vault: .vault
        case .awsSecretsManager: .awsSecretsManager
        case .infisical: .infisical
        case .bitwarden: .bitwarden
        case .gcp: .gcp
        case .azure: .azure
        case .awsProfile: .awsProfile
        case .oauth: .oauth
        case .platform: .platform
        }
    }

    /// Whether rv only ever sends a stand-in, because the platform holds the value.
    public var isHeldByPlatform: Bool {
        switch self {
        case .platform: true
        case .keychain, .hostEnvironment, .onePassword, .vault, .awsSecretsManager, .infisical, .bitwarden, .gcp,
            .azure, .awsProfile, .oauth:
            false
        }
    }

    /// The variable of rv's own environment this source is read from. A
    /// launch that gets a placeholder must not also inherit it.
    package var environmentVariable: String? {
        switch self {
        case .hostEnvironment(let variable): variable
        case .platform(let variable): variable
        case .keychain, .onePassword, .vault, .awsSecretsManager, .infisical, .bitwarden, .gcp, .azure, .awsProfile,
            .oauth:
            nil
        }
    }
}

/// What rv sends for a key it does not have (`SecretSource.platform`).
public enum SecretPlatformKey {
    /// Sent where the key goes when the source names no variable. A platform
    /// that adds the key writes over it; if none does, the API refuses it
    /// and whoever reads that refusal sees why. The same word everywhere, so
    /// it is no secret: rv does not fingerprint it or look for copies of it.
    public static let standIn = "rv-platform-adds-this-key"

    static func read(
        _ variable: String?, environment: [String: String]
    ) throws(SecretResolutionError) -> SecretValue {
        guard let variable else { return try SecretResolver.value(Array(standIn.utf8), from: "rv's own stand-in").get() }
        guard let text = environment[variable] else {
            throw .notFound("host variable \(variable) is not set; it holds your platform's stand-in")
        }
        return try SecretResolver.value(Array(text.utf8), from: "host variable \(variable)").get()
    }

    /// `"platform": {}` or `"platform": {"variable": "NAME"}`.
    static func decode(_ fields: [String: JSONSpellingValue], at place: String) throws -> SecretSource {
        try SecretsDecoding.onlyKeys(fields, ["variable"], at: place)
        guard let raw = fields["variable"] else { return .platform(variable: nil) }
        guard case .string(let variable) = raw, SecretsDecoding.variable(variable) else {
            throw SecretsDecoding.Failure("\(place).variable must be an environment variable name")
        }
        return .platform(variable: variable)
    }
}

/// A Keychain generic-password item.
public struct SecretKeychainItem: Sendable, Equatable, Hashable {
    public var service: String
    public var account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }
}

/// An RFC 6749 token-endpoint grant. With `refreshToken` it is the
/// `refresh_token` grant, and a rotated refresh token is written back to
/// that item; without, `client_credentials`, which needs `clientSecret`.
/// Both are obtained outside rv; rv runs no browser flow.
public struct OAuthSource: Sendable, Equatable {
    public var tokenURL: URL
    public var clientID: String
    public var clientSecret: SecretKeychainItem?
    public var refreshToken: SecretKeychainItem?
    public var scope: String?
    /// RFC 6749 §5.1 makes `token_type` required, and rv refuses an answer
    /// without `bearer` by default. False accepts an answer that omits it
    /// (OpenAI's token endpoint for Codex's ChatGPT sign-in does); one that
    /// names any other type is still refused.
    public var requireTokenType: Bool

    public init(
        tokenURL: URL, clientID: String, clientSecret: SecretKeychainItem? = nil,
        refreshToken: SecretKeychainItem? = nil, scope: String? = nil, requireTokenType: Bool = true
    ) {
        self.tokenURL = tokenURL
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.refreshToken = refreshToken
        self.scope = scope
        self.requireTokenType = requireTokenType
    }
}
