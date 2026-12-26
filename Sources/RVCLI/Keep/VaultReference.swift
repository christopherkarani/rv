import Foundation
import RVIsolation
import RVSecrets

/// `--from <ref>`: one string naming where a secret's value lives in a
/// vault, parsed into the source object `secrets.json` holds. Pure. Each
/// scheme has one grammar; anything else is refused with one line on why.
///
///     op://<vault>/<item>/<field>                 1Password (op read)
///     vault://<kv path>#<field>                   HashiCorp Vault, at $VAULT_ADDR
///     aws-sm://<secret id or ARN>[?region=<r>][#<json key>]   AWS Secrets Manager
///     gcp-sm://[<project>/]<secret>[/<version>]  Google Secret Manager
///     azure-kv://<vault>/<name>[/<version>]       Azure Key Vault
///     infisical://[<env>/[<folder>/…]]<NAME>[?project=<id>]   Infisical
///     bw://<secret uuid>                          Bitwarden Secrets Manager
///     platform://[<VARIABLE>]                     the cloud platform adds it to requests; rv never
///                                                 reads it, only the platform's stand-in in VARIABLE
enum VaultReference {
    struct Failure: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static let schemes = ["op", "vault", "aws-sm", "gcp-sm", "azure-kv", "infisical", "bw", "platform"]

    /// The source `reference` names, or why it names none.
    static func parse(_ reference: String) -> Result<SecretSource, Failure> {
        guard reference.utf8.count <= 512 else { return .failure(Failure("--from is longer than 512 bytes")) }
        guard reference.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else {
            return .failure(Failure("--from must be one word of plain ASCII, with no spaces or quotes"))
        }
        guard let split = reference.range(of: "://") else {
            return .failure(Failure("--from needs a scheme: \(schemes.map { $0 + "://" }.joined(separator: ", "))"))
        }
        let scheme = String(reference[..<split.lowerBound])
        let rest = String(reference[split.upperBound...])
        guard rest.contains(where: { $0 == "\"" || $0 == "'" || $0 == "\\" }) == false else {
            return .failure(Failure("--from must not hold quotes or backslashes"))
        }
        switch scheme {
        case "op": return onePassword(reference, rest)
        case "vault": return vault(rest)
        case "aws-sm": return aws(rest)
        case "gcp-sm": return gcp(rest)
        case "azure-kv": return azure(rest)
        case "infisical": return infisical(rest)
        case "bw": return bitwarden(rest)
        case "platform": return platform(rest)
        default:
            return .failure(Failure(
                "--from scheme \(scheme):// is not one rv reads; use \(schemes.map { $0 + "://" }.joined(separator: ", "))"))
        }
    }

    /// Where the value stays, as the success line says it: `1Password`.
    static func storeName(_ source: SecretSource) -> String {
        switch source {
        case .onePassword: "1Password"
        case .vault: "Vault"
        case .awsSecretsManager: "AWS Secrets Manager"
        case .gcp: "Google Secret Manager"
        case .azure: "Azure Key Vault"
        case .infisical: "Infisical"
        case .bitwarden: "Bitwarden"
        case .keychain: SecretKeychain.storeName
        case .hostEnvironment: "the environment"
        case .awsProfile: "your AWS profile"
        case .oauth: "rv's OAuth grant"
        case .platform: "your platform"
        }
    }

    // MARK: Schemes

    private static func platform(_ rest: String) -> Result<SecretSource, Failure> {
        if rest.isEmpty { return .success(.platform(variable: nil)) }
        guard SecretsConfiguration.isVariableName(rest) else {
            return .failure(Failure(
                "platform:// takes nothing, or the environment variable that holds the platform's stand-in"))
        }
        return .success(.platform(variable: rest))
    }

    private static func onePassword(_ whole: String, _ rest: String) -> Result<SecretSource, Failure> {
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.count <= 4, parts.allSatisfy({ $0.isEmpty == false }) else {
            return .failure(Failure("op:// needs a vault, an item and a field: op://Prod/Stripe/secret"))
        }
        return .success(.onePassword(reference: whole))
    }

    private static func vault(_ rest: String) -> Result<SecretSource, Failure> {
        let (path, field) = cut(rest, at: "#")
        guard let field, field.isEmpty == false else {
            return .failure(Failure("vault:// needs a #field after the path: vault://secret/stripe#api_key"))
        }
        guard isKVPath(path) else {
            return .failure(Failure("vault:// path must be segments of letters, digits, . _ or -: vault://secret/stripe#api_key"))
        }
        guard field.utf8.count <= 128 else { return .failure(Failure("vault:// field is longer than 128 bytes")) }
        return .success(.vault(path: path, field: field, address: nil))
    }

    private static func aws(_ rest: String) -> Result<SecretSource, Failure> {
        let (head, field) = cut(rest, at: "#")
        let (id, query) = cut(head, at: "?")
        guard id.isEmpty == false, id.hasPrefix("-") == false else {
            return .failure(Failure("aws-sm:// needs a secret name or ARN: aws-sm://prod/stripe#key"))
        }
        // A secret name's own characters (letters, digits, / _ + = . @ -), or
        // an ARN. Never `file://…`: the AWS CLI would read that file as the id.
        guard isAWSSecretID(id) else {
            return .failure(Failure("aws-sm:// id must be a secret name (letters, digits, / _ + = . @ -) or an arn:aws… ARN"))
        }
        if let field, field.isEmpty || field.utf8.count > 128 {
            return .failure(Failure("aws-sm:// #key must be 1 to 128 bytes"))
        }
        var region: String?
        if let query {
            guard let value = queryValue(query, "region"), isRegion(value) else {
                return .failure(Failure("aws-sm:// takes only ?region=<aws region>, e.g. ?region=us-east-1"))
            }
            region = value
        }
        return .success(.awsSecretsManager(secretID: id, field: field, region: region))
    }

    private static func gcp(_ rest: String) -> Result<SecretSource, Failure> {
        var parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // The canonical resource name: projects/P/secrets/S[/versions/V].
        if parts.first == "projects", parts.count == 4 || parts.count == 6, parts[2] == "secrets",
            parts.count == 4 || parts[4] == "versions"
        {
            parts = [parts[1], parts[3]] + (parts.count == 6 ? [parts[5]] : [])
            if parts.count == 2 { parts.append("latest") }
        }
        guard (1...3).contains(parts.count), parts.allSatisfy(isToken) else {
            return .failure(Failure("gcp-sm:// needs [project/]secret[/version]: gcp-sm://my-project/stripe-key"))
        }
        switch parts.count {
        case 1: return .success(.gcp(secret: parts[0], project: nil, version: "latest"))
        case 2: return .success(.gcp(secret: parts[1], project: parts[0], version: "latest"))
        default: return .success(.gcp(secret: parts[1], project: parts[0], version: parts[2]))
        }
    }

    private static func azure(_ rest: String) -> Result<SecretSource, Failure> {
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count), parts.allSatisfy(isToken) else {
            return .failure(Failure("azure-kv:// needs vault/name[/version]: azure-kv://my-vault/stripe-key"))
        }
        // `my-vault.vault.azure.net` names the same vault as `my-vault`.
        let vault = parts[0].hasSuffix(".vault.azure.net") ? String(parts[0].dropLast(".vault.azure.net".count)) : parts[0]
        guard isToken(vault) else { return .failure(Failure("azure-kv:// needs a vault name before the first /")) }
        return .success(.azure(vault: vault, name: parts[1], version: parts.count == 3 ? parts[2] : nil))
    }

    private static func infisical(_ rest: String) -> Result<SecretSource, Failure> {
        let (head, query) = cut(rest, at: "?")
        var project: String?
        if let query {
            guard let value = queryValue(query, "project"), isToken(value) else {
                return .failure(Failure("infisical:// takes only ?project=<project id>"))
            }
            project = value
        }
        let parts = head.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.isEmpty == false, parts.allSatisfy(isToken) else {
            return .failure(Failure("infisical:// needs [env/[folder/…]]NAME: infisical://prod/STRIPE_KEY"))
        }
        guard let name = parts.last else { return .failure(Failure("infisical:// needs a secret name")) }
        let environment = parts.count >= 2 ? parts[0] : nil
        let folders = parts.count > 2 ? "/" + parts[1..<(parts.count - 1)].joined(separator: "/") : nil
        return .success(.infisical(name: name, project: project, environment: environment, path: folders))
    }

    private static func bitwarden(_ rest: String) -> Result<SecretSource, Failure> {
        guard isUUID(rest) else {
            return .failure(Failure("bw:// needs the secret's UUID: bw://0f8e5a3c-…"))
        }
        return .success(.bitwarden(id: rest.lowercased()))
    }

    // MARK: Pieces

    /// `text` before and after the first `mark`.
    static func cut(_ text: String, at mark: Character) -> (String, String?) {
        guard let index = text.firstIndex(of: mark) else { return (text, nil) }
        return (String(text[..<index]), String(text[text.index(after: index)...]))
    }

    static func queryValue(_ query: String, _ key: String) -> String? {
        let pairs = query.split(separator: "&", omittingEmptySubsequences: false)
        guard pairs.count == 1, let pair = pairs.first, pair.hasPrefix("\(key)=") else { return nil }
        return String(pair.dropFirst(key.count + 1))
    }

    static func isToken(_ text: String) -> Bool {
        text.isEmpty == false && text.utf8.count <= 256 && text.hasPrefix("-") == false
            && text.utf8.allSatisfy { KeyFingerprint.alnumDashUnderscore($0) || $0 == UInt8(ascii: ".") }
    }

    static func isKVPath(_ text: String) -> Bool {
        text.isEmpty == false && text.utf8.count <= 512
            && text.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
                part.isEmpty == false && part != "." && part != ".." && isToken(String(part))
            }
    }

    static func isAWSSecretID(_ text: String) -> Bool { AWSSecretID.isValid(text) }

    static func isRegion(_ text: String) -> Bool {
        text.isEmpty == false && text.utf8.count <= 32
            && text.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == UInt8(ascii: "-") }
    }

    static func isUUID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        let lengths = [8, 4, 4, 4, 12]
        guard parts.count == 5, zip(parts, lengths).allSatisfy({ $0.count == $1 }) else { return false }
        return parts.joined().utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }
}
