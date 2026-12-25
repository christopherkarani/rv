import Foundation
import RVDomain
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// Plan piece 5.3 at the box copy: keys in the project's files become
/// placeholders in the box, the real values stay with rv for the gateway
/// swap, and homecoming puts them back instead of bringing placeholders home.
@Suite("Box copy secret mask")
struct BoxCopySecretMaskTests {
    static let env = """
        # app settings
        OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwx
        STRIPE_WEBHOOK_SECRET=whsec_live_123456
        APP_NAME=demo
        DATABASE_URL=postgres://app:hunter2hunter2@db.internal/app
        """

    @Test func theVMSeedMasksKeysAndKeepsTheRealValuesInTheManifest() throws {
        let (files, manifest) = BoxCopySecretMask.mask(
            files: [(".env", Self.env), ("README.md", "OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwx")],
            mint: BoxMaskMint.standard)
        let env = try #require(files.first { $0.path == ".env" }).text
        #expect(env.contains("sk-proj-abcdefghijklmnopqrstuvwx") == false)
        #expect(env.contains("hunter2hunter2") == false)
        #expect(env.contains("APP_NAME=demo"))
        #expect(env.contains("# app settings"))
        // Not a file the mask reads: untouched.
        #expect(files.first { $0.path == "README.md" }?.text.contains("sk-proj-abcdefghijklmnopqrstuvwx") == true)
        let openai = try #require(manifest.swaps.first { $0.name == "OPENAI_API_KEY" })
        #expect(openai.value == "sk-proj-abcdefghijklmnopqrstuvwx")
        #expect(env.contains("OPENAI_API_KEY=\(openai.placeholder.text)"))
        // rv knows OpenAI's gateway, so the swap can be registered.
        #expect(openai.gateway?.upstream.hasPrefix("https://api.openai.com") == true)
        #expect(manifest.swaps.first { $0.name == "STRIPE_WEBHOOK_SECRET" }?.gateway == nil)
        let unmasked = manifest.swaps.reduce(env) {
            $0.replacingOccurrences(of: $1.placeholder.text, with: $1.value)
        }
        #expect(unmasked == Self.env)
        #expect(manifest.summary?.contains("in the box copy (.env)") == true)
        #expect(manifest.summary?.contains("non-HTTPS") == true)
    }

    /// A `.env` is masked wherever it is; the other kinds skip dependency
    /// folders and deep paths, and templates are never read.
    @Test func candidatesReadEveryDotenvAndSkipTemplates() {
        let picked = BoxCopySecretMask.candidates([
            ".env", ".env.example", "api/.env.local", "node_modules/pkg/.env", ".venv/x/.env", ".git/config",
            "sub/.git/config", ".npmrc", "a/b/c/d/e/f/.env", "src/main.swift", "node_modules/pkg/.npmrc",
            "a/b/c/d/e/f/.npmrc", "sub/.git/x/.env",
        ])
        #expect(picked == [
            ".env", "api/.env.local", "node_modules/pkg/.env", ".venv/x/.env", ".git/config", ".npmrc",
            "a/b/c/d/e/f/.env",
        ])
    }

    @Test func theCageCopyIsMaskedInPlace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-mask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/x"), withIntermediateDirectories: true)
        try Self.env.write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: root.appendingPathComponent(".env").path)
        try "[remote \"origin\"]\n\turl = https://bot:ghp_abcdefghijklmnopqrstuvwxyz0123@github.com/o/r.git\n"
            .write(to: root.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        try "TOKEN=sk-proj-zzzzzzzzzzzzzzzzzzzzzzzz".write(
            to: root.appendingPathComponent("node_modules/x/.env"), atomically: true, encoding: .utf8)

        let manifest = try BoxCopySecretMask.maskTree(root: root, mint: BoxMaskMint.standard).get()
        let env = try String(contentsOf: root.appendingPathComponent(".env"), encoding: .utf8)
        #expect(env.contains("sk-proj-abcdefghijklmnopqrstuvwx") == false)
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(".env").path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o640)
        let config = try String(contentsOf: root.appendingPathComponent(".git/config"), encoding: .utf8)
        #expect(config.contains("ghp_abcdefghijklmnopqrstuvwxyz0123") == false)
        #expect(manifest.swaps.map(\.file).contains(".git/config"))
        let dependency = try String(contentsOf: root.appendingPathComponent("node_modules/x/.env"), encoding: .utf8)
        #expect(dependency.contains("sk-proj-zzzzzzzzzzzzzzzzzzzzzzzz") == false, "a .env is masked even in a dependency folder")
        // A second pass finds only placeholders and changes nothing.
        #expect(try BoxCopySecretMask.maskTree(root: root, mint: BoxMaskMint.standard).get().swaps.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".rv-mask-") }
        #expect(leftovers.isEmpty)
    }

    /// Homecoming never brings a placeholder home over the user's key.
    @Test func homecomingRestoresTheRealValuesFromTheSavedFile() throws {
        let (files, _) = BoxCopySecretMask.mask(files: [(".env", Self.env)], mint: BoxMaskMint.standard)
        let boxed = try #require(files.first).text
        #expect(BoxCopySecretMask.restore(boxText: boxed, savedText: Self.env, kind: .dotenv) == Self.env)
        // The agent added a line and changed the app name: kept, keys restored.
        let edited = boxed.replacingOccurrences(of: "APP_NAME=demo", with: "APP_NAME=demo2") + "\nDEBUG=1"
        let restored = BoxCopySecretMask.restore(boxText: edited, savedText: Self.env, kind: .dotenv)
        #expect(restored.contains("OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwx"))
        #expect(restored.contains("APP_NAME=demo2"))
        #expect(restored.contains("DEBUG=1"))
        #expect(restored.contains("rvph_") == false)
        // A key the agent replaced with its own value is the agent's.
        let replaced = boxed.replacingOccurrences(
            of: try #require(boxed.split(separator: "\n").first { $0.hasPrefix("OPENAI_API_KEY=") }),
            with: "OPENAI_API_KEY=sk-proj-NEWNEWNEWNEWNEWNEWNEWNEW")
        #expect(BoxCopySecretMask.restore(boxText: replaced, savedText: Self.env, kind: .dotenv)
            .contains("OPENAI_API_KEY=sk-proj-NEWNEWNEWNEWNEWNEWNEWNEW"))
    }

    /// A value masked for its shape, under a name that says nothing, comes
    /// home too: the placeholder no longer has the shape.
    @Test func homecomingRestoresWalletKeysAndSeedPhrases() throws {
        let phrase = "test test test test test test test test test test test junk"
        let stellar = "S" + String(repeating: "ABCDEFGHIJK", count: 5)
        let hex = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
        let env = "MNEMONIC=\"\(phrase)\"\nDEPLOYER=\(phrase)\nACCOUNT=\(stellar)\nDEPLOYER_PK=\(hex)\nPORT=3000\n"
        let (files, manifest) = BoxCopySecretMask.mask(files: [(".env", env)], mint: BoxMaskMint.standard)
        let boxed = try #require(files.first).text
        #expect(manifest.swaps.map(\.name) == ["MNEMONIC", "DEPLOYER", "ACCOUNT", "DEPLOYER_PK"])
        for value in [phrase, stellar, hex] { #expect(boxed.contains(value) == false) }
        #expect(BoxCopySecretMask.restore(boxText: boxed, savedText: env, kind: .dotenv) == env)
    }

    /// Windows line endings: "\r\n" is one `Character`, and a URL whose
    /// authority runs past it took the next line's `@` for its own.
    @Test(arguments: ["\n", "\r\n"]) func aLineAddedAfterAURLPasswordComesHome(end: String) {
        let saved = ["DB=postgres://u:pw@h", "MAIL=old@d", ""].joined(separator: end)
        let placeholder = SecretPlaceholder.mint(prefix: "").text
        let boxed = ["DB=postgres://u:\(placeholder)@h", "MAIL=old@d", "CC=new@d", ""].joined(separator: end)
        #expect(BoxCopySecretMask.restore(boxText: boxed, savedText: saved, kind: .dotenv) == saved + "CC=new@d" + end)
    }

    /// Every spelling the mask reads comes home byte for byte.
    @Test(arguments: [
        ("A_KEY=hunter1\r\nDB=postgres://a:pw1\r\nU=postgres://b:pw2@h\r\nPEM_KEY=\"x\r\ny\"\r\n", ProjectSecretMask.FileKind.dotenv),
        ("url = https://chris@github.com/o/r\nurl = https://ghp_abcdefghijklmnopqrst0123456789@github.com/o/r\n"
            + "url = https://0123456789abcdef0123456789abcdef01234567:x-oauth-basic@github.com/o/r\n"
            + "url = https://ghp_zyxwvutsrqponmlkjihg0123456789:pw3@github.com/o/r\n", .urlsOnly),
        ("machine h\n\tlogin me\n\tpassword \"hunter 2\"\nmachine i password\nhunter3\n", .netrc),
        ("machine h login ghp_abcdefghijklmnopqrst0123456789 password x-oauth-basic\r\n", .netrc),
        ("A_KEY=\"hunter1 \r\nB_KEY=\"C:\\hunter2\\\"\nC_KEY='a\r\nb'\nD_KEY='it's'\n", .dotenv),
    ])
    func homecomingRestoresEveryLayout(text: String, kind: ProjectSecretMask.FileKind) {
        let path = [.dotenv: ".env", .urlsOnly: ".git/config", .netrc: ".netrc"][kind] ?? ""
        let (files, manifest) = BoxCopySecretMask.mask(files: [(path, text)], mint: BoxMaskMint.standard)
        #expect(manifest.swaps.isEmpty == false)
        for swap in manifest.swaps { #expect(files[0].text.contains(swap.value) == false || swap.value == "x-oauth-basic") }
        #expect(BoxCopySecretMask.restore(boxText: files[0].text, savedText: text, kind: kind) == text)
    }

    /// The tree comes back byte for byte, a byte-order mark included, and a
    /// line the agent removed never sends one site's token to another.
    @Test func homecomingKeepsBytesAndMatchesTokensToTheirSite() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("rv-bytes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved"), box = base.appendingPathComponent("box")
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("A_KEY=hunter1\r\nB=2\n\rC_KEY='x\ny'".utf8)
        for root in [saved, box] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try bytes.write(to: root.appendingPathComponent(".env"))
        }
        _ = try BoxCopySecretMask.maskTree(root: box, mint: BoxMaskMint.standard).get()
        let boxed = try Data(contentsOf: box.appendingPathComponent(".env"))
        #expect(boxed != bytes && boxed.starts(with: [0xEF, 0xBB, 0xBF]))
        #expect(BoxCopySecretMask.unmaskTree(boxRoot: box.path, savedRoot: saved.path))
        #expect(try Data(contentsOf: box.appendingPathComponent(".env")) == bytes)

        let hub = "https://ghp_abcdefghijklmnopqrst0123456789@github.com\n"
        let lab = "https://glpat-abcdefghijklmnopqrst0123456789@gitlab.com\n"
        let masked = BoxCopySecretMask.mask(files: [(".git-credentials", hub + lab)], mint: BoxMaskMint.standard).files[0].text
        let kept = String(masked.split(separator: "\n")[1]) + "\n"
        #expect(BoxCopySecretMask.restore(boxText: kept, savedText: hub + lab, kind: .urlsOnly) == lab)
        let moved = kept.replacingOccurrences(of: "gitlab.com", with: "gitlab.com/o/r")
        #expect(BoxCopySecretMask.restore(boxText: moved, savedText: hub + lab, kind: .urlsOnly)
            == lab.replacingOccurrences(of: "gitlab.com", with: "gitlab.com/o/r"))
    }

    /// The real value is with the gateway: a request carrying the placeholder
    /// goes upstream with the key, and only for the masked name's upstream.
    @Test func theGatewaySwapsAMaskedKeyBack() throws {
        let fixture = try SecretsFixture(#"{"version":1,"secrets":[]}"#)
        defer { fixture.tearDown() }
        let upstream = RecordingUpstream()
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: SecretResolver { _ in .failure(.notFound("none")) },
            transport: upstream.transport, peers: .fixed(.member), workspace: "W1")
        defer { broker.stop() }
        let (files, manifest) = BoxCopySecretMask.mask(files: [(".env", Self.env)], mint: BoxMaskMint.standard)
        let lease = broker.leaseMasked(manifest)
        #expect(lease.placeholders.count == 1, "only names rv knows an upstream for")
        let baseURL = try #require(lease.environment.first { $0.name == "OPENAI_BASE_URL" }?.value)
        #expect(baseURL.hasSuffix("/s/OPENAI_API_KEY"))
        broker.bind(lease, processGroup: testProcessGroup)
        let env = try #require(files.first).text
        let placeholder = try #require(manifest.swaps.first { $0.name == "OPENAI_API_KEY" }).placeholder
        #expect(env.contains(placeholder.text))
        let port = try #require(broker.gatewayPort)
        let reply = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/v1/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(reply.status == 200)
        let sent = try #require(upstream.requests.first)
        #expect(sent.headers["authorization"] == "Bearer sk-proj-abcdefghijklmnopqrstuvwx")
        // One box copy, one placeholder: a second runtime launched while the
        // first holds it gets no swap (the gateway answers to one runtime).
        #expect(broker.leaseMasked(manifest).placeholders.isEmpty)
        broker.revoke(lease)
        #expect(broker.leaseMasked(manifest).placeholders.count == 1, "freed when that runtime ends")
    }

    /// A base-URL variable the launch already sets (the agent's own login)
    /// is never overridden, and that key gets no swap.
    @Test func aBaseURLTheLaunchAlreadySetsIsLeftAlone() throws {
        let fixture = try SecretsFixture(#"{"version":1,"secrets":[]}"#)
        defer { fixture.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: SecretResolver { _ in .failure(.notFound("none")) },
            transport: RecordingUpstream().transport, peers: .fixed(.member), workspace: "W1")
        defer { broker.stop() }
        let (_, manifest) = BoxCopySecretMask.mask(files: [(".env", Self.env)], mint: BoxMaskMint.standard)
        let lease = broker.leaseMasked(manifest, taken: ["OPENAI_BASE_URL"])
        #expect(lease.placeholders.isEmpty)
        #expect(lease.environment.isEmpty)
        let merged = SecretLease(placeholders: [], environment: [("A", "1")]).merging(broker.leaseMasked(manifest))
        #expect(merged.environment.map { $0.name } == ["A", "OPENAI_BASE_URL"])
        #expect(merged.placeholders.count == 1)
    }

    /// Cage homecoming: the review shows a file that differs only by its
    /// masked keys as unchanged, and publish puts the real values back
    /// first, keeping what the agent did change.
    @Test func theCageCopyComesHomeWithTheRealKeys() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("rv-unmask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved")
        let box = base.appendingPathComponent("box")
        for root in [saved, box] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("api"), withIntermediateDirectories: true)
            try Self.env.write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
            try Self.env.write(to: root.appendingPathComponent("api/.env.local"), atomically: true, encoding: .utf8)
        }
        let started = Date()
        Thread.sleep(forTimeInterval: 0.02)
        let manifest = try BoxCopySecretMask.maskTree(root: box, mint: BoxMaskMint.standard).get()
        #expect(Set(manifest.swaps.map(\.file)) == [".env", "api/.env.local"])

        // Untouched apart from the mask: the review lists nothing.
        let review = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: started).get()
        #expect(review.isEmpty)

        // The agent edits one masked file.
        let local = box.appendingPathComponent("api/.env.local")
        try (String(contentsOf: local, encoding: .utf8) + "\nDEBUG=1\n").write(to: local, atomically: true, encoding: .utf8)
        let edited = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: started).get()
        #expect(edited.items.map(\.id) == ["api/.env.local"])

        #expect(BoxCopySecretMask.unmaskTree(boxRoot: box.path, savedRoot: saved.path))
        #expect(try String(contentsOf: box.appendingPathComponent(".env"), encoding: .utf8) == Self.env)
        let home = try String(contentsOf: local, encoding: .utf8)
        #expect(home.contains("OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwx"))
        #expect(home.contains("DEBUG=1"))
        #expect(home.contains("rvph_") == false)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: box.path).filter {
            BoxHomecomingApply.isUnfinishedCopy($0)
        }
        #expect(leftovers.isEmpty)
    }

    /// The box can't steer the unmask through a link: a masked name that is
    /// now a symlink (or sits under one) is not followed or written.
    @Test func unmaskNeverFollowsALink() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("rv-unmask-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved")
        let box = base.appendingPathComponent("box")
        let outside = base.appendingPathComponent("outside")
        for root in [saved, box, outside] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: saved.appendingPathComponent("api"), withIntermediateDirectories: true)
        try Self.env.write(to: saved.appendingPathComponent("api/.env"), atomically: true, encoding: .utf8)
        let (files, _) = BoxCopySecretMask.mask(files: [("api/.env", Self.env)], mint: BoxMaskMint.standard)
        try files[0].text.write(to: outside.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: box.appendingPathComponent("api"), withDestinationURL: outside)
        #expect(BoxCopySecretMask.unmaskTree(boxRoot: box.path, savedRoot: saved.path))
        #expect(try String(contentsOf: outside.appendingPathComponent(".env"), encoding: .utf8) == files[0].text)
    }
}
