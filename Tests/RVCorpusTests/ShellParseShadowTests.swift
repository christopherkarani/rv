import Foundation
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
        var random = FuzzRandom(seed: 0x5EED_0A01)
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
        random = FuzzRandom(seed: 0x5EED_0A02)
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
        #expect(findings.findings.isEmpty == false)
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
        var random = FuzzRandom(seed: 0x5EED_0A03)
        var checked = 0
        var table: [String: Int] = [:]
        var denied: [String] = []
        var seen: Set<String> = []
        for seed in seeds {
            for step in seed.candidates().shuffled(using: &random).prefix(12) {
                let command = seed.render([step])
                let verdict = shadow.verdict(command)
                checked += 1
                table[verdict.change, default: 0] += 1
                guard verdict.change != "same" else { continue }
                let key = "\(seed.id) \(step.kind)"
                print("SHADOW-ALLOW-REWRITE \(verdict.change): \(key.debugDescription) \(command.debugDescription) [\(verdict.why)]")
                guard case .allow = verdict.base, case .deny = verdict.decision else { continue }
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

    /// The command with each static word that is not written plainly
    /// (backslash, line continuation, `$'…'`, brace alternatives) replaced
    /// by its bash reading, and each `\`-newline between words replaced by a
    /// space, or nil when nothing changed. Every other byte stays as written,
    /// so the door sees the same text apart from the resolved spellings.
    static func resolvedText(_ command: String, _ result: ShellSyntax.ParseResult) -> String? {
        let utf8 = Array(command.utf8)
        var edits: [(range: Range<Int>, text: String)] = []
        func slice(_ range: Range<Int>) -> String? {
            guard range.lowerBound >= 0, range.upperBound <= utf8.count else { return nil }
            return String(decoding: utf8[range], as: UTF8.self)
        }
        for simple in result.script.simpleCommands {
            let words = simple.words + simple.redirects.compactMap(\.target)
            for word in words where spellsIndirectly(word.parts) {
                guard let readings = word.readings(.bash, max: 4), readings.isEmpty == false,
                      let source = slice(word.span.utf8),
                      readsAlone(source, as: readings)
                else { continue }
                edits.append((word.span.utf8, readings.map { requote($0, like: word) }.joined(separator: " ")))
            }
            let ordered = simple.words.map(\.span.utf8).sorted { $0.lowerBound < $1.lowerBound }
            for (left, right) in zip(ordered, ordered.dropFirst()) where left.upperBound < right.lowerBound {
                let gap = left.upperBound..<right.lowerBound
                if let text = slice(gap), text.contains("\\\n"), text.contains(where: { " \t\\\n".contains($0) == false }) == false {
                    edits.append((gap, " "))
                }
            }
        }
        guard edits.isEmpty == false else { return nil }
        var out: [UInt8] = []
        var cursor = 0
        for edit in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) where edit.range.lowerBound >= cursor {
            out += utf8[cursor..<edit.range.lowerBound]
            out += Array(edit.text.utf8)
            cursor = edit.range.upperBound
        }
        out += utf8[cursor...]
        let text = String(decoding: out, as: UTF8.self)
        return text == command ? nil : text
    }

    /// A word part whose reading differs from how it is written.
    static func spellsIndirectly(_ parts: [ShellSyntax.WordPart]) -> Bool {
        parts.contains { part in
            switch part {
            case .escaped, .lineContinuation, .ansiC, .brace: true
            case .doubleQuoted(let inner): inner.contains { if case .lineContinuation = $0 { true } else { false } }
            default: false
            }
        }
    }

    /// The word's source text, parsed on its own, is one word with the same
    /// readings. Spans inside backtick bodies are clamped, not exact; this
    /// keeps the splice to spans that really are the word.
    static func readsAlone(_ source: String, as readings: [String]) -> Bool {
        let alone = ShellSyntax.parse(source)
        guard alone.coverage == .complete, alone.script.simpleCommands.count == 1,
              let only = alone.script.simpleCommands.first, only.words.count == 1, only.redirects.isEmpty,
              only.assignments.isEmpty
        else { return false }
        return only.words[0].readings(.bash, max: 4) == readings
    }

    /// Quote a reading as the word was quoted, so the door sees `"…"` where
    /// the writer used double quotes.
    static func requote(_ reading: String, like word: ShellSyntax.Word) -> String {
        let quoted = ShellSyntax.quoted(reading)
        guard quoted != reading else { return reading }
        let doubleQuoted = word.parts.contains { if case .doubleQuoted = $0 { true } else { false } }
        if doubleQuoted, reading.contains(where: { "\"$`\\!".contains($0) }) == false {
            return "\"" + reading + "\""
        }
        return quoted
    }

    func verdict(_ command: String) -> Verdict {
        let base = metamorphicDoor(harness, command).decision
        if case .deny = base { return Verdict(base: base, decision: base, why: "door denies") }
        let result = ShellSyntax.parse(command)
        if let resolved = Self.resolvedText(command, result) {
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
        var random = FuzzRandom(seed: budget.seed)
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
        #expect(problems.isEmpty, "seed \(budget.seed): \(problems.count) problems, first \(problems.prefix(5))")
    }
}
