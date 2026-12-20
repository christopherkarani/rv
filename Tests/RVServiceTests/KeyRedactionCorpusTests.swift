import Foundation
import Testing
import RVDomain

/// Fake keys of every shape rv knows, in every place a command carries one,
/// must come out of `CommandLineRedaction` hidden. Keys are built at run
/// time from a prefix and a seeded random tail, so no key-shaped literal
/// sits in the source.
struct KeyRedactionCorpusTests {
    /// A small seeded generator: the same keys on every run.
    struct Seeded {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }

        mutating func string(_ count: Int, from alphabet: String) -> String {
            let characters = Array(alphabet)
            return String((0..<count).map { _ in characters[Int(next() % UInt64(characters.count))] })
        }
    }

    static let alphanumeric = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    static let upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0234567"
    static let hex = "0123456789abcdef"

    struct Shape: Sendable, CustomTestStringConvertible {
        let name: String
        let make: @Sendable (inout Seeded) -> String
        var testDescription: String { name }
    }

    /// One fake key per issuer shape. A tail always holds a digit and a
    /// letter, as a real key's does.
    static let shapes: [Shape] = {
        func tail(_ prefix: String, _ count: Int, _ alphabet: String = alphanumeric) -> Shape {
            // Start with a digit and a letter of the issuer's alphabet.
            let start = alphabet == upper ? "7Q" : "7a"
            return Shape(name: prefix) { random in prefix + start + random.string(count - 2, from: alphabet) }
        }
        return [
            tail("ghp_", 36), tail("gho_", 36), tail("ghu_", 36), tail("ghs_", 36), tail("ghr_", 36),
            Shape(name: "github_pat_") { "github_pat_11A" + $0.string(22, from: alphanumeric) + "_" + $0.string(59, from: alphanumeric) },
            tail("sk-", 48), tail("sk-proj-", 64), tail("sk-ant-api03-", 80),
            tail("sk_" + "live_", 24), tail("rk_" + "live_", 24), tail("whsec_", 32),
            Shape(name: "xoxb-") { "xoxb-1234567890-" + $0.string(24, from: alphanumeric) },
            Shape(name: "xapp-") { "xapp-1-A0" + $0.string(30, from: alphanumeric) },
            tail("glpat-", 20), tail("glptt-", 40),
            tail("AKIA", 16, upper), tail("ASIA", 16, upper),
            tail("AIza", 35), tail("ya29.", 60),
            tail("dop_v1_", 64, hex), tail("hvs.", 90), tail("fo1_", 43), tail("sbp_", 40, hex),
            tail("napi_", 64), tail("pscale_tkn_", 43), tail("nfp_", 36), tail("rnd_", 32),
            tail("tskey-", 40), tail("dckr_pat_", 27), tail("pul-", 40, hex), tail("ops_", 60),
            tail("hf_", 34), tail("gsk_", 52), tail("r8_", 37), tail("pplx-", 48), tail("xai-", 80),
            tail("lsv2_pt_", 50),
            Shape(name: "SG.") { "SG." + $0.string(22, from: alphanumeric) + "." + $0.string(43, from: alphanumeric) },
            tail("shpat_", 32, hex), tail("lin_api_", 40), tail("ntn_", 46), tail("secret_", 43),
            tail("PMAK-", 59), tail("dapi", 32, hex), tail("sntryu_", 64, hex), tail("glsa_", 40),
            tail("phx_", 43), tail("figd_", 40), tail("sq0atp-", 22), tail("EAAA", 60),
            tail("ATATT", 60), tail("ATBB", 32), tail("AGE-SECRET-KEY-1", 58, upper),
            tail("npm_", 36), tail("pypi-", 80),
            Shape(name: "jwt") { random in
                "eyJ" + "hbGciOiJIUzI1NiJ9." + "eyJ" + random.string(40, from: alphanumeric) + "." + random.string(43, from: alphanumeric)
            },
            // No prefix at all: left to the randomness check.
            Shape(name: "random base62, 40") { "Q7" + $0.string(38, from: alphanumeric) },
            Shape(name: "random hex, 32") { "a1" + $0.string(30, from: hex) },
            Shape(name: "random hex, 48") { "f9" + $0.string(46, from: hex) },
        ]
    }()

    /// The places a key travels in a command. `KEY` is replaced by the key.
    static let places: [String] = [
        "deploy KEY",
        "deploy --value KEY --env prod",
        "FOO=KEY ./run",
        "export SETTING=KEY",
        "curl -H 'X-Custom: KEY' https://api.example.com",
        "curl https://api.example.com/v1?foo=1&k=KEY",
        #"curl -d '{"value":"KEY"}' https://api.example.com"#,
        #"curl -d 'a=1&b=KEY' https://api.example.com"#,
        "echo KEY | gh auth login --with-token",
        #"sh -c "deploy 'KEY'""#,
        "printf '%s' \"KEY\" > /tmp/x",
        "git remote add origin https://KEY@github.com/org/repo.git",
    ]

    @Test(arguments: shapes)
    func everyShapeIsHiddenEverywhere(_ shape: Shape) {
        var random = Seeded(state: UInt64(shape.name.utf8.reduce(17) { $0 &* 31 &+ UInt64($1) }))
        for place in Self.places {
            let key = shape.make(&random)
            let shown = CommandLineRedaction.redact(place.replacingOccurrences(of: "KEY", with: key))
            #expect(shown.contains(key) == false, "\(shape.name) in \(place): \(shown)")
            // No long piece of the key is left either.
            #expect(Self.longestCommonRun(shown, key) < 12, "\(shape.name) in \(place): \(shown)")
        }
    }

    /// Random keys with no prefix: the redactor alone hides nearly all,
    /// and the redactor plus `SecretResidue` leaves none to be sent.
    @Test(arguments: [20, 24, 32, 40, 64])
    func randomKeysWithNoPrefix(_ length: Int) {
        var random = Seeded(state: UInt64(length))
        var hidden = 0
        let trials = 2_000
        for _ in 0..<trials {
            let key = random.string(length, from: Self.alphanumeric)
            guard key.contains(where: \.isNumber), key.contains(where: \.isLetter) else { continue }
            let shown = CommandLineRedaction.redact("deploy --value \(key)")
            if shown.contains(key) == false {
                hidden += 1
            } else {
                #expect(SecretResidue.mayHoldSecret(shown), "would be sent: \(shown)")
            }
        }
        #expect(Double(hidden) / Double(trials) >= (length >= 32 ? 0.97 : 0.90))
    }

    @Test(arguments: [
        // Git commits, digests, UUIDs, versions, builds.
        "git checkout 3f2c9a1b7d4e5f60718293a4b5c6d7e8f9012345",
        "git show 3f2c9a1",
        "docker pull ghcr.io/org/app@sha256:9b2f4c1e0d3a5b6c7d8e9f00112233445566778899aabbccddeeff0011223344",
        "kubectl delete pod web-7f9c8d6b5-x2k4p",
        "rv log 123e4567-e89b-12d3-a456-426614174000",
        "pip install torch==2.5.1+cu121",
        "swift test --filter CommandLineRedactionTests",
        "swift test --filter ServiceRuntimeAnalyticsTests",
        "xcodebuild -scheme MyApp2 -destination 'platform=iOS Simulator,name=iPhone 16 Pro'",
        "ls ~/Library/Developer/Xcode/DerivedData/rv-abcdefghijklmnopqrstuvwxyz",
        "brew install python@3.12",
        "npm install @aws-sdk/client-s3@3.556.0",
        "cd /Users/chris/CodingProjects/rv && git status",
        "gh pr view 804 --json title,body",
        "rustup target add x86_64-unknown-linux-gnu",
        "curl -fsSL https://rykanv.com/install | sh",
        "date +%Y%m%dT%H%M%SZ",
        "openssl dgst -sha256 Package.swift",
    ])
    func ordinaryCommandsStayReadable(_ command: String) {
        #expect(CommandLineRedaction.redact(command) == command)
    }

    @Test func queryAndFormSecretsAreHidden() {
        #expect(CommandLineRedaction.redact("curl 'https://x.example/cb?state=1&access_token=abc123&x=2'")
            == "curl 'https://x.example/cb?state=1&access_token=[redacted]&x=2'")
        #expect(CommandLineRedaction.redact("curl -d 'user=bob&password=hunter2' https://x.example")
            == "curl -d 'user=bob&password=[redacted]' https://x.example")
        #expect(CommandLineRedaction.redact(#"az storage list --connection-string "DefaultEndpointsProtocol=https;AccountName=a;AccountKey=hunter2abc""#)
            .contains("hunter2abc") == false)
    }

    static func longestCommonRun(_ text: String, _ key: String) -> Int {
        let a = Array(text), b = Array(key)
        var best = 0
        var previous = [Int](repeating: 0, count: b.count + 1)
        for i in 1...max(a.count, 1) where a.isEmpty == false {
            var current = [Int](repeating: 0, count: b.count + 1)
            for j in 1...b.count where a[i - 1] == b[j - 1] {
                current[j] = previous[j - 1] + 1
                best = max(best, current[j])
            }
            previous = current
        }
        return best
    }
}
