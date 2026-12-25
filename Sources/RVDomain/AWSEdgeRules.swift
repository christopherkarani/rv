import Foundation

/// One AWS call as the signing gateway sees it, before it re-signs.
public struct AWSEdgeCall: Hashable, Sendable {
    /// SigV4 signing name: `s3`, `ec2`, `dynamodb`, `bedrock`, ...
    public var service: String
    public var method: String
    /// Path without its query string.
    public var path: String
    /// Raw query string, without `?`.
    public var query: String
    /// `X-Amz-Target`, for JSON-protocol services: `DynamoDB_20120810.DeleteTable`.
    /// A header sent twice is joined by a comma, here and in `contentType`.
    public var target: String?
    public var contentType: String?
    public var body: [UInt8]
    /// The body is compressed, so rv can't read an `Action` in it.
    public var isBodyEncoded: Bool

    public init(
        service: String, method: String, path: String, query: String = "", target: String? = nil,
        contentType: String? = nil, body: [UInt8] = [], isBodyEncoded: Bool = false
    ) {
        self.service = service.lowercased()
        self.method = method.uppercased()
        self.path = path
        self.query = query
        self.target = target
        self.contentType = contentType
        self.body = body
        self.isBodyEncoded = isBodyEncoded
    }

    /// What the call says its operation is.
    public enum ActionReading: Hashable, Sendable {
        /// No operation name: a REST protocol (S3, Lambda, ...), whose
        /// operation is the method and path.
        case none
        case named(String)
        /// More than one name (the header, the query and the body
        /// disagree, or one of them repeats `Action`), a parameter name
        /// rv can't decode, or a form body too large or compressed: rv can't
        /// tell which one the service runs.
        case ambiguous([String])
    }

    /// Query-protocol services read `Action=`.
    static let queryProtocolServices: Set<String> = [
        "ec2", "iam", "sts", "sns", "rds", "neptune", "docdb", "autoscaling", "elasticloadbalancing",
        "cloudformation", "elasticache", "redshift", "ses", "email", "monitoring", "elasticbeanstalk", "sdb",
        "cloudsearch", "importexport",
    ]

    /// Services that have no operation names, or run customer code at any
    /// path: a name in the call says nothing about what it does there.
    static let namelessServices: Set<String> = ["execute-api", "lambda", "es", "aoss", "vpc-lattice-svcs"]

    /// Whether the service picks its operation by the name the call carries.
    /// A REST service ignores a stray `Action=` or `X-Amz-Target`, so there
    /// a read's name must not cover for the method and path.
    var isOperationNamed: Bool {
        // SQS takes `Action=` at a queue's own path.
        if service == "sqs" { return true }
        guard path.isEmpty || path == "/" else { return false }
        if Self.queryProtocolServices.contains(service) { return true }
        return method == "POST" && service.hasPrefix("s3") == false && Self.namelessServices.contains(service) == false
    }

    static let maximumFormBytes = 1024 * 1024
    static let unreadableName = "(unreadable parameter name)"

    /// Every place the call names an operation: `X-Amz-Target` (JSON
    /// protocols), and each `Action=` in the query or a form body. One
    /// distinct name is the operation; more than one is ambiguous, so the
    /// rules ask. For a query-protocol service the header names nothing by
    /// itself, but it may still disagree: some (CloudWatch) also speak JSON.
    public var actionReading: ActionReading {
        let targets = (target ?? "").split(separator: ",").compactMap { target in
            target.contains(".") ? target.split(separator: ".").last.map { $0.trimmingCharacters(in: .whitespaces) } : nil
        }
        let isQueryProtocol = Self.queryProtocolServices.contains(service)
        var names = isQueryProtocol ? [] : targets
        names += Self.formValues("Action", in: query)
        // A query-protocol service reads a form whatever its type says.
        if body.isEmpty == false,
            isQueryProtocol || contentType?.lowercased().contains("application/x-www-form-urlencoded") == true
        {
            guard isBodyEncoded == false, body.count <= Self.maximumFormBytes else {
                return .ambiguous(names + ["(unread form body)"])
            }
            names += Self.formValues("Action", in: String(decoding: body, as: UTF8.self))
        }
        if isQueryProtocol, names.isEmpty == false { names += targets }
        var distinct: [String] = []
        for name in names where distinct.contains(name) == false { distinct.append(name) }
        switch distinct.count {
        case 0: return .none
        case 1 where distinct[0] == Self.unreadableName: return .ambiguous(distinct)
        case 1: return .named(distinct[0])
        default: return .ambiguous(distinct)
        }
    }

    /// The operation name when the call carries exactly one; nil for REST
    /// protocols and for ambiguous calls (see ``actionReading``).
    public var action: String? {
        if case .named(let name) = actionReading { return name }
        return nil
    }

    /// Every value of `name` in `a=b&c=d`, percent-decoded. `+` is a space.
    static func formValues(_ name: String, in text: String) -> [String] {
        text.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            // The service decodes names too: `%41ction` is `Action`. A name
            // that does not decode may be the one it runs.
            guard let found = decoded(parts[0]) else { return unreadableName }
            guard parts.count == 2, found == name else { return nil }
            return decoded(parts[1]) ?? String(parts[1])
        }
    }

    private static func decoded(_ text: Substring) -> String? {
        text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

/// Cloud keys are read-only by default (plan piece 5.2, AWS first): a
/// read passes and is logged; delete, overwrite, terminate and every other
/// write asks; a call that mints credentials stops, because its answer
/// would put a real key in the box.
public enum AWSEdgeRules {
    public enum Effect: String, Sendable, Hashable {
        case read
        /// A read whose answer is a secret (`GetSecretValue`, `Decrypt`).
        case reveal
        case write
        case mint
    }

    /// Operation-name prefixes that only read.
    static let readPrefixes = [
        "Describe", "Get", "List", "Head", "Query", "Scan", "BatchGet", "Search", "Lookup", "Select", "Filter",
        "Check", "Estimate", "Preview", "Validate", "Test", "Detect", "Simulate",
    ]

    /// Calls whose answer is a new credential, by `service:Action`. Whole
    /// services that only mint (STS, SSO, Cognito Identity) are refused
    /// for signing already (`AWSSigningBinding.credentialMintingServices`);
    /// they are repeated here so this table stands alone.
    static let minting: Set<String> = [
        "iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:UpdateLoginProfile",
        "iam:CreateServiceSpecificCredential", "iam:ResetServiceSpecificCredential",
        "sts:AssumeRole", "sts:AssumeRoleWithSAML", "sts:AssumeRoleWithWebIdentity", "sts:GetSessionToken",
        "sts:GetFederationToken", "sts:AssumeRoot",
        "sso:GetRoleCredentials", "cognito-identity:GetCredentialsForIdentity",
        "cognito-identity:GetOpenIdToken", "cognito-identity:GetOpenIdTokenForDeveloperIdentity",
        "ecr:GetAuthorizationToken", "ecr-public:GetAuthorizationToken",
        "codeartifact:GetAuthorizationToken", "redshift:GetClusterCredentials",
        "redshift:GetClusterCredentialsWithIAM", "redshift-serverless:GetCredentials",
        "lightsail:GetInstanceAccessDetails", "lightsail:CreateKeyPair", "lightsail:DownloadDefaultKeyPair",
        "ec2:CreateKeyPair", "iot:CreateKeysAndCertificate", "s3express:CreateSession",
    ]

    /// IoT's calls that answer with a private key are REST: the path names
    /// them (`POST /keys-and-certificate`,
    /// `POST /provisioning-templates/{name}/provisioning-claim`).
    static func mintsByPath(_ call: AWSEdgeCall) -> Bool {
        guard call.service == "iot", ["GET", "HEAD", "OPTIONS"].contains(call.method) == false else { return false }
        let last = call.path.split(separator: "/").last.map { $0.removingPercentEncoding ?? String($0) }
        return ["keys-and-certificate", "provisioning-claim"].contains(last?.lowercased())
    }

    /// Reads whose answer is secret material: they ask like a write.
    static let revealing: Set<String> = [
        "secretsmanager:GetSecretValue", "secretsmanager:BatchGetSecretValue", "ssm:GetParameter",
        "ssm:GetParameters", "ssm:GetParametersByPath", "kms:Decrypt", "kms:GenerateDataKey",
        "ec2:GetPasswordData",
    ]

    /// REST services whose POSTs are model calls, not changes.
    static let readPostServices: Set<String> = ["bedrock-runtime", "bedrock-agent-runtime"]

    public static func effect(of call: AWSEdgeCall) -> Effect {
        if mintsByPath(call) { return .mint }
        if case .ambiguous = call.actionReading { return .write }
        if let action = call.action {
            let key = "\(call.service):\(action)"
            if minting.contains(key) { return .mint }
            // Prefix spellings that always mint, whatever the service.
            if action.hasPrefix("AssumeRole") || (action.hasPrefix("Create") && action.hasSuffix("AccessKey")) {
                return .mint
            }
            if revealing.contains(key) { return .reveal }
            if readPrefixes.contains(where: action.hasPrefix) == false { return .write }
            if call.isOperationNamed { return .read }
        }
        if ["GET", "HEAD", "OPTIONS"].contains(call.method) {
            // `GET /` on a query-protocol service always names an action:
            // with none found, the service may read one rv did not.
            let isUnnamed = call.action == nil && AWSEdgeCall.queryProtocolServices.contains(call.service)
            return isUnnamed && (call.path.isEmpty || call.path == "/") && call.query.isEmpty == false ? .write : .read
        }
        if call.method == "POST", readPostServices.contains(call.service) { return .read }
        // S3 SELECT is a read sent as POST `?select&select-type=2`. Any other
        // parameter (`delete`) may make it another call.
        let parameters = call.query.split(separator: "&")
        if call.service == "s3", call.method == "POST", parameters.contains(where: { $0 == "select" || $0 == "select=" }),
            parameters.allSatisfy({ ["select", "select=", "select-type=2", "x-id=SelectObjectContent"].contains($0) })
        {
            return .read
        }
        return .write
    }

    public static func verdict(_ call: AWSEdgeCall) -> EdgeVerdict {
        if case .ambiguous(let names) = call.actionReading, mintsByPath(call) == false {
            return .ask(EdgeAsk(
                summary: "AWS \(call.service) call that names more than one operation (\(names.joined(separator: ", "))); "
                    + "rv can't tell which one runs",
                binding: .exactRequest))
        }
        let effect = effect(of: call)
        let isMisnamed = effect == .write && call.isOperationNamed == false
            && call.action.map { action in readPrefixes.contains(where: action.hasPrefix) } == true
        let named = isMisnamed ? nil : call.action.map { "\(call.service):\($0)" }
        let name = named ?? "\(call.service) \(call.method) \(call.path)"
        switch effect {
        case .read:
            return .pass(log: name)
        case .reveal:
            return .ask(EdgeAsk(summary: "AWS \(name), which returns a secret", binding: .exactRequest))
        case .write:
            return .ask(EdgeAsk(summary: "AWS \(name), a change (keys are read-only by default)", binding: .exactRequest))
        case .mint:
            return .stop(reason: "AWS \(name) would put new credentials in the box")
        }
    }
}
