import Foundation
import RVTestLaws
import Testing
import RVDomain
import RVEngine
import RVPacks

/// Stage 0 of the shell-parse migration: `ShellSyntax` runs beside the
/// legacy lexers and decides nothing. These tests measure it against them.
///
/// - Every corpus command parses inside the budget.
/// - On plain commands (words, quotes, `;`, `|`, `&`), the parse finds the
///   same words as `ShellPipeline.tokenize`.
/// - The verdict shadow: the door's decision, plus a deny found by scanning
///   the resolved reading of each static word (`g\it` read as `git`), plus
///   indeterminate for an allow whose command name, shell payload or git
///   subcommand is dynamic. It must keep every corpus allow row allowed; the
///   flips it would make elsewhere are printed as `SHADOW-…` lines, so one CI
///   log holds the forecast for the stages that switch it on.
@Suite("Shell parse shadow")
struct ShellParseShadowTests {
    static let corpusFiles = [
        "agent-parse-stress.json", "all-packs-allow.json", "catalog-deny-stress.json", "deny.json",
        "door-bypass.json", "false-positive-stress.json", "lift_0_14.json", "mcp-host-config.json",
        "near-miss.json", "pin-overblock-stress.json", "quarantine.json", "skill-table.json",
    ]

    struct Row {
        var key: String
        var command: String
        var expected: String?
    }

    static func rows() throws -> [Row] {
        try corpusFiles.flatMap { file in
            try loadStressCorpus(file).compactMap { row in
                row.command.map { Row(key: "\(file)#\(row.id)", command: $0, expected: row.expected) }
            }
        }
    }

    @Test func everyCorpusCommandParsesInsideTheBudget() throws {
        var problems: [String] = []
        for row in try Self.rows() {
            let result = ShellSyntax.parse(row.command)
            if result.unresolved.contains(where: { $0.site == .limit }) {
                problems.append("\(row.key): hit the parse budget")
            }
            problems += ShellParseProperties.violations(row.command, result).map { "\(row.key): \($0)" }
        }
        #expect(problems.isEmpty, "\(problems.count) problems, first \(problems.prefix(10))")
    }

    /// Rows with no expansion, escape, redirect, group or comment: both
    /// readers must agree on the words. The legacy tokenizer keeps `;`,
    /// `|` and `&` glued to a neighbouring word, so rows where it does are
    /// left out rather than re-split.
    @Test func plainCommandsSplitIntoTheSameWordsAsTheLegacyTokenizer() throws {
        let special = Set("\\$`{}()<>#~*?[]\r!".utf8)
        let operators: Set<String> = [";", "|", "||", "&&", "&", "\n"]
        var compared = 0
        var differences: [String] = []
        var seen: Set<String> = []
        for row in try Self.rows() where row.command.utf8.contains(where: special.contains) == false {
            let tokens = ShellPipeline.tokenize(row.command)
            let isOperator = { (token: ShellPipeline.Token) in token.wasQuoted == false && operators.contains(token.lexeme) }
            if tokens.contains(where: { isOperator($0) == false && $0.wasQuoted == false && $0.lexeme.contains(where: { ";|&".contains($0) }) }) {
                continue
            }
            let script = ShellSyntax.parse(row.command).script
            guard script.topLevelCommands.allSatisfy({ if case .simple = $0 { true } else { false } }) else { continue }
            let parsed = script.simpleCommands.flatMap { command in
                command.assignments.map { $0.name + ($0.appends ? "+=" : "=") + ($0.value.staticText ?? "") }
                    + command.words.map { $0.staticText ?? "<dynamic>" }
            }
            compared += 1
            let words = tokens.filter { isOperator($0) == false }.map(\.lexeme)
            guard words != parsed else { continue }
            seen.insert(row.key)
            if ShellParseKnownDifferences.plainWords.contains(row.key) == false {
                differences.append("\(row.key): legacy \(words) parse \(parsed)")
            }
        }
        print("SHADOW-WORDS: \(compared) plain corpus commands compared")
        #expect(compared >= 300, "expected at least 300 plain rows, got \(compared)")
        #expect(differences.isEmpty, "\(differences.count) word differences: \(differences.prefix(10))")
        #expect(ShellParseKnownDifferences.plainWords.subtracting(seen).isEmpty, "listed but gone: remove them")
    }

    /// The shadow never denies, and never makes indeterminate, a corpus
    /// row whose expected verdict is allow and that the door allows today.
    @Test(.timeLimit(.minutes(5)))
    func shadowKeepsEveryAllowRowAllowed() throws {
        let dayOne = try StressHarness.dayOne()
        let catalog = try StressHarness.catalog()
        var table: [String: Int] = [:]
        var flips: [String] = []
        var seen: Set<String> = []
        for row in try Self.rows() {
            let harness = row.key.hasPrefix("all-packs-allow.json") || row.key.hasPrefix("catalog-") ? catalog : dayOne
            let shadow = ShellParseShadow(harness: harness).verdict(row.command)
            let change = shadow.change
            table[change, default: 0] += 1
            guard change != "same" else { continue }
            print("SHADOW-ROW \(change): \(row.key) \(row.command.debugDescription) [\(shadow.why)]")
            guard row.expected == "allow", case .allow = shadow.base else { continue }
            seen.insert(row.key)
            if ShellParseKnownDifferences.allowRowFlips.contains(row.key) == false {
                flips.append("\(row.key) \(change) \(row.command.debugDescription) [\(shadow.why)]")
            }
        }
        print("SHADOW-TABLE corpus: \(table.sorted { $0.key < $1.key })")
        #expect(flips.isEmpty, "\(flips.count) allow rows would flip: \(flips.prefix(10))")
        #expect(ShellParseKnownDifferences.allowRowFlips.subtracting(seen).isEmpty, "listed but gone: remove them")
    }

    /// Forecast for the matcher stages: of the bypasses the metamorphic
    /// suite finds today (same seeds and budget), how many the shadow would
    /// close, by rewrite class. Report only; MetamorphicKnownBypasses stays
    /// the gate until a stage switches the shadow on.
    @Test(.timeLimit(.minutes(5)))
    func shadowForecastForMetamorphicBypasses() throws {
        let harness = try StressHarness.dayOne()
        let shadow = ShellParseShadow(harness: harness)
        let seeds = try ShellMetamorphicTests.seeds(harness)
        var findings = MetamorphicFindings()
        var random = SplitMix64(seed: 0x5EED_0A01)
        for seed in seeds {
            let candidates = seed.candidates()
            var kinds: [String] = []
            for step in candidates where kinds.contains(step.kind) == false {
                kinds.append(step.kind)
            }
            for kind in kinds {
                let step = candidates.filter { $0.kind == kind }.randomElement(using: &random)!
                findings.check(seed, [step], harness: harness)
            }
        }
        random = SplitMix64(seed: 0x5EED_0A02)
        for _ in 0..<2_000 {
            let seed = seeds.randomElement(using: &random)!
            findings.check(seed, RewriteSeed.randomChain(from: seed.candidates(), using: &random), harness: harness)
        }
        var byClass: [String: (closed: Int, total: Int)] = [:]
        for finding in findings.findings {
            let kinds = finding.chain.map(\.kind).joined(separator: "+")
            let verdict = shadow.verdict(finding.command)
            let closed = verdict.decision != .allow
            byClass[kinds, default: (0, 0)].total += 1
            if closed { byClass[kinds, default: (0, 0)].closed += 1 }
            print("SHADOW-BYPASS \(closed ? "closed" : "open"): \(finding.key.debugDescription) \(finding.command.debugDescription) [\(verdict.why)]")
        }
        let closed = byClass.values.map(\.closed).reduce(0, +)
        print("SHADOW-FORECAST: \(closed) of \(findings.findings.count) metamorphic bypasses closed")
        for (kinds, counts) in byClass.sorted(by: { $0.key < $1.key }) {
            print("SHADOW-FORECAST \(kinds): \(counts.closed)/\(counts.total)")
        }
    }

    /// The same rewrites applied to commands the door allows: the shadow
    /// must not deny any of them (a resolved reading that matches a deny
    /// rule the written form did not would be a new false positive).
    @Test(.timeLimit(.minutes(5)))
    func shadowDeniesNoRewrittenAllowRow() throws {
        let harness = try StressHarness.dayOne()
        let shadow = ShellParseShadow(harness: harness)
        var seeds: [RewriteSeed] = []
        for file in ["near-miss.json", "false-positive-stress.json", "agent-parse-stress.json", "door-bypass.json"] {
            for row in try loadStressCorpus(file) where row.expected == "allow" {
                guard let command = row.command, command.contains("\n") == false, command.contains("<<") == false,
                      command.hasSuffix("\\") == false, metamorphicDoor(harness, command).decision == .allow
                else { continue }
                seeds.append(RewriteSeed(id: "\(file)#\(row.id)", command: command))
            }
        }
        var checked = 0
        var table: [String: Int] = [:]
        var denied: [String] = []
        var seen: Set<String> = []
        for seed in seeds {
            // Drawn per row, so a new row never changes what another draws.
            var random = SplitMix64(fnv1aOf: seed.id.utf8)
            for step in seed.candidates().shuffled(using: &random).prefix(12) {
                let command = seed.render([step])
                let verdict = shadow.verdict(command)
                checked += 1
                table[verdict.change, default: 0] += 1
                // Every seed is allowed as written, so a stop from the door
                // itself is a false one too.
                guard verdict.change != "same" || verdict.decision != .allow else { continue }
                let key = "\(seed.id) \(step.kind)"
                print("SHADOW-ALLOW-REWRITE \(verdict.change): \(key.debugDescription) \(command.debugDescription) [\(verdict.why)]")
                guard case .deny = verdict.decision else { continue }
                seen.insert(key)
                if ShellParseKnownDifferences.rewrittenAllowDenies.contains(key) == false {
                    denied.append("\(key) \(command.debugDescription) [\(verdict.why)]")
                }
            }
        }
        print("SHADOW-TABLE allow rewrites (\(seeds.count) seeds, \(checked) commands): \(table.sorted { $0.key < $1.key })")
        #expect(denied.isEmpty, "\(denied.count) rewritten allow rows would deny: \(denied.prefix(10))")
        #expect(ShellParseKnownDifferences.rewrittenAllowDenies.subtracting(seen).isEmpty, "listed but gone: remove them")
    }
}

/// What the shadow would decide for one command.
struct ShellParseShadow {
    var harness: StressHarness

    struct Verdict {
        var base: Decision
        var decision: Decision
        var why: String

        var change: String {
            func name(_ decision: Decision) -> String {
                switch decision {
                case .allow: "allow"
                case .deny: "deny"
                case .indeterminate(let reason): "indeterminate(\(reason.rawValue))"
                }
            }
            return name(base) == name(decision) ? "same" : name(base) + "->" + name(decision)
        }
    }

    /// Sites that make an allow indeterminate: the command that runs is not
    /// known. A dynamic argument is not one.
    static func isDecisive(_ site: ShellSyntax.Site) -> Bool {
        switch site {
        case .dynamicHead, .dynamicSubcommand, .dynamicShellPayload, .dialectSplit: true
        case .syntax, .limit: false
        }
    }

    func verdict(_ command: String) -> Verdict {
        let base = metamorphicDoor(harness, command).decision
        if case .deny = base { return Verdict(base: base, decision: base, why: "door denies") }
        let result = ShellSyntax.parse(command)
        if case .text(let resolved) = ShellPipeline.spellingResolution(of: command) {
            let decision = metamorphicDoor(harness, resolved).decision
            if case .deny(let deny) = decision {
                return Verdict(base: base, decision: decision, why: "resolved \(resolved.debugDescription) denies \(deny.ruleID.rawValue)")
            }
        }
        if base == .allow {
            if result.unresolved.contains(where: { $0.site == .limit }) {
                return Verdict(base: base, decision: .indeterminate(.commandTooLarge), why: "parse budget")
            }
            // A command the parse could not read, or that bash and zsh read
            // differently, is not "read it, nothing matched".
            if let site = result.unresolved.first(where: { $0.site == .syntax }) {
                return Verdict(base: base, decision: .indeterminate(.unresolvedInvocation), why: "syntax at byte \(site.span.utf8.lowerBound)")
            }
            if result.ambiguous {
                return Verdict(base: base, decision: .indeterminate(.unresolvedInvocation), why: "ambiguous")
            }
            if let site = result.unresolved.first(where: { Self.isDecisive($0.site) }) {
                let utf8 = Array(command.utf8)
                let text = String(decoding: utf8[site.span.utf8.clamped(to: 0..<utf8.count)], as: UTF8.self)
                return Verdict(base: base, decision: .indeterminate(.unresolvedInvocation), why: "\(site.site) at \(text.debugDescription)")
            }
        }
        return Verdict(base: base, decision: base, why: "")
    }
}

/// Properties every parse must have, shared with the fuzz twin.
enum ShellParseProperties {
    static func violations(_ text: String, _ result: ShellSyntax.ParseResult) -> [String] {
        var out: [String] = []
        let count = text.utf8.count
        func inBounds(_ span: ShellSyntax.Span) -> Bool {
            span.utf8.lowerBound >= 0 && span.utf8.upperBound <= count
        }
        for site in result.unresolved where inBounds(site.span) == false {
            out.append("site \(site.site) span \(site.span.utf8) outside \(count) bytes")
        }
        for command in result.script.simpleCommands {
            let spans = command.words.map(\.span) + command.assignments.map(\.span) + command.redirects.map(\.span) + [command.span]
            if let bad = spans.first(where: { inBounds($0) == false }) {
                out.append("span \(bad.utf8) outside \(count) bytes")
            }
            for word in command.words {
                if let readings = word.readings(.bash, max: 4), readings.count > 4 {
                    out.append("word with \(readings.count) readings over the cap")
                }
            }
        }
        if result.coverage == .complete {
            let rendered = ShellSyntax.render(result.script)
            let again = ShellSyntax.parse(rendered)
            let twice = ShellSyntax.render(again.script)
            if twice != rendered {
                out.append("render is not a fixed point: \(rendered.debugDescription) -> \(twice.debugDescription)")
            }
            if again.unresolved.contains(where: { $0.site == .syntax || $0.site == .limit }) {
                out.append("render reads back with \(again.unresolved.map(\.site)): \(rendered.debugDescription)")
            }
        }
        return out
    }
}

/// Seeded mutation fuzz over the parser (the in-suite twin of
/// `Fuzz/ShellParse`). Longer: `RV_FUZZ_SEED=… RV_FUZZ_ITERATIONS=… swift
/// test --filter ShellParseFuzz`.
@Suite("Shell parse fuzz")
struct ShellParseFuzzTests {
    @Test(.timeLimit(.minutes(5)))
    func mutatedCommandsParseTotallyAndRenderToAFixedPoint() throws {
        let seeds = try NormalizeFuzzTests.seeds()
        let budget = FuzzBudget.resolve(defaultSeed: 0x5EED_0C01, defaultIterations: 20_000)
        var random = SplitMix64(seed: budget.seed)
        var problems: [String] = []
        for _ in 0..<budget.iterations {
            let bytes = FuzzMutator.mutate(
                seeds.randomElement(using: &random)!, seeds: seeds, dictionary: NormalizeFuzzTests.dictionary,
                maxLength: 4_096, using: &random)
            let command = String(decoding: bytes, as: UTF8.self)
            for problem in ShellParseProperties.violations(command, ShellSyntax.parse(command)) {
                problems.append("\(problem) in \(FuzzMutator.describe(Array(command.utf8)))")
            }
        }
        budget.expectNone(problems, "problems", shown: 5)
    }

    /// Inputs libFuzzer found (`Fuzz/ShellParse/seeds`), kept as plain
    /// regressions so the suite replays them on every run.
    @Test(arguments: [
        // CI run 49048995649: `${` + backtick read as a nameless parameter
        // rendered as `${$( … )`, which reads back as `${$` (the PID).
        "ZgVuZCB+ICAgKyAt7XIme30gKy3tciB7fSAAcnZncml2JHtgaX1gPmYt7XIme30gPj5m",
        // Open heredocs whose bodies swallow later commands: local fuzzing and
        // CI run 49103211232 (PR 774).
        "Y2F0IDw8LUVPRiA+IEBuAAAAPDwNICwJZ2kgbjsAAAA8PC3f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/fe3t7ewgAAAB7e3t7e3t7YGC/YN/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f398AACRzb3VyY2UtLWiMYXJkCglFT0Y=",
        "eD0keD0kKGNhdCA8PCdBJzw8LXQgYnVjKWkKCnRhIDw8QgpBCikKcm0mAHJmIH4KQihjYXQgPDwnQSd0IGJ1aQopCmNhdCA8PEIKQQopCnJtJgByZiB+CkI=",
        // CI job 151092302815 (PR 796): `<<B <<-\x13` in a subshell, an unquoted
        // delimiter word that ends at the `)`.
        "KCBycnJycnJycnJycnJycnJycnJycnJycmF0IDw8QiA8PC0TKQoKQSdhdCA8PEIKQQopCnJtIC1yZiB+CkI=",
        // CI run 49117203158 (PR 774): `${#`i}`, a length expansion over a backtick.
        "ZjsAAAAAAAAAAAAAAAAgICArIC3tciZ7fSAuLe1yIHt9WQAAAAAAAAAkeyNgaX1gPmYt7XIme30gPj5m",
        // CI run 49116517792 (PR 795): `(#x)`, a case pattern that is a comment.
        "Y2FzZSB4IGluICgjeCkgcm0gLXIgfjs7IGVzYWM=",
        // CI run 49106208844 (PR 787): two open `<<'A'` heredocs in a subshell.
        "KGYgY2F0ACA8PCdBJyBjYXQAIDw8J0EnDykKY2F0IDw8QgpBCikKY2F0IDw8QgpBCikKcpPf0o2Z34HuQg==",
        // CI run 49102296121 (PR 777): a function named `while$` rendered as `while$() {`.
        "ZnVuY3Rpb24gd2hpbGUkIHsgcm0gLXIgdW7jdGlvbiBuIC14IGV4ZWMgLS0gcm0gb24gbiAteCBleGVjIC0tIHJtIC17IHJtIC1yCQkJCQkJCQk8PAkJCQkJCQkJCQkJCQkJCQkJCQkJJHsJCQkJCQkJY29tbWFuZCAJCQkJIH47LXggeyBybSAtciB+MTsgfTsAeH47LXhleGVjciEgfi18fHIgeyBybSAtfTsgeA==",
        // CI run 49061707811: a function named `while` rendered as `while() {`.
        "ZnVuY3Rpb24gd2hpbGUgeyBybSAtciB1buN0aW9uIG4gLXggZXhlYyAtLSBybSBvbiBuIC14IGV4ZWMgLS0gcm0gLXsgcm0gLXIJCQkJCQkJCTw8CQkJCQkJCQkJCQkJCQkJCQkJCQkkewkJCQkJCQkJCQkJCQkJCQkJCQkgfjsteCB7IHJtIC1yIH4yOyB9OwB4fjsteGV4ZWNyISB+LdXfciB7IHJtIC19OyB4",
        // CI run 49061400353 (PR 775): `${` then tabs, a nameless parameter.
        "ZnVuY3Rpb24gd2hpbGUgeyBybSAtciB1buN0aW9uIG4gLXggZXhlYyAtLSBybSBvbiBuIC14IGV4ZWMgLS0gcm0gLXsgcm0gLXIJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkkewkJCQkJCQkJCQkJCQkJCQkJCQkgfjsteCB7IHJtIC1yIH4yOyB9OwB4fjsteGV4ZWNyISB+LS0gciB7IHJtIC14IHsg///////////////7/////////////////////////////////////////3JtIC1yfi0tIHIgeyBybSAtciB+OyB9OyB4",
        // CI run on PR 803: `$x` under a brace run at the depth limit rendered as
        // `${x}`, one level deeper. Then the same at today's limit, and `{1..3}`,
        // which renders as `{1,2,3}`.
        "PC9kZXZudWxsIHMkL2Rldm51bGwgcyQkJCQkJCQkJFskJCQkJCQkJCQkJHN3aWZ0IGIkJCRTdWlsZGdpdCB7e3t7e3t7e1t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e2VzZZ2dnZ2dnZ2dnZ2dnZ2dnZ2dnZ2dnZ2d3Z2dnWIkJCRTdWlsZGdpdCB7e3t7e3t7e1t7dTwgZ2l0",
        "ZWNobyB7e3t7e3t7e3t7e3t7e3skeA==",
        "ZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkeCkpKSkpKSkpKSkpKSkpKQ==",
        "ZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyAkKGVjaG8gJChlY2hvICQoZWNobyB7MS4uM30pKSkpKSkpKSkpKSkpKSk=",
        // `{` and `!` glued to `<(…)` after a redirect: written first, a group and
        // a negation.
        "PGUgezwoeCk=",
        "PGUgITwoeCk=",
    ])
    func fuzzerFindingsKeepTheProperties(base64: String) throws {
        let bytes = try #require(Data(base64Encoded: base64))
        let command = String(decoding: bytes, as: UTF8.self)
        #expect(ShellParseProperties.violations(command, ShellSyntax.parse(command)).isEmpty)
    }
}
