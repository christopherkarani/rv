import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// An AWS key is two halves, and it signs each call instead of travelling
/// with it. So `rv keys add aws` takes the key ID, then the secret, then
/// asks which part of AWS it is for: rv's gateway signs calls to that one
/// service, and agents hold neither half.
enum KeyAddAWS {
    static let service = "aws"

    /// A lasting key's ID. A temporary one (`ASIA…`) needs a session token
    /// too and is gone within hours.
    static func isKeyID(_ text: String) -> Bool {
        text.hasPrefix("AKIA") && text.utf8.count == 20
            && text.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
    }

    static func isSecret(_ text: String) -> Bool {
        text.utf8.count == 40 && isKeyID(text) == false
            && text.utf8.allSatisfy { KeyFingerprint.alnum($0) || $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "+") }
    }

    static let recognised = RecognisedKey(
        provider: KeyProvider(id: service, displayName: "AWS", secretName: "AWS_SECRET_ACCESS_KEY", probe: nil), kind: "access key ID")

    /// Both halves as one value, in the form every AWS tool hands them over.
    struct Halves: Codable, Equatable {
        var version = 1
        var id: String
        var secret: String

        enum CodingKeys: String, CodingKey {
            case version = "Version", id = "AccessKeyId", secret = "SecretAccessKey"
        }

        var value: FoundKeyValue? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            do { return FoundKeyValue(bytes: try encoder.encode(self)) } catch { return nil }
        }
    }

    /// A part of AWS a key can be for: where it is, and what an agent does there.
    struct Part: Equatable, Sendable {
        var title: String
        /// The name requests are signed for.
        var signing: String
        /// The host's first word.
        var host: String
        var endpointEnv: String
    }

    static let parts = [
        Part(title: "S3", signing: "s3", host: "s3", endpointEnv: "AWS_ENDPOINT_URL_S3"),
        Part(title: "DynamoDB", signing: "dynamodb", host: "dynamodb", endpointEnv: "AWS_ENDPOINT_URL_DYNAMODB"),
        Part(title: "Bedrock", signing: "bedrock", host: "bedrock-runtime", endpointEnv: "AWS_ENDPOINT_URL_BEDROCK_RUNTIME"),
        Part(title: "Lambda", signing: "lambda", host: "lambda", endpointEnv: "AWS_ENDPOINT_URL_LAMBDA"),
    ]

    /// Waits for the second half. Nil when the person left.
    static func secret(
        for id: FoundKeyValue, steps: inout InkSteps, clipboard: KeepClipboard, next: @escaping @Sendable () -> KeyArrival
    ) -> FoundKeyValue? {
        var found: FoundKeyValue?
        let wait = KeyWait(clipboard: clipboard, next: next, words: "Now copy the secret key that goes with it, or paste it here", under: "esc to stop")
        let end = wait.run(&steps, stamp: clipboard.stamp()) { value, pasted in
            guard isSecret(String(decoding: value.bytes, as: UTF8.self)) else {
                return .keepWaiting(pasted || value == id ? "That isn't the secret key. It is 40 characters long" : nil)
            }
            found = value
            return .take
        }
        guard case .taken = end, let found else {
            steps.finish { _ in .stopped("Only one half, so nothing is kept.") }
            return nil
        }
        steps.finish { _ in .done("Its secret key", detail: KeyFacts.ending(found.bytes).map { "ending \($0)" }) }
        return found
    }

    /// Asks where the key is used. Nil when the person left.
    static func place(
        _ target: KeyAddRun.Target, ink: Ink, field: (InkField) -> String?, ask: (InkChoice) -> Int
    ) -> KeyAddRun.Target? {
        let column = KeyAddQuestions.column
        let region = field(InkField(
            ink: ink, question: "Which region?", hint: "enter for us-east-1", column: column,
            refuses: { $0.isEmpty || isRegion($0) ? nil : "a region, like us-east-1" }))
        guard let region else { return nil }
        let which = ask(InkChoice(
            ink: ink, question: MCPGlance.pad("Agents may use", column - 2), answers: parts.map(\.title) + ["stop"]))
        guard parts.indices.contains(which) else { return nil }
        let part = parts[which], place = region.isEmpty ? "us-east-1" : region
        var allow = [GatewayAllowance("GET,POST /**")].compactMap(\.self)
        if part.signing == "s3" {
            let may = ask(InkChoice(
                ink: ink, question: MCPGlance.pad("There they may", column - 2), answers: ["read", "read and write", "stop"]))
            guard may < 2 else { return nil }
            allow = may == 0 ? [.preset(.readOnly)] : [GatewayAllowance("GET,HEAD,POST,PUT /**")].compactMap(\.self)
        }
        guard let upstream = URL(string: "https://\(part.host).\(place).amazonaws.com") else { return nil }
        var placed = target
        placed.agents = []
        placed.definition = .aws(AWSSigningBinding(
            upstream: upstream, region: place, service: part.signing, endpointEnv: part.endpointEnv, allow: allow))
        return placed
    }

    /// `us-east-1`, `eu-west-3`, `us-gov-west-1`.
    static func isRegion(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return (3...4).contains(parts.count) && text.utf8.count <= 24 && parts.last?.allSatisfy(\.isNumber) == true
            && parts.dropLast().allSatisfy { $0.isEmpty == false && $0.utf8.allSatisfy { (97...122).contains($0) } }
            && parts.last?.isEmpty == false
    }

    /// What agents can do with it, in words.
    static func words(_ binding: AWSSigningBinding) -> KeyReach.Words {
        let title = parts.first { $0.signing == binding.service }?.title ?? KeysBoard.field(binding.service)
        guard binding.service == "s3" else { return .init(can: "use \(title)", cannot: "use the rest of AWS") }
        let reads = binding.allow == [.preset(.readOnly)]
        return .init(
            can: "read \(reads ? "" : "and write ")your S3 buckets",
            cannot: reads ? "change or delete anything, or use the rest of AWS" : "delete anything or use the rest of AWS")
    }
}
