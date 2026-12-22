import Foundation
import RVDomain

/// The words `rv protect` shows for a pack (mockup
/// https://claude.ai/artifact/SWuCunYJVTBKNGmwj42E8V, approved 18 Dec
/// 2026): a name a person says (`Files`, `AWS`, `GitHub`), the kind it is
/// listed under in `rv packs`, a short grey line of what it stops,
/// and the commands that show the tool is on this Mac. Data only; a pack
/// missing here falls back to its own display name and description.
public enum PackDisplay {
    /// Display names where the pack's own name is an internal one.
    public static let names: [String: String] = [
        "core.filesystem": "Files",
        "core.git": "Git",
        "system.disk": "Disks",
        "cloud.aws": "AWS",
        "remote.ssh": "SSH",
        "cloud.gcp": "Google Cloud",
        "cloud.azure": "Azure",
        "platform.github": "GitHub",
        "platform.gitlab": "GitLab",
        "platform.modal": "Modal",
        "platform.railway": "Railway",
        "database.mysql": "MySQL",
        "database.snowflake": "Snowflake",
        "storage.s3": "S3",
        "storage.gcs": "Cloud Storage",
        "storage.azure_blob": "Azure Blob",
        "containers.compose": "Compose",
        "kubernetes.kubectl": "Kubernetes",
        "secrets.onepassword": "1Password",
        "secrets.doppler": "Doppler",
        "secrets.vault": "Vault",
        "secrets.aws_secrets": "AWS Secrets",
        "dns.cloudflare": "Cloudflare",
        "dns.generic": "DNS tools",
        "dns.route53": "Route53",
        "cdn.cloudfront": "CloudFront",
        "cdn.fastly": "Fastly",
        "apigateway.apigee": "Apigee",
        "apigateway.kong": "Kong",
        "messaging.kafka": "Kafka",
        "messaging.sqs_sns": "SQS/SNS",
        "monitoring.prometheus": "Prometheus",
        "featureflags.split": "Split",
        "backup.borg": "Borg",
        "email.ses": "SES",
        "package_managers": "npm, pip and more",
    ]

    /// `rv packs`'s groups, in the order shown. A category not
    /// listed goes last under its own name.
    public static let kinds: [(name: String, categories: [String])] = [
        ("Your Mac", ["core", "system", "strict_git"]),
        ("Databases", ["database"]),
        ("Cloud", ["cloud"]),
        ("Storage", ["storage"]),
        ("Containers", ["containers", "kubernetes"]),
        ("Infrastructure", ["infrastructure"]),
        ("Code & deploys", ["platform", "cicd"]),
        ("Packages", ["package_managers"]),
        ("Secrets", ["secrets"]),
        ("Network", ["dns", "cdn", "loadbalancer", "apigateway"]),
        ("Remote", ["remote"]),
        ("Data & queues", ["messaging", "search"]),
        ("Watching", ["monitoring"]),
        ("Backups", ["backup"]),
        ("Money & mail", ["payment", "email"]),
        ("Feature flags", ["featureflags"]),
    ]

    /// The grey line beside a pack in bare `rv protect`: its worst
    /// commands, short. Packs not listed use their description's
    /// "like …" part.
    public static let stops: [String: String] = [
        "core.filesystem": "rm -rf, find -delete, unlink, truncate",
        "core.git": "reset --hard, push --force, clean -f",
        "system.disk": "dd, mkfs, diskutil erase, wipefs",
        "strict_git": "rebase, amend, any force push",
        "database.redis": "FLUSHALL, FLUSHDB, DEBUG, SHUTDOWN",
        "database.postgresql": "DROP DATABASE, DROP TABLE, TRUNCATE",
        "database.mysql": "DROP DATABASE, DROP TABLE, TRUNCATE",
        "database.mongodb": "dropDatabase, drop, deleteMany",
        "database.sqlite": "DROP TABLE, DELETE without WHERE",
        "database.supabase": "db reset, projects delete",
        "infrastructure.terraform": "destroy, apply -auto-approve, state rm",
        "infrastructure.pulumi": "destroy, up --yes, stack rm",
        "kubernetes.kubectl": "delete namespace, delete --all, drain",
        "kubernetes.helm": "uninstall, rollback",
        "containers.docker": "system prune, volume rm, rm -f",
        "containers.compose": "down -v, rm -f",
        "platform.github": "repo delete, release delete, secret delete",
        "platform.gitlab": "project delete, branch delete",
        "cloud.aws": "terminate-instances, s3 rb, delete-stack",
        "cloud.gcp": "instances delete, projects delete",
        "cloud.azure": "vm delete, group delete",
        "storage.s3": "s3 rb, s3 rm --recursive",
        "payment.stripe": "delete customers, webhooks, products",
        "package_managers": "npm publish, unpublish, pip uninstall -y",
        "remote.ssh": "commands on a remote machine",
        "secrets.onepassword": "item delete, vault delete",
        "secrets.vault": "kv delete, secrets disable",
    ]

    /// Commands on PATH that mean a tool is on this Mac, for bare `rv
    /// protect`'s "On this Mac, not protected yet". Only tools a person
    /// would recognise by their command, most common first; looked up
    /// locally, never run.
    public static let commands: [(pack: String, commands: [String])] = [
        ("infrastructure.terraform", ["terraform", "tofu"]),
        ("infrastructure.pulumi", ["pulumi"]),
        ("infrastructure.ansible", ["ansible"]),
        ("kubernetes.kubectl", ["kubectl"]),
        ("kubernetes.helm", ["helm"]),
        ("platform.github", ["gh"]),
        ("platform.gitlab", ["glab"]),
        ("platform.railway", ["railway"]),
        ("platform.modal", ["modal"]),
        ("platform.kamal", ["kamal"]),
        ("containers.docker", ["docker"]),
        ("containers.podman", ["podman"]),
        ("cloud.aws", ["aws"]),
        ("cloud.gcp", ["gcloud"]),
        ("cloud.azure", ["az"]),
        ("database.postgresql", ["psql"]),
        ("database.mysql", ["mysql"]),
        ("database.mongodb", ["mongosh", "mongo"]),
        ("database.redis", ["redis-cli"]),
        ("database.sqlite", ["sqlite3"]),
        ("database.supabase", ["supabase"]),
        ("database.bigquery", ["bq"]),
        ("database.snowflake", ["snow"]),
        ("secrets.onepassword", ["op"]),
        ("secrets.vault", ["vault"]),
        ("secrets.doppler", ["doppler"]),
        ("payment.stripe", ["stripe"]),
        ("cdn.cloudflare_workers", ["wrangler"]),
        ("backup.restic", ["restic"]),
        ("backup.rclone", ["rclone"]),
    ]

    /// A grey line after turning a pack on, when it covers a second tool
    /// people know by another name.
    public static let alsoCovers: [String: String] = [
        "infrastructure.terraform": "covers OpenTofu (tofu) too",
        "database.redis": "covers Valkey too",
        "database.mysql": "covers MariaDB too",
        "containers.docker": "covers docker compose too",
        "kubernetes.kubectl": "covers kubectl, Helm and Kustomize",
        "cloud.aws": "covers S3, Route53, CloudFront, load balancers, queues, SES, secrets and API Gateway",
        "cloud.gcp": "covers Cloud Storage, BigQuery and Apigee too",
        "dns.cloudflare": "covers DNS and Workers",
    ]

    /// The name shown for `id`, else `fallback` (the pack's own name).
    public static func name(_ id: PackID, fallback: String) -> String {
        names[id.rawValue] ?? fallback
    }

    /// The kind `category` is listed under in `rv packs`.
    public static func kind(of category: String) -> String? {
        kinds.first { $0.categories.contains(category) }?.name
    }

    /// The grey "what it stops" line: the table's, else the part of the
    /// description after "like", without the JSON's line-continuation
    /// backslashes. Nil when neither says anything short.
    public static func stopsLine(_ id: PackID, description: String) -> String? {
        if let line = stops[id.rawValue] { return line }
        let flat = description.replacingOccurrences(of: "\\", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let like = flat.range(of: " like ") else { return nil }
        var tail = String(flat[like.upperBound...])
        if tail.hasSuffix(".") { tail.removeLast() }
        tail = tail.replacingOccurrences(of: ", and ", with: ", ").replacingOccurrences(of: " and ", with: ", ")
        return tail.count <= 44 ? tail : nil
    }
}
