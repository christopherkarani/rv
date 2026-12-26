import RVTestLaws
import Testing
@testable import RVDomain

/// `SecretPathGate` may only turn away paths no rule matches. The paths here
/// are made from the catalog's own rules, so a new rule is covered the day it
/// is added.
@Suite("Secret path gate")
struct SecretPathGateTests {
    /// Every spelling of one rule the matcher is known to take.
    private static func spellings(of kind: SecretPathKind) -> [String] {
        let shape: String
        switch kind {
        case .basename(let name): shape = name
        case .envVariant: shape = ".env.local"
        case .homeSuffix(let parts), .hostAuth(let parts): shape = parts.joined(separator: "/")
        }
        let doubled = shape.split(separator: "/").joined(separator: "//")
        var paths: [String] = []
        for home in ["", "/", "/home/me/", "~/", "$HOME/", "${HOME}/", "./", "../../", "a b/", "é/"] {
            for end in ["", "/", "//"] {
                paths.append("\(home)\(shape)\(end)")
                paths.append("\(home)\(doubled)\(end)")
            }
        }
        return paths
    }

    @Test("every rule of the catalog gets through, in every spelling it matches")
    func everyRuleGetsThrough() {
        let catalog = SecretPathCatalog.dayOne
        let gate = SecretPathGate(catalog.rules)
        for rule in catalog.rules {
            for path in Self.spellings(of: rule.kind) {
                #expect(rule.kind.matches(path), "\(path)")
                #expect(gate.mayMatch(path), "\(rule.pattern) \(path)")
                #expect(gate.mayMatch(path.uppercased()), "\(rule.pattern) \(path.uppercased())")
                #expect(catalog.firstMatch(of: path) == catalog.matchByRule(path), "\(path)")
            }
        }
    }

    @Test("an ordinary path is turned away without asking the rules")
    func ordinaryPathsStop() {
        let gate = SecretPathGate(SecretPathCatalog.dayOne.rules)
        for path in [
            "", "/", "README.md", "/home/me/app/Sources/Main.swift", "/home/me/app/node_modules/.bin/tsc",
            "/home/me/app/.claude/worktrees/x/README.md", "/home/me/.config/fish/config.fish", "/home/me/app/dist/",
            "/home/me/app/.environment", "/home/me/app/credentials.ts", "/home/me/app/my.env",
        ] {
            #expect(gate.mayMatch(path) == false, "\(path)")
        }
    }

    @Test("a rule the gate cannot read keeps it open")
    func unreadableRules() {
        for kind in [
            SecretPathKind.basename(""), .basename("/"), .basename("a/b"), .basename("clé"), .homeSuffix([]),
            .homeSuffix(["a/b", "c"]), .hostAuth(["a", ""]),
        ] {
            let rule = SecretPathRule(pattern: "x", kind: kind, category: .host, reason: "")
            #expect(SecretPathGate([rule]).mayMatch("README.md"), "\(kind)")
        }
        #expect(SecretPathGate([]).mayMatch("README.md") == false)
    }

    @Test("changed rules change the gate")
    func rulesChange() {
        var catalog = SecretPathCatalog.empty
        #expect(catalog.firstMatch(of: "a/vault.key") == nil)
        catalog.rules.append(SecretPathRule(pattern: "v", kind: .basename("vault.key"), category: .host, reason: ""))
        #expect(catalog.firstMatch(of: "a/vault.key")?.pattern == "v")
    }

    @Test("same answer as asking every rule, on random paths")
    func sameAsTheRules() {
        var random = SplitMix64(seed: 20_261_224)
        let names = SecretPathCatalog.dayOne.rules.flatMap { rule -> [String] in
            switch rule.kind {
            case .basename(let name): [name]
            case .envVariant: [".env.", ".env.local", ".env.example", ".env.sample.x"]
            case .homeSuffix(let parts), .hostAuth(let parts): parts + [parts.joined(separator: "/")]
            }
        }
        let others = [
            "", ".", "..", "~", "$HOME", "${HOME}", "home", "src", "workspaces", "cache", "tmp", "a.swift", "é", "K",
            "\u{301}", "\u{212A}", "ſ", "İ", "\r\n", " ", "\0", "日本",
        ]
        let catalog = SecretPathCatalog.dayOne
        var matched = 0
        for _ in 0..<20_000 {
            var path = random.below(2) == 0 ? "/" : ""
            for _ in 0...random.below(5) {
                var name = random.below(3) == 0 ? names[random.below(names.count)] : others[random.below(others.count)]
                switch random.below(12) {
                case 0: name = name.uppercased()
                case 1: name += "."
                case 2: name += others[random.below(others.count)]
                case 3: name = String(name.dropLast())
                default: break
                }
                path += name + (random.below(8) == 0 ? "//" : "/")
            }
            if random.below(3) != 0 { path = String(path.dropLast()) }
            let expected = catalog.matchByRule(path)
            if expected != nil { matched += 1 }
            #expect(catalog.firstMatch(of: path) == expected, "\(path.debugDescription)")
        }
        #expect(matched > 2_000)
    }
}
