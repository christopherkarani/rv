import Foundation
import Testing
import RVDomain
@testable import RVPacks

let frozenPackIDs: Set<String> = [
    "apigateway.apigee", "apigateway.aws", "apigateway.kong",
    "backup.borg", "backup.rclone", "backup.restic", "backup.velero",
    "cdn.cloudflare_workers", "cdn.cloudfront", "cdn.fastly",
    "cicd.circleci", "cicd.github_actions", "cicd.gitlab_ci", "cicd.jenkins",
    "cloud.aws", "cloud.azure", "cloud.gcp",
    "containers.compose", "containers.docker", "containers.podman",
    "core.filesystem", "core.git",
    "database.bigquery", "database.mongodb", "database.mysql", "database.postgresql",
    "database.redis", "database.snowflake", "database.sqlite", "database.supabase",
    "dns.cloudflare", "dns.generic", "dns.route53",
    "email.mailgun", "email.postmark", "email.sendgrid", "email.ses",
    "featureflags.flipt", "featureflags.launchdarkly", "featureflags.split", "featureflags.unleash",
    "infrastructure.ansible", "infrastructure.atmos", "infrastructure.pulumi", "infrastructure.terraform",
    "kubernetes.helm", "kubernetes.kubectl", "kubernetes.kustomize",
    "loadbalancer.elb", "loadbalancer.haproxy", "loadbalancer.nginx", "loadbalancer.traefik",
    "messaging.kafka", "messaging.nats", "messaging.rabbitmq", "messaging.sqs_sns",
    "monitoring.datadog", "monitoring.newrelic", "monitoring.pagerduty", "monitoring.prometheus",
    "monitoring.splunk",
    "package_managers",
    "payment.braintree", "payment.square", "payment.stripe",
    "platform.github", "platform.gitlab", "platform.kamal", "platform.modal", "platform.railway",
    "remote.rsync", "remote.scp", "remote.ssh",
    "search.algolia", "search.elasticsearch", "search.meilisearch", "search.opensearch",
    "secrets.aws_secrets", "secrets.doppler", "secrets.onepassword", "secrets.vault",
    "storage.azure_blob", "storage.gcs", "storage.minio", "storage.s3",
    "strict_git",
    "system.disk", "system.permissions", "system.services",
]

/// rv does not run on Windows: no Windows catalog, no Windows egress
/// category or preset.
@Test func catalogLoad_decodesEightyNinePacksWithoutWindowsCatalogs() throws {
    let index = try PackRegistry.loadIndex()
    #expect(index.packCount == 89)
    #expect(index.categories.count == 25)
    #expect(index.categories["windows"] == nil)
    #expect(index.categories["careful_company_running_windows"] == nil)
    #expect(index.presets.isEmpty)
    #expect(index.tiers["careful_company_running_windows"] == nil)
    #expect(index.packIDs.allSatisfy { PackIndex.retiredSelections.contains($0.rawValue) == false })
    // What the preset held is still here, for a config that names it.
    let held = try #require(PackIndex.retiredPresets["careful_company_running_windows"])
    #expect(Set(held).count == 26)
    #expect(Set(held).isSubset(of: index.packIDs))
    #expect(Set(index.defaultEnabled) == Set(dayOnePackIDs))
    #expect(Set(index.packIDs.map(\.rawValue)) == frozenPackIDs)

    let documents = try PackRegistry.loadAllDocuments()
    #expect(documents.count == 89)
    #expect(Set(documents.map(\.id.rawValue)) == frozenPackIDs)
}

@Test func packIndexJSON_invalidPackIDThrowsAtDecode() throws {
    let data = Data(
        """
        {
          "schema_version": 1,
          "pin_version": "0",
          "pin_tag": "t",
          "pin_commit": "c",
          "pack_count": 1,
          "default_enabled": ["core.git"],
          "categories": {"core": ["core.git"], "bad": ["Bad Pack"]},
          "presets": {},
          "tiers": {"core": 1}
        }
        """.utf8
    )
    #expect(throws: PackLoadError.invalidPackID("Bad Pack")) {
        try PackIndexJSON.decode(data)
    }
}

@Test func packIndexJSON_wrongCountWithValidIDsThrowsInvalidIndex() throws {
    let data = Data(
        """
        {
          "schema_version": 1,
          "pin_version": "0",
          "pin_tag": "t",
          "pin_commit": "c",
          "pack_count": 1,
          "default_enabled": ["core.git"],
          "categories": {"core": ["core.git"]},
          "presets": {},
          "tiers": {"core": 1}
        }
        """.utf8
    )
    #expect(throws: PackLoadError.invalidIndex) {
        try PackIndexJSON.decode(data)
    }
}

@Test func catalogLoad_resourcesAreIndexPlusEightyNine() throws {
    let packsDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/RVPacks/Resources/packs")
    let jsonFiles = try FileManager.default.contentsOfDirectory(
        at: packsDir,
        includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "json" }
    let names = Set(jsonFiles.map(\.lastPathComponent))
    #expect(names.count == 90)
    #expect(names.contains("index.json"))
    #expect(names.contains("core.git.json"))
    #expect(names.contains("core.filesystem.json"))
}
