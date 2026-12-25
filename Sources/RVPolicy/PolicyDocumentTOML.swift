import Foundation
import RVDomain

public enum PolicyDocumentError: Error, Sendable, Equatable {
    /// The file could not be read at all.
    case invalidFile
    /// The file was read but does not parse: line, key and fix.
    case invalid(PolicyDocumentProblem)

    /// The located problem, when the file was read.
    public var problem: PolicyDocumentProblem? {
        if case .invalid(let problem) = self { return problem }
        return nil
    }
}

/// Narrow TOML dialect for `policy.toml`. Same family as `AllowlistTOML`.
/// Every refusal names the line, the key and the fix.
public enum PolicyDocumentTOML {
    static let rootKeys = ["schema_version", "safety.level", "secret.allow_paths"]
    static let ruleKeys = [
        "id", "verdict", "predicate", "force", "branch", "pathspec", "mode", "recursive", "directories",
        "flag_force", "words", "english", "expires_at",
    ]
    static let predicates = [
        "gitPush", "gitDiscardWorktree", "gitReset", "gitClean", "filesystemDelete", "filesystemMove",
        "command",
    ]

    /// One physical line of the file, numbered from 1.
    private struct Line {
        var number: Int
        var text: String
        var trimmed: String { text.trimmingCharacters(in: .whitespaces) }
    }

    public static func parse(_ text: String) throws -> PolicyDocument {
        try parse(text, shared: false)
    }

    /// A file someone shared (`rv policy apply`, `validate`, a ceiling):
    /// as `parse`, but a rule with `expires_at` is refused. Only `rv rule`
    /// gives a rule an end, on this machine; a share is permanent, so it
    /// cannot bring a rule that replaces the owner's and then ends.
    public static func parseShare(_ text: String) throws -> PolicyDocument {
        try parse(text, shared: true)
    }

    private static func parse(_ text: String, shared: Bool) throws -> PolicyDocument {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
            Line(number: $0.offset + 1, text: String($0.element))
        }
        let firstRule = all.firstIndex(where: isRuleHeader) ?? all.endIndex
        var schemaVersion: Int?
        var safetyLevel: SafetyLevel?
        var allowPaths: [String] = []
        var seenRootKeys: [String: Int] = [:]
        for line in all[..<firstRule] {
            let trimmed = line.trimmed
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let (key, raw) = try keyValue(line)
            if let first = seenRootKeys[key] {
                throw problem(line, key, "\(key) is set twice (first on line \(first))", "keep one \(key) line")
            }
            seenRootKeys[key] = line.number
            switch key {
            case "schema_version":
                guard let value = Int(parseTOMLString(raw)), value == PolicyDocument.currentSchemaVersion else {
                    throw problem(
                        line, key, "schema_version \(shown(raw)) is not one rv reads",
                        "use schema_version = \(PolicyDocument.currentSchemaVersion)")
                }
                schemaVersion = value
            case "safety.level":
                let value = parseTOMLString(raw)
                guard let level = SafetyLevel(rawValue: value) else {
                    throw problem(
                        line, key, "safety.level \(shown(value)) is not a level",
                        choices(value, SafetyLevel.allCases.map(\.rawValue)))
                }
                safetyLevel = level
            case "secret.allow_paths":
                do {
                    allowPaths = try parseTOMLStringArray(raw)
                } catch {
                    throw problem(
                        line, key, "secret.allow_paths is not a list of quoted paths",
                        "write it as secret.allow_paths = [\"path\", \"path\"]")
                }
            default:
                throw problem(line, key, "\(shown(key)) is not a key", choices(key, rootKeys))
            }
        }
        guard schemaVersion == PolicyDocument.currentSchemaVersion else {
            throw PolicyDocumentError.invalid(PolicyDocumentProblem(
                line: nil, key: "schema_version", problem: "schema_version is missing",
                fix: "add schema_version = \(PolicyDocument.currentSchemaVersion) as the first line"))
        }
        var rules: [PolicyDocumentRule] = []
        var ids: [String: Int] = [:]
        var predicates: [(PolicyPredicate, Int)] = []
        for block in ruleBlocks(Array(all[firstRule...])) {
            let header = block[0]
            let rule = try parseRule(block, shared: shared)
            if let first = ids[rule.id.rawValue] {
                throw problem(
                    header, "id", "rule id \(shown(rule.id.rawValue)) is used twice (first rule on line \(first))",
                    "give each [[rule]] its own id")
            }
            if let first = predicates.first(where: { $0.0 == rule.predicate }) {
                throw problem(
                    header, "predicate", "this rule matches the same commands as the rule on line \(first.1)",
                    "merge the two rules into one")
            }
            ids[rule.id.rawValue] = header.number
            predicates.append((rule.predicate, header.number))
            rules.append(rule)
        }
        return PolicyDocument(
            schemaVersion: PolicyDocument.currentSchemaVersion,
            rules: rules,
            safetyLevel: safetyLevel,
            allowPaths: allowPaths
        )
    }

    public static func render(_ document: PolicyDocument) -> String {
        var parts = ["schema_version = \(document.schemaVersion)"]
        if let safety = document.safetyLevel {
            parts.append("safety.level = \"\(safety.rawValue)\"")
        }
        if document.allowPaths.isEmpty == false {
            let quoted = document.allowPaths
                .map { "\"\(escapeTOMLString($0))\"" }
                .joined(separator: ", ")
            parts.append("secret.allow_paths = [\(quoted)]")
        }
        for rule in document.rules {
            var lines = ["[[rule]]"]
            lines.append("id = \"\(escapeTOMLString(rule.id.rawValue))\"")
            lines.append("verdict = \"\(rule.verdict.rawValue)\"")
            switch rule.predicate {
            case .gitPush(let force, let branch):
                lines.append("predicate = \"gitPush\"")
                if case .exactly(let value) = force {
                    lines.append("force = \"\(value.rawValue)\"")
                }
                if let branch {
                    lines.append("branch = \"\(escapeTOMLString(branch))\"")
                }
            case .gitDiscardWorktree(let pathspec):
                lines.append("predicate = \"gitDiscardWorktree\"")
                if let pathspec {
                    lines.append("pathspec = \"\(escapeTOMLString(pathspec))\"")
                }
            case .gitReset(let mode):
                lines.append("predicate = \"gitReset\"")
                if let mode {
                    lines.append("mode = \"\(mode.rawValue)\"")
                }
            case .gitClean(let force, let directories):
                lines.append("predicate = \"gitClean\"")
                if let force {
                    lines.append("flag_force = \"\(force)\"")
                }
                if let directories {
                    lines.append("directories = \"\(directories)\"")
                }
            case .filesystemDelete(let recursive, let force):
                lines.append("predicate = \"filesystemDelete\"")
                if let recursive {
                    lines.append("recursive = \"\(recursive)\"")
                }
                if let force {
                    lines.append("flag_force = \"\(force)\"")
                }
            case .filesystemMove:
                lines.append("predicate = \"filesystemMove\"")
            case .command(let words):
                lines.append("predicate = \"command\"")
                lines.append("words = \"\(escapeTOMLString(words.joined(separator: " ")))\"")
            }
            if let english = rule.english {
                lines.append("english = \"\(escapeTOMLString(english))\"")
            }
            if let expiresAt = rule.expiresAt {
                lines.append("expires_at = \"\(Int64(expiresAt.timeIntervalSince1970))\"")
            }
            parts.append(lines.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// Tighten-only: an incoming rule replaces the layer's rule for the
    /// same commands only when it is stricter, or as strict and lasting
    /// longer (an owner's permanent rule over an agent's one-hour rule).
    /// A rule past its end counts as absent. A rule that ends sooner never
    /// replaces a live one, however strict: once it ended it would leave
    /// nothing where the softer rule was.
    public static func mergeLayer(
        existing: [PolicyDocumentRule],
        incoming: [PolicyDocumentRule],
        now: Date
    ) -> [PolicyDocumentRule] {
        var merged = existing
        for rule in incoming {
            if let index = merged.firstIndex(where: { $0.predicate == rule.predicate }) {
                let current = merged[index]
                if current.isLive(at: now) == false {
                    merged[index] = rule
                    continue
                }
                guard endsSooner(rule, than: current) == false else { continue }
                if rule.verdict > current.verdict || (rule.verdict == current.verdict && lastsLonger(rule, than: current)) {
                    merged[index] = rule
                }
            } else {
                merged.append(rule)
            }
        }
        return merged
    }

    private static func lastsLonger(_ rule: PolicyDocumentRule, than current: PolicyDocumentRule) -> Bool {
        guard let end = current.expiresAt else { return false }
        return rule.expiresAt.map { $0 > end } ?? true
    }

    private static func endsSooner(_ rule: PolicyDocumentRule, than current: PolicyDocumentRule) -> Bool {
        guard let end = rule.expiresAt else { return false }
        return current.expiresAt.map { end < $0 } ?? true
    }

    /// `[[rule]]`, alone or followed by a `# comment`.
    private static func isRuleHeader(_ line: Line) -> Bool {
        let trimmed = line.trimmed
        guard trimmed.hasPrefix("[[rule]]") else { return false }
        let rest = trimmed.dropFirst("[[rule]]".count).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty || rest.hasPrefix("#")
    }

    /// Each block starts at its `[[rule]]` line and runs to the next one.
    private static func ruleBlocks(_ lines: [Line]) -> [[Line]] {
        var blocks: [[Line]] = []
        for line in lines {
            if isRuleHeader(line) {
                blocks.append([line])
            } else if blocks.isEmpty == false {
                blocks[blocks.count - 1].append(line)
            }
        }
        return blocks
    }

    /// `key = value` with a trailing `# comment` removed. Throws a located
    /// problem for anything else.
    private static func keyValue(_ line: Line) throws -> (String, String) {
        let trimmed = line.trimmed
        if trimmed.hasPrefix("[") {
            let fix = trimmed.lowercased().contains("rule")
                ? "write the table header as [[rule]]"
                : "only [[rule]] tables are read; put settings above the first [[rule]]"
            throw problem(line, nil, "\(shown(trimmed)) is not a table rv reads", fix)
        }
        guard let eq = trimmed.firstIndex(of: "=") else {
            throw problem(line, nil, "\(shown(trimmed)) is not key = value", "write it as key = \"value\", or start it with #")
        }
        let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
        let text = String(trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("\"\"\"") {
            throw problem(line, key, "multi-line strings are not supported", "put the value on one line in \"quotes\"")
        }
        let (raw, after) = valueAndRest(text)
        if raw.isEmpty {
            throw problem(line, key, "\(key) has no value", "write it as \(key) = \"value\"")
        }
        if let after {
            throw problem(
                line, key, "\(shown(after)) after the value is not a comment",
                "put the whole value in \"quotes\", or start the rest with # to make it a comment")
        }
        return (key, raw)
    }

    /// The value written after `=`, and whatever follows it that is not a
    /// `# comment` (nil when nothing does). A `#` inside quotes stays, and an
    /// array ends at its first `]` outside quotes, so a `]` in the comment
    /// after it does not count. An unclosed quote or bracket is left whole
    /// for the value check to refuse.
    static func valueAndRest(_ text: String) -> (value: String, rest: String?) {
        let characters = Array(text)
        guard let first = characters.first else { return ("", nil) }
        var end: Int?
        if first == "\"" || first == "[" {
            var inQuote = first == "\""
            var escaped = false
            var index = 1
            while index < characters.count {
                let character = characters[index]
                if escaped {
                    escaped = false
                } else if inQuote, character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inQuote.toggle()
                    if inQuote == false, first == "\"" {
                        end = index
                        break
                    }
                } else if character == "]", inQuote == false, first == "[" {
                    end = index
                    break
                }
                index += 1
            }
        } else if first == "#" {
            return ("", nil)
        } else {
            // A bare value (a number or true/false) runs to the first space.
            end = (characters.firstIndex(where: \.isWhitespace) ?? characters.count) - 1
        }
        guard let end else { return (text, nil) }
        let value = String(characters[...end])
        let rest = String(characters[(end + 1)...]).trimmingCharacters(in: .whitespaces)
        return (value, rest.isEmpty || rest.hasPrefix("#") ? nil : rest)
    }

    private static func parseRule(_ block: [Line], shared: Bool) throws -> PolicyDocumentRule {
        let header = block[0]
        var values: [String: (value: String, line: Line)] = [:]
        for line in block.dropFirst() {
            let trimmed = line.trimmed
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let (key, raw) = try keyValue(line)
            guard ruleKeys.contains(key) else {
                throw problem(line, key, "\(shown(key)) is not a rule key", choices(key, ruleKeys))
            }
            if let first = values[key] {
                throw problem(line, key, "\(key) is set twice in this rule (first on line \(first.line.number))", "keep one \(key) line")
            }
            values[key] = (parseTOMLString(raw), line)
        }
        func required(_ key: String, _ fix: String) throws -> (value: String, line: Line) {
            guard let found = values[key] else {
                throw problem(header, key, "this [[rule]] has no \(key)", fix)
            }
            return found
        }
        let idEntry = try required("id", "add id = \"typed.git:my-rule\"")
        guard let id = RuleID(rawValue: idEntry.value) else {
            throw problem(
                idEntry.line, "id", "id \(shown(idEntry.value)) is not pack:name",
                "use a pack and a name, like id = \"typed.git:my-rule\"")
        }
        let verdictEntry = try required("verdict", "add verdict = \"deny\", \"ask\" or \"allow\"")
        guard let verdict = TypedRuleVerdict(rawValue: verdictEntry.value) else {
            throw problem(
                verdictEntry.line, "verdict", "verdict \(shown(verdictEntry.value)) is not a verdict",
                choices(verdictEntry.value, ["deny", "ask", "allow"]))
        }
        let predicateEntry = try required("predicate", "add predicate = \"gitPush\" (or another predicate)")
        func flag(_ key: String) throws -> Bool? {
            guard let entry = values[key] else { return nil }
            switch entry.value {
            case "true": return true
            case "false": return false
            default:
                throw problem(entry.line, key, "\(key) \(shown(entry.value)) is not true or false", "use \(key) = \"true\" or \"false\"")
            }
        }
        func nonEmpty(_ key: String) throws -> String? {
            guard let entry = values[key] else { return nil }
            let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else {
                throw problem(entry.line, key, "\(key) is empty", "name one, or remove the \(key) line to match any")
            }
            return trimmed
        }
        let predicate: PolicyPredicate
        switch predicateEntry.value {
        case "gitPush":
            let force: GitPushForceConstraint
            if let entry = values["force"] {
                guard let parsed = GitPushForce(rawValue: entry.value) else {
                    throw problem(
                        entry.line, "force", "force \(shown(entry.value)) is not a push kind",
                        choices(entry.value, ["force", "forceWithLease", "none"]))
                }
                force = .exactly(parsed)
            } else {
                force = .any
            }
            predicate = .gitPush(force: force, branch: try nonEmpty("branch"))
        case "gitDiscardWorktree":
            predicate = .gitDiscardWorktree(pathspec: try nonEmpty("pathspec"))
        case "gitReset":
            if let entry = values["mode"] {
                guard let mode = GitResetMode(rawValue: entry.value) else {
                    throw problem(
                        entry.line, "mode", "mode \(shown(entry.value)) is not a reset mode",
                        choices(entry.value, ["hard", "soft", "mixed", "merge", "keep"]))
                }
                predicate = .gitReset(mode: mode)
            } else {
                predicate = .gitReset(mode: nil)
            }
        case "gitClean":
            predicate = .gitClean(force: try flag("flag_force"), directories: try flag("directories"))
        case "filesystemDelete":
            predicate = .filesystemDelete(recursive: try flag("recursive"), force: try flag("flag_force"))
        case "filesystemMove":
            predicate = .filesystemMove
        case "command":
            guard let words = try nonEmpty("words")?.split(separator: " ").map(String.init) else {
                throw problem(header, "words", "a command rule has no words", "add words = \"vercel remove\"")
            }
            guard verdict == .deny else {
                throw problem(
                    verdictEntry.line, "verdict", "a command rule can only stop a command", "use verdict = \"deny\"")
            }
            predicate = .command(words: words)
        default:
            throw problem(
                predicateEntry.line, "predicate", "predicate \(shown(predicateEntry.value)) is not one rv knows",
                choices(predicateEntry.value, Self.predicates))
        }
        // A key the predicate does not read would leave the rule matching
        // more than its author wrote.
        let applying = ManagedShellRules.predicateKeys.first { $0.name == predicateEntry.value }?.keys ?? []
        let ofPredicates = Set(ManagedShellRules.predicateKeys.flatMap(\.keys))
        if let stray = values.filter({ ofPredicates.contains($0.key) && applying.contains($0.key) == false })
            .min(by: { $0.value.line.number < $1.value.line.number }) {
            throw problem(
                stray.value.line, stray.key, "\(stray.key) does not apply to \(predicateEntry.value)",
                applying.isEmpty
                    ? "remove the \(stray.key) line; \(predicateEntry.value) takes no settings"
                    : "remove the \(stray.key) line; \(predicateEntry.value) takes " + applying.joined(separator: ", "))
        }
        var expiresAt: Date?
        if let entry = values["expires_at"] {
            guard shared == false else {
                throw problem(
                    entry.line, "expires_at", "a shared policy cannot give a rule an end",
                    "remove the expires_at line; rules from a share are permanent")
            }
            guard let seconds = Int64(entry.value), seconds > 0 else {
                throw problem(
                    entry.line, "expires_at", "expires_at \(shown(entry.value)) is not a time",
                    "use whole Unix seconds, like expires_at = \"1764253600\", or remove the line to keep the rule")
            }
            expiresAt = Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        return PolicyDocumentRule(
            id: id,
            verdict: verdict,
            predicate: predicate,
            english: values["english"]?.value,
            expiresAt: expiresAt
        )
    }

    private static func problem(_ line: Line, _ key: String?, _ problem: String, _ fix: String) -> PolicyDocumentError {
        .invalid(PolicyDocumentProblem(line: line.number, key: key, problem: problem, fix: fix))
    }

    /// "did you mean X?" when one is close, else the whole list.
    private static func choices(_ word: String, _ candidates: [String]) -> String {
        if let near = PolicyDocumentSpelling.suggestion(for: word, in: candidates) {
            return "did you mean \(near)?"
        }
        return "use one of: " + candidates.joined(separator: ", ")
    }

    /// A value from the file, quoted, escaped for display, at most 40 characters.
    private static func shown(_ value: String) -> String {
        let capped = value.count > 40 ? String(value.prefix(39)) + "…" : value
        return "\"" + DisplayedText.field(capped) + "\""
    }

    static func parseTOMLStringArray(_ raw: String) throws -> [String] {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("["), text.hasSuffix("]") else {
            throw PolicyDocumentError.invalidFile
        }
        let inner = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return [] }
        var items: [String] = []
        var current = ""
        var inQuote = false
        var escape = false
        for character in inner {
            // Escapes are kept here and read once, by `parseTOMLString`.
            if escape || (character == "\\" && inQuote) {
                current.append(character)
                escape.toggle()
                continue
            }
            if character == "\"" {
                inQuote.toggle()
                current.append(character)
                continue
            }
            if character == ",", inQuote == false {
                let piece = current.trimmingCharacters(in: .whitespaces)
                guard piece.isEmpty == false else {
                    throw PolicyDocumentError.invalidFile
                }
                items.append(parseTOMLString(piece))
                current = ""
                continue
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        guard last.isEmpty == false else {
            throw PolicyDocumentError.invalidFile
        }
        items.append(parseTOMLString(last))
        return items
    }
}
