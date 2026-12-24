import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// Review: `aws-sm://file:///…` was refused only when `--from` was parsed;
/// secrets.json, a Varlock schema and the provider itself must refuse it too,
/// or `aws --secret-id file:///…` reads a file as the id.
@Suite("AWS secret ids are names or ARNs everywhere")
struct AWSSecretIDTests {
    static let bad = ["file:///etc/passwd", "fileb://x", "http://h/x", "prod stripe", "a%2Fb", "arn:aws:s3:::bucket", "-x"]
    static let good = ["prod/stripe", "x", "a_b+c=d.e@f-g", "arn:aws:secretsmanager:eu-west-1:123456789012:secret:stripe-AbCdEf"]

    @Test func theRule() {
        for id in Self.bad { #expect(AWSSecretID.isValid(id) == false, "\(id)") }
        for id in Self.good { #expect(AWSSecretID.isValid(id), "\(id)") }
    }

    @Test func secretsJSONRefusesAURL() {
        let json = #"{"version":1,"secrets":[{"name":"A","source":{"awsSecretsManager":{"secretID":"file:///etc/passwd"}},"delivery":{"environment":{}}}]}"#
        guard case .failure(.invalid(let reason)) = SecretsConfiguration.decode(Data(json.utf8)) else {
            Issue.record("decoded")
            return
        }
        #expect(reason == "A.source.awsSecretsManager.secretID must be a secret name or a secretsmanager ARN, never a URL")
    }

    @Test func varlockImportSkipsAURL() throws {
        let plan = try VarlockSchema.plan("""
            # @sensitive
            AWS=awsSecret("file:///etc/passwd")
            """).get()
        #expect(plan.secrets.contains { $0.name == "AWS" } == false)
        #expect(plan.notes.contains { $0.hasPrefix("skip AWS:") })
    }

    @Test func theProviderNeverRunsTheCLIWithAURL() {
        // No `aws` on PATH is needed: the id is refused before the CLI is looked up.
        let result = SecretCommandProviders.aws(
            secretID: "file:///etc/passwd", field: nil, region: nil, environment: ["PATH": "/nonexistent"])
        guard case .failure(.notFound(let detail)) = result else {
            Issue.record("not refused as an id: \(result)")
            return
        }
        #expect(detail.contains("file:") == false)
    }
}
