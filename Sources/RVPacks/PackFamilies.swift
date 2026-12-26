import RVDomain

/// Tools a person knows by one name whose rules sit in several packs
/// (Chris, 22 Dec 2026: "One name turns on all of it"). AWS is nine packs:
/// with only `cloud.aws` on, `aws elbv2 delete-load-balancer` still runs.
///
/// A tool is named by its lead pack; `rv protect aws` turns on every pack
/// here, and `rv packs` lists the tool once. Each pack keeps its own id and
/// its own name (`rv protect s3` is still S3 alone).
public enum PackFamilies {
    /// Lead pack → the other packs that are the same tool, in the order shown.
    public static let members: [String: [String]] = [
        "cloud.aws": [
            "storage.s3", "secrets.aws_secrets", "dns.route53", "cdn.cloudfront", "loadbalancer.elb",
            "messaging.sqs_sns", "email.ses", "apigateway.aws",
        ],
        "cloud.gcp": ["storage.gcs", "apigateway.apigee", "database.bigquery"],
        "cloud.azure": ["storage.azure_blob"],
        "platform.github": ["cicd.github_actions"],
        "platform.gitlab": ["cicd.gitlab_ci"],
        "dns.cloudflare": ["cdn.cloudflare_workers"],
        "containers.docker": ["containers.compose"],
        "kubernetes.kubectl": ["kubernetes.helm", "kubernetes.kustomize"],
    ]

    private static let leads: [String: String] = Dictionary(
        members.flatMap { lead, packs in packs.map { ($0, lead) } }, uniquingKeysWith: { first, _ in first })

    /// Every pack of the tool `lead` names, the lead first.
    public static func packs(of lead: PackID) -> [PackID] {
        [lead] + (members[lead.rawValue] ?? []).map { PackID(unchecked: $0) }
    }

    /// The lead pack of the tool `pack` belongs to: itself when it is a
    /// tool of its own.
    public static func lead(of pack: PackID) -> PackID {
        leads[pack.rawValue].map { PackID(unchecked: $0) } ?? pack
    }
}
