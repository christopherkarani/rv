import Foundation
import RVHistory
import RVIsolation
import RVPolicy
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv keys stripe live` and `rv keys stripe test`: the live key in a
/// project is a loosening, so it takes the owner's yes and is recorded.
@Suite("rv keys … live")
struct KeysLiveTests {
    struct Shop {
        let fixture: SecretsCLIFixture
        let root: URL
        let mine: [SecretDefinition]
        var config: URL { fixture.directory }
    }

    func shop() throws -> Shop {
        let fixture = try SecretsCLIFixture()
        let environment = fixture.environment()
        for name in ["STRIPE_SECRET_KEY", KeyPair.live("STRIPE_SECRET_KEY")] {
            _ = try SecretsRun.set(
                name: name, value: Data("fake-\(name)".utf8), definition: .environment, agents: [], description: nil,
                environment: environment).get()
        }
        let root = fixture.directory.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("# @defaultSensitive=true\n# ---\nSTRIPE_SECRET_KEY=\n".utf8)
            .write(to: root.appendingPathComponent(ProjectKeys.fileName))
        let mine = try SecretsRun.configuration(environment).get().secrets
        return Shop(fixture: fixture, root: root, mine: mine)
    }

    func live(_ on: Bool, _ shop: Shop, approves: Bool = true, capture: CLIOutputCapture = CLIOutputCapture()) async throws -> Int32 {
        let owner = SecretsEditTests.owner(approves: approves)
        let service = try #require(KeyBook.find("stripe"))
        return try await withCLIProcess(output: capture) {
            await KeysWordsRun.live(
                on, service: service, mine: shop.mine, directory: shop.root, home: shop.fixture.directory,
                environment: shop.fixture.environment(),
                screen: ProtectScreen(ctx: .current(command: "keys", json: false, robot: false, plain: true, noColor: true)),
                owner: owner)
        }
    }

    func events(_ shop: Shop) -> [AuditEvent] {
        AuditLedger(configDirectory: shop.config).events(AuditFilter(kinds: ["config.changed"]))
            .filter { $0.subject == KeyProjects.liveSetting }
    }

    @Test func liveWithTheOwnersYesIsWrittenAndRecorded() async throws {
        let shop = try shop()
        defer { shop.fixture.tearDown() }
        #expect(try await live(true, shop) == 0)
        #expect(KeyProjects.live(in: shop.root.path, shop.config) == ["STRIPE_SECRET_KEY"])
        let recorded = try #require(events(shop).last)
        #expect(recorded.detail["direction"] == "loosening")
        #expect(recorded.detail["prior"] == "test")
        #expect(recorded.detail["new"] == "live")
        #expect(recorded.detail["key"] == "STRIPE_SECRET_KEY")
        #expect(recorded.detail["authorized_by"] == OwnerConfirmation.testAuthorization)

        #expect(try await live(false, shop) == 0)
        #expect(KeyProjects.live(in: shop.root.path, shop.config).isEmpty)
        let back = try #require(events(shop).last)
        #expect(back.detail["direction"] == "tightening")
        #expect(back.detail["new"] == "test")
        #expect(events(shop).count == 2)
    }

    @Test func liveWithoutTheOwnerWritesNothing() async throws {
        let shop = try shop()
        defer { shop.fixture.tearDown() }
        let capture = CLIOutputCapture()
        #expect(try await live(true, shop, approves: false, capture: capture) == OwnerConfirmation.refusalExitCode)
        #expect(capture.stdout.contains("Nothing changed."))
        #expect(KeyProjects.live(in: shop.root.path, shop.config).isEmpty)
        #expect(events(shop).isEmpty)
    }

    @Test func aLiveKeyNeedsTheOwnerAtTheWrite() throws {
        let shop = try shop()
        defer { shop.fixture.tearDown() }
        #expect(throws: KeyProjects.LiveWriteError.unrecorded(.init(subject: KeyProjects.liveSetting, reason: .ownerNotAsked))) {
            try KeyProjects.setLive(true, key: "STRIPE_SECRET_KEY", in: shop.root.path, shop.config, by: .notAsked)
        }
        #expect(KeyProjects.live(in: shop.root.path, shop.config).isEmpty)
        #expect(events(shop).isEmpty)
    }
}
