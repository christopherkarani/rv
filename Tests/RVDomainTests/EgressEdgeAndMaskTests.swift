import Foundation
import Testing

@testable import RVDomain

/// Plan pieces 4.5, 4.6 and 5.3.
@Suite("Unknown-host meter, no-route line, project secret mask")
struct EgressEdgeAndMaskTests {
    // MARK: 4.5

    @Test func knownHostsAreNotCounted() {
        var meter = UnknownHostUploadMeter()
        #expect(meter.record(host: "objects.githubusercontent.com", bytes: 10_000_000) == .known)
        #expect(meter.record(host: "API.Anthropic.com", bytes: 10_000_000) == .known)
        #expect(KnownDeveloperHosts.contains("evilgithub.com") == false)
    }

    @Test func smallUploadsPassThenTheCrossingAsksOnce() {
        var meter = UnknownHostUploadMeter()
        #expect(meter.record(host: "paste.example", bytes: 100 * 1024) == .counting(total: 100 * 1024))
        #expect(meter.record(host: "paste.example", bytes: 156 * 1024) == .counting(total: 256 * 1024))
        #expect(meter.record(host: "paste.example", bytes: 1) == .askNow(total: 256 * 1024 + 1))
        #expect(meter.record(host: "PASTE.example", bytes: 1) == .awaitingAnswer)
        // Another host has its own count.
        #expect(meter.record(host: "other.example", bytes: 1) == .counting(total: 1))
        meter.answer(.allowed, for: "paste.example")
        #expect(meter.record(host: "paste.example", bytes: 50_000_000) == .allowed)
        meter.answer(.refused, for: "other.example")
        #expect(meter.record(host: "other.example", bytes: 1) == .refused)
    }

    @Test func countsNeverOverflow() {
        var meter = UnknownHostUploadMeter(threshold: .max)
        _ = meter.record(host: "x.example", bytes: .max)
        #expect(meter.record(host: "x.example", bytes: .max) == .counting(total: .max))
        #expect(meter.record(host: "x.example", bytes: -5) == .counting(total: .max))
    }

    @Test func theQuestionIsPlain() {
        #expect(UnknownHostUploadMeter.question(host: "paste.example", total: 300 * 1024)
            == "The box has sent 300 KB to paste.example, a host rv hasn't seen. Let this project keep sending to it?")
    }

    // MARK: 4.6

    @Test(arguments: [
        ("192.168.1.10", 443, EgressNoRoute.lan),
        ("10.0.0.5", 80, EgressNoRoute.lan),
        ("[fe80::1]", 443, EgressNoRoute.lan),
        ("printer.local", 631, EgressNoRoute.lan),
        ("github.com", 22, EgressNoRoute.ssh),
        ("8.8.8.8", 443, nil),
        ("intranet.corp", 443, nil),
    ])
    func noRouteLine(host: String, port: Int, expected: String?) {
        #expect(EgressNoRoute.line(host: host, port: port) == expected)
    }

    // MARK: 5.3

    static func mint(_ name: String, _ value: String, _ prefix: String) -> String? {
        prefix + "rvph_" + String(repeating: "0", count: 32)
    }

    static let placeholder = "rvph_" + String(repeating: "0", count: 32)

    @Test func dotenvSecretsBecomePlaceholdersKeepingShape() {
        let text = """
            # comment KEY=abc
            NODE_ENV=production
            PORT=3000
            export OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123456789
            ANTHROPIC_API_KEY="sk-ant-api03-abcdefghijklmnopqrstuvwxyz" # prod
            STRIPE_SECRET='sk_live_123456789012345678'
            SESSION_SECRET=hunter2hunter2 # inline
            AWS_ACCESS_KEY_ID=AKIAABCDEFGHIJKLMNOP
            PUBLIC_KEY=pk_live_visible
            """
        let masked = ProjectSecretMask.mask(text, kind: .dotenv, mint: Self.mint)
        let lines = masked.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == "# comment KEY=abc")
        #expect(lines[1] == "NODE_ENV=production")
        #expect(lines[2] == "PORT=3000")
        #expect(lines[3] == "export OPENAI_API_KEY=sk-proj-\(Self.placeholder)")
        #expect(lines[4] == "ANTHROPIC_API_KEY=\"sk-ant-api03-\(Self.placeholder)\" # prod")
        #expect(lines[5] == "STRIPE_SECRET='sk_live_\(Self.placeholder)'")
        #expect(lines[6] == "SESSION_SECRET=\(Self.placeholder) # inline")
        // A key id is an identifier; the AWS gateway handles AWS keys.
        #expect(lines[7] == "AWS_ACCESS_KEY_ID=AKIAABCDEFGHIJKLMNOP")
        #expect(lines[8] == "PUBLIC_KEY=pk_live_visible")
        #expect(masked.names == ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "STRIPE_SECRET", "SESSION_SECRET"])
    }

    // The phrase and key every local Ethereum chain ships with, and a made-up Stellar secret.
    static let phrase = "test test test test test test test test test test test junk"
    static let walletKey = "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    static let stellarSecret = "S" + String(repeating: "ABCDEFGHIJK", count: 5)

    @Test(arguments: [
        ("MNEMONIC", phrase), ("SEED_PHRASE", phrase), ("WALLET_SEED", phrase), ("DEPLOYER", phrase),
        ("MNEMONIC", "short one"), ("DEPLOYER_PK", "0x" + walletKey), ("DEPLOYER", walletKey),
        ("PRIVATEKEY", walletKey), ("SECRETKEY", "abc123"), ("WALLET_SEED", walletKey),
        ("STELLAR_SEED", stellarSecret), ("STELLAR_ACCOUNT", stellarSecret), ("SOLANA_KEYPAIR", "[12,34,56]"),
    ])
    func walletKeysAndSeedPhrasesAreMasked(name: String, value: String) {
        for quote in ["", "\""] {
            let line = "\(name)=\(quote)\(value)\(quote)"
            let masked = ProjectSecretMask.mask(line, kind: .dotenv, mint: Self.mint)
            #expect(masked.text == "\(name)=\(quote)\(Self.placeholder)\(quote)", "\(name)")
            #expect(masked.names == [name])
        }
    }

    @Test(arguments: [
        "DB_SEED=true", "RANDOM_SEED=42", "SEED=1234567890", "WALLET_ADDRESS=0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
        "STELLAR_NETWORK_PASSPHRASE=Test SDF Network ; September 2015",
        "STELLAR_ACCOUNT=GABCDEFGHIJKABCDEFGHIJKABCDEFGHIJKABCDEFGHIJKABCDEFGHIJK",
        "DEPLOY_TX_HASH=0x\(walletKey)", "DEPLOYER_TX_HASH=0x\(walletKey)", "IMAGE_DIGEST=\(walletKey)",
        "TAGLINE=The box your agent works in, with nothing of yours at risk today",
    ])
    func publicChainValuesStay(line: String) {
        let masked = ProjectSecretMask.mask(line, kind: .dotenv, mint: Self.mint)
        #expect(masked.text == line)
        #expect(masked.names.isEmpty)
    }

    @Test func aMultilineQuotedKeyIsOnePlaceholder() {
        let text = "PRIVATE_KEY=\"-----BEGIN KEY-----\nabc\n-----END KEY-----\"\nNEXT=1"
        let masked = ProjectSecretMask.mask(text, kind: .dotenv, mint: Self.mint)
        #expect(masked.text == "PRIVATE_KEY=\"\(Self.placeholder)\"\nNEXT=1")
    }

    @Test func urlPasswordsAreMaskedAlone() {
        let text = "DATABASE_URL=postgres://app:s3cret@db.internal:5432/app\nREPO=https://github.com/o/r"
        let masked = ProjectSecretMask.mask(text, kind: .dotenv, mint: Self.mint)
        #expect(masked.text == "DATABASE_URL=postgres://app:\(Self.placeholder)@db.internal:5432/app\nREPO=https://github.com/o/r")
        #expect(masked.names == ["url password"])
    }

    @Test func gitConfigRemoteTokens() {
        let text = "[remote \"origin\"]\n\turl = https://x-access-token:ghp_abcdefghijklmnopqrstuvwxyz0123456789@github.com/o/r.git"
        let masked = ProjectSecretMask.mask(text, kind: .urlsOnly, mint: Self.mint)
        #expect(masked.text.hasSuffix("https://x-access-token:ghp_\(Self.placeholder)@github.com/o/r.git"))
        #expect(ProjectSecretMask.kind(ofPath: ".git/config") == .urlsOnly)
    }

    @Test func npmrcNetrcAndPypirc() {
        let npmrc = ProjectSecretMask.mask("//registry.npmjs.org/:_authToken=npm_abcdefghijklmnopqrstuvwxyz\nsave-exact=true", kind: .npmrc, mint: Self.mint)
        #expect(npmrc.text == "//registry.npmjs.org/:_authToken=npm_\(Self.placeholder)\nsave-exact=true")
        let env = ProjectSecretMask.mask("//r/:_authToken=${NPM_TOKEN}", kind: .npmrc, mint: Self.mint)
        #expect(env.names.isEmpty)
        let netrc = ProjectSecretMask.mask("machine api.example.com login me password hunter2", kind: .netrc, mint: Self.mint)
        #expect(netrc.text == "machine api.example.com login me password \(Self.placeholder)")
        let pypirc = ProjectSecretMask.mask("[pypi]\nusername = __token__\npassword = pypi-AgEIcHlwaS5vcmc", kind: .pypirc, mint: Self.mint)
        #expect(pypirc.text.hasSuffix("password = pypi-\(Self.placeholder)"))
    }

    /// A file saved on Windows (`\r\n`, a byte-order mark) hides nothing,
    /// and everything but the key keeps its bytes.
    @Test func windowsFilesAreMaskedLineByLine() {
        let key = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789", token = "npm_abcdefghijklmnopqrstuvwxyz"
        for (text, kind, names) in [
            ("\u{FEFF}A_KEY=\(key)\r\n# app\r\nPORT=1\r\nB_KEY=\(key) \r\nC_KEY=\"\(key)\"\r\nEND=1\r\n",
                ProjectSecretMask.FileKind.dotenv, ["A_KEY", "B_KEY", "C_KEY"]),
            ("FOO=1\rA_KEY=\(key)\rEND=1", .dotenv, ["A_KEY"]),
            ("a=1\r\n//r/:_authToken=\(token)\r\nb=1\r\n", .npmrc, ["_authToken"]),
            ("[a]\r\n\turl = https://x:\(token)@h/r\r\n[b]\r\n", .urlsOnly, ["url password"]),
        ] {
            let masked = ProjectSecretMask.mask(text, kind: kind, mint: Self.mint)
            #expect(masked.names == names)
            #expect(masked.text == text.replacingOccurrences(of: key, with: "sk-proj-" + Self.placeholder)
                .replacingOccurrences(of: token, with: "npm_" + Self.placeholder))
        }
        // A key across lines is one value, its line endings included.
        var value = ""
        let pem = "PRIVATE_KEY=\"a\r\nb\"\r\nNEXT=1"
        let masked = ProjectSecretMask.mask(pem, kind: .dotenv) { _, found, _ in value = found; return "X" }
        #expect(value == "a\r\nb")
        #expect(masked.text == "PRIVATE_KEY=\"X\"\r\nNEXT=1")
    }

    /// A quote that never closes, or closes too early, hides no part of the key.
    @Test(arguments: [
        ("A_KEY=\"hunter1 # x \nB=1", "A_KEY=\"@ \nB=1", ["A_KEY"]),
        (#"A_KEY="C:\hunter1\""# + "\nB_KEY=\"hunter2\"\n", "A_KEY=\"@\nB_KEY=\"@\"\n", ["A_KEY", "B_KEY"]),
        ("A_KEY='hunter1'hunter2'", "A_KEY='@", ["A_KEY"]),
        ("A_KEY='hunter1'  # mine", "A_KEY='@'  # mine", ["A_KEY"]),
        ("NAME=\"it", "NAME=\"it", []),
    ])
    func oddQuotesInADotenv(text: String, expected: String, names: [String]) {
        let masked = ProjectSecretMask.mask(text, kind: .dotenv, mint: Self.mint)
        #expect(masked.text == expected.replacingOccurrences(of: "@", with: Self.placeholder))
        #expect(masked.names == names)
    }

    @Test(arguments: [
        // A token in the user's place, with or without a stand-in password.
        ("https://ghp_abcdefghijklmnopqrstuvwxyz0123456789@github.com/o/r.git", ["url token"]),
        ("https://ghp_abcdefghijklmnopqrstuvwxyz0123456789:@github.com/o/r.git", ["url token"]),
        ("https://ghp_abcdefghijklmnopqrstuvwxyz0123456789:x-oauth-basic@github.com/o/r", ["url token", "url password"]),
        ("https://0123456789abcdef0123456789abcdef01234567@github.com/o/r", ["url token"]),
        ("https://me:ghp_abcdefghijklmnopqrstuvwxyz0123456789@github.com/o/r", ["url password"]),
        // Login names stay readable.
        ("https://chris@github.com/o/r", []),
        ("https://chris.karani1990%40example.com@dev.azure.com/o/r", []),
        ("ssh://git@github.com/o/r", []),
        ("postgres://application_user_2024@db/app", []),
    ])
    func tokensInTheUserPartOfAURL(url: String, names: [String]) {
        let masked = ProjectSecretMask.mask("\turl = \(url)\n", kind: .urlsOnly, mint: Self.mint)
        #expect(masked.names == names)
        #expect(masked.text.contains("ghp_abc") == false && masked.text.contains("0123456789abcdef") == false)
        #expect((masked.text == "\turl = \(url)\n") == names.isEmpty)
    }

    @Test(arguments: [
        ("machine h\n\tlogin me\n\tpassword hunter2\n", "machine h\n\tlogin me\n\tpassword @\n"),
        ("machine h login me password\n  hunter2\nmachine i\tpassword\thunter3", "machine h login me password\n  @\nmachine i\tpassword\t@"),
        ("machine h\r\nlogin me\r\npassword hunter2\r\n", "machine h\r\nlogin me\r\npassword @\r\n"),
        ("machine h login password password hunter2", "machine h login password password @"),
        ("machine h password \"a \\\" b\" login me", "machine h password \"@\" login me"),
        ("default login anonymous", "default login anonymous"),
        ("machine h login ghp_abcdefghijklmnopqrstuvwxyz password x", "machine h login ghp_@ password @"),
    ])
    func netrcPasswordsOnAnyLayout(text: String, expected: String) {
        let masked = ProjectSecretMask.mask(text, kind: .netrc, mint: Self.mint)
        #expect(masked.text == expected.replacingOccurrences(of: "@", with: Self.placeholder))
    }

    @Test(arguments: [
        (".env", ProjectSecretMask.FileKind.dotenv), ("config/.env.local", .dotenv), ("prod.env", .dotenv),
        (".npmrc", .npmrc), (".netrc", .netrc), (".pypirc", .pypirc), (".git-credentials", .urlsOnly),
    ])
    func readsTheseFiles(path: String, kind: ProjectSecretMask.FileKind) {
        #expect(ProjectSecretMask.kind(ofPath: path) == kind)
    }

    @Test(arguments: [".env.example", ".env.sample", ".env.schema", "README.md", "env.ts"])
    func leavesTemplatesAlone(path: String) {
        #expect(ProjectSecretMask.kind(ofPath: path) == nil)
    }

    @Test func summaryLine() {
        #expect(ProjectSecretMask.summary(count: 0, files: [], urlPasswords: false) == nil)
        #expect(ProjectSecretMask.summary(count: 3, files: [".env", ".npmrc"], urlPasswords: false)
            == "rv masked 3 keys in the box copy (.env, .npmrc).")
        #expect(ProjectSecretMask.summary(count: 1, files: [".env"], urlPasswords: true)?.contains("non-HTTPS") == true)
    }

    @Test func mintCanDecline() {
        let masked = ProjectSecretMask.mask("API_KEY=abc123abc123", kind: .dotenv) { _, _, _ in nil }
        #expect(masked.text == "API_KEY=abc123abc123")
        #expect(masked.names.isEmpty)
    }
}
