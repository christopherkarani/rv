import Testing

@testable import RVDomain

/// Plan pieces 5.1 (publish guard) and 5.2 (cloud keys read-only).
@Suite("Publish guard and AWS edge rules")
struct PublishAndCloudEdgeTests {
    static func kind(_ verdict: EdgeVerdict?) -> String {
        switch verdict {
        case nil: "none"
        case .pass?: "pass"
        case .ask?: "ask"
        case .stop?: "stop"
        }
    }

    @Test(arguments: [
        // npm
        ("registry.npmjs.org", "GET", "/left-pad", "pass"),
        ("registry.npmjs.org", "PUT", "/left-pad", "ask"),
        ("registry.npmjs.org", "PUT", "/@scope%2fpkg", "ask"),
        ("registry.npmjs.org", "DELETE", "/left-pad/-rev/3-abc", "ask"),
        ("registry.npmjs.org", "PUT", "/-/package/left-pad/dist-tags/latest", "ask"),
        ("registry.npmjs.org", "POST", "/-/npm/v1/security/advisories/bulk", "pass"),
        ("registry.npmjs.org", "POST", "/-/npm/v1/tokens", "stop"),
        ("registry.npmjs.org", "PUT", "/-/user/org.couchdb.user:chris", "stop"),
        // PyPI
        ("upload.pypi.org", "POST", "/legacy/", "ask"),
        ("test.pypi.org", "POST", "/legacy/", "ask"),
        ("pypi.org", "GET", "/simple/requests/", "none"),
        // crates.io
        ("crates.io", "PUT", "/api/v1/crates/new", "ask"),
        ("crates.io", "DELETE", "/api/v1/crates/serde/1.0.0/yank", "ask"),
        ("crates.io", "PUT", "/api/v1/crates/serde/1.0.0/unyank", "ask"),
        ("crates.io", "PUT", "/api/v1/crates/serde/owners", "ask"),
        ("crates.io", "PUT", "/api/v1/me/tokens", "stop"),
        ("crates.io", "GET", "/api/v1/crates/serde", "pass"),
        // RubyGems
        ("rubygems.org", "POST", "/api/v1/gems", "ask"),
        ("rubygems.org", "DELETE", "/api/v1/gems/yank", "ask"),
        ("rubygems.org", "POST", "/api/v1/gems/rails/owners", "ask"),
        ("rubygems.org", "GET", "/api/v1/api_key", "stop"),
        ("rubygems.org", "POST", "/api/v1/api_key", "stop"),
        ("rubygems.org", "GET", "/api/v1/gems/rails.json", "pass"),
        // Container registries
        ("ghcr.io", "PUT", "/v2/chris/app/manifests/latest", "ask"),
        ("ghcr.io", "POST", "/v2/chris/app/blobs/uploads/", "pass"),
        ("ghcr.io", "PATCH", "/v2/chris/app/blobs/uploads/abc", "pass"),
        ("registry-1.docker.io", "DELETE", "/v2/library/x/manifests/sha256:ab", "ask"),
        ("123456789012.dkr.ecr.us-east-1.amazonaws.com", "PUT", "/v2/app/manifests/v1", "ask"),
        ("europe-docker.pkg.dev", "PUT", "/v2/p/r/app/manifests/v1", "ask"),
        ("ghcr.io", "GET", "/v2/chris/app/manifests/latest", "pass"),
        ("example.com", "PUT", "/v2/x/manifests/y", "none"),
    ])
    func publishGuard(host: String, method: String, path: String, expected: String) {
        #expect(Self.kind(PublishGuard.verdict(host: host, method: method, path: path)) == expected)
    }

    @Test(arguments: [
        // JSON protocols name the action in X-Amz-Target.
        (AWSEdgeCall(service: "dynamodb", method: "POST", path: "/", target: "DynamoDB_20120810.GetItem"), "pass"),
        (AWSEdgeCall(service: "dynamodb", method: "POST", path: "/", target: "DynamoDB_20120810.Query"), "pass"),
        (AWSEdgeCall(service: "dynamodb", method: "POST", path: "/", target: "DynamoDB_20120810.DeleteTable"), "ask"),
        (AWSEdgeCall(service: "dynamodb", method: "POST", path: "/", target: "DynamoDB_20120810.PutItem"), "ask"),
        (AWSEdgeCall(service: "secretsmanager", method: "POST", path: "/", target: "secretsmanager.GetSecretValue"), "ask"),
        (AWSEdgeCall(service: "ecr", method: "POST", path: "/", target: "AmazonEC2ContainerRegistry_V20150921.GetAuthorizationToken"), "stop"),
        // Query protocols name it in the query or a form body.
        (AWSEdgeCall(service: "ec2", method: "GET", path: "/", query: "Action=DescribeInstances&Version=2016-11-15"), "pass"),
        (AWSEdgeCall(service: "ec2", method: "GET", path: "/", query: "Action=TerminateInstances&InstanceId.1=i-1"), "ask"),
        (AWSEdgeCall(service: "ec2", method: "POST", path: "/", contentType: "application/x-www-form-urlencoded; charset=utf-8",
            body: Array("Action=StopInstances&InstanceId.1=i-1".utf8)), "ask"),
        (AWSEdgeCall(service: "iam", method: "POST", path: "/", contentType: "application/x-www-form-urlencoded",
            body: Array("Action=CreateAccessKey&UserName=bob".utf8)), "stop"),
        (AWSEdgeCall(service: "iam", method: "POST", path: "/", contentType: "application/x-www-form-urlencoded",
            body: Array("Action=ListUsers".utf8)), "pass"),
        (AWSEdgeCall(service: "sts", method: "POST", path: "/", contentType: "application/x-www-form-urlencoded",
            body: Array("Action=AssumeRole&RoleArn=x".utf8)), "stop"),
        // REST protocols: the method decides.
        (AWSEdgeCall(service: "s3", method: "GET", path: "/bucket/key"), "pass"),
        (AWSEdgeCall(service: "s3", method: "PUT", path: "/bucket/key"), "ask"),
        (AWSEdgeCall(service: "s3", method: "DELETE", path: "/bucket/key"), "ask"),
        (AWSEdgeCall(service: "s3", method: "POST", path: "/bucket", query: "delete"), "ask"),
        (AWSEdgeCall(service: "s3", method: "POST", path: "/bucket/key", query: "select&select-type=2"), "pass"),
        (AWSEdgeCall(service: "bedrock-runtime", method: "POST", path: "/model/anthropic.claude/invoke"), "pass"),
        (AWSEdgeCall(service: "lambda", method: "POST", path: "/2015-03-31/functions/f/invocations"), "ask"),
        // The path names IoT's calls that return a private key.
        (AWSEdgeCall(service: "iot", method: "POST", path: "/keys-and-certificate", query: "setAsActive=true"), "stop"),
        (AWSEdgeCall(service: "iot", method: "POST", path: "/keys%2Dand-certificate/", target: "x.ListThings"), "stop"),
        (AWSEdgeCall(service: "iot", method: "POST", path: "/provisioning-templates/t/provisioning-claim"), "stop"),
        (AWSEdgeCall(service: "iot", method: "POST", path: "/things/t"), "ask"),
        (AWSEdgeCall(service: "iot", method: "GET", path: "/things"), "pass"),
    ])
    func awsCalls(call: AWSEdgeCall, expected: String) {
        #expect(Self.kind(AWSEdgeRules.verdict(call)) == expected)
    }

    @Test func awsActionNamesComeFromTheRightPlace() {
        #expect(AWSEdgeCall(service: "x", method: "POST", path: "/", target: "Svc.Do").action == "Do")
        #expect(AWSEdgeCall(service: "x", method: "GET", path: "/", query: "a=b&Action=Run%20It").action == "Run It")
        // A form body is read only when it says it is a form.
        #expect(AWSEdgeCall(service: "x", method: "POST", path: "/", body: Array("Action=Delete".utf8)).action == nil)
    }
}
