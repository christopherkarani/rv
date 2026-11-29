import Foundation
import RVDomain

extension ManagedPolicy {
    /// `shell` in the signed organization policy: shell rules every machine
    /// adds on top of its own (F5). Each rule has the shape of a local
    /// `policy.toml` `[[rule]]`, written as JSON. Restrict-only: `deny` or
    /// `ask`, never `allow`, and no `expires_at`; they merge like the owner's
    /// policy ceiling, so no machine or repo rule can loosen one.
    public struct Shell: Sendable, Equatable {
        public var rules: [PolicyDocumentRule] = []

        public init() {}

        /// The rules as evaluation reads them.
        public var typedRules: [TypedRule] {
            rules.map { $0.typedRule(origin: .machine) }
        }
    }
}

/// The strict decoder for `shell` (`ManagedPolicy.decode`). Every refusal
/// names the field (`shell.rules[0].verdict`) and the fix; the console's
/// editor (`checkPolicy`) refuses the same rules with the same words.
enum ManagedShellRules {
    static let maximumRules = 256
    static let maximumText = 256
    static let maximumEnglish = 512

    static let ruleKeys: Set<String> = [
        "id", "verdict", "predicate", "force", "branch", "pathspec", "mode", "recursive", "directories", "flag_force", "english",
    ]
    /// The predicate-specific keys each predicate takes (as in `policy.toml`).
    static let predicateKeys: [(name: String, keys: [String])] = [
        ("gitPush", ["force", "branch"]),
        ("gitDiscardWorktree", ["pathspec"]),
        ("gitReset", ["mode"]),
        ("gitClean", ["flag_force", "directories"]),
        ("filesystemDelete", ["recursive", "flag_force"]),
        ("filesystemMove", []),
    ]

    static func decode(_ value: JSONValue) throws -> ManagedPolicy.Shell {
        guard case .object(let shell) = value else { throw ManagedPolicyError("\"shell\" must be an object") }
        if let unknown = shell.keys.sorted().first(where: { $0 != "rules" }) {
            throw ManagedPolicyError("unknown key \"\(DisplayedText.field(unknown))\" in shell")
        }
        var decoded = ManagedPolicy.Shell()
        guard let raw = shell["rules"] else { return decoded }
        guard case .array(let items) = raw else { throw ManagedPolicyError("\"shell.rules\" must be an array of rule objects") }
        guard items.count <= maximumRules else {
            throw ManagedPolicyError("\"shell.rules\" holds more than \(maximumRules) rules")
        }
        var ids: Set<String> = []
        for (index, item) in items.enumerated() {
            let rule = try decodeRule(item, at: "shell.rules[\(index)]")
            guard ids.insert(rule.id.rawValue).inserted else {
                throw ManagedPolicyError("\"shell.rules[\(index)].id\" \"\(DisplayedText.field(rule.id.rawValue))\" is used twice")
            }
            if let first = decoded.rules.firstIndex(where: { $0.predicate == rule.predicate }) {
                throw ManagedPolicyError("\"shell.rules[\(index)]\" matches the same commands as shell.rules[\(first)]; merge them")
            }
            decoded.rules.append(rule)
        }
        return decoded
    }

    private static func decodeRule(_ value: JSONValue, at path: String) throws -> PolicyDocumentRule {
        guard case .object(let rule) = value else { throw ManagedPolicyError("\"\(path)\" must be a rule object") }
        if rule["expires_at"] != nil {
            throw ManagedPolicyError("\"\(path).expires_at\": an organization rule cannot expire; remove it")
        }
        if let unknown = rule.keys.sorted().first(where: { ruleKeys.contains($0) == false }) {
            throw ManagedPolicyError("unknown key \"\(DisplayedText.field(unknown))\" in \(path)")
        }
        func string(_ key: String) throws -> String? {
            guard let raw = rule[key] else { return nil }
            guard case .string(let text) = raw, text.hasPrefix(JSONExactInteger.numberMarker) == false else {
                throw ManagedPolicyError("\"\(path).\(key)\" must be a string")
            }
            return text
        }
        func flag(_ key: String) throws -> Bool? {
            guard let raw = rule[key] else { return nil }
            guard case .bool(let value) = raw else { throw ManagedPolicyError("\"\(path).\(key)\" must be true or false") }
            return value
        }
        func line(_ key: String) throws -> String? {
            guard let text = try string(key) else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false, text.count <= maximumText, isOneLine(text) else {
                throw ManagedPolicyError("\"\(path).\(key)\" must be a non-empty line of text")
            }
            return trimmed
        }
        guard let idText = try string("id") else { throw ManagedPolicyError("\"\(path)\" has no \"id\"") }
        guard let id = RuleID(rawValue: idText), idText.count <= maximumText, isOneLine(idText),
            idText.split(separator: ":", omittingEmptySubsequences: false).count == 2
        else {
            throw ManagedPolicyError("\"\(path).id\" \"\(DisplayedText.field(idText))\" is not pack:name, like \"org.git:no-force-push\"")
        }
        guard let verdictText = try string("verdict") else { throw ManagedPolicyError("\"\(path)\" has no \"verdict\"") }
        if verdictText == TypedRuleVerdict.allow.rawValue {
            throw ManagedPolicyError("\"\(path).verdict\": organization rules only tighten; use \"deny\" or \"ask\"")
        }
        guard let verdict = TypedRuleVerdict(rawValue: verdictText), verdict != .allow else {
            throw ManagedPolicyError("\"\(path).verdict\" must be \"deny\" or \"ask\"")
        }
        guard let predicateName = try string("predicate") else { throw ManagedPolicyError("\"\(path)\" has no \"predicate\"") }
        guard let allowed = predicateKeys.first(where: { $0.name == predicateName })?.keys else {
            let names = predicateKeys.map(\.name).joined(separator: ", ")
            throw ManagedPolicyError("\"\(path).predicate\" \"\(DisplayedText.field(predicateName))\" is not one rv knows (\(names))")
        }
        let fields = Set(predicateKeys.flatMap(\.keys))
        if let stray = rule.keys.sorted().first(where: { fields.contains($0) && allowed.contains($0) == false }) {
            throw ManagedPolicyError("\"\(path).\(stray)\" does not apply to \(predicateName)")
        }
        let predicate: PolicyPredicate
        switch predicateName {
        case "gitPush":
            var force = GitPushForceConstraint.any
            if let text = try string("force") {
                guard let parsed = GitPushForce(rawValue: text) else {
                    throw ManagedPolicyError("\"\(path).force\" must be one of force, forceWithLease, none")
                }
                force = .exactly(parsed)
            }
            predicate = .gitPush(force: force, branch: try line("branch"))
        case "gitDiscardWorktree":
            predicate = .gitDiscardWorktree(pathspec: try line("pathspec"))
        case "gitReset":
            var mode: GitResetMode?
            if let text = try string("mode") {
                guard let parsed = GitResetMode(rawValue: text) else {
                    throw ManagedPolicyError("\"\(path).mode\" must be one of hard, soft, mixed, merge, keep")
                }
                mode = parsed
            }
            predicate = .gitReset(mode: mode)
        case "gitClean":
            predicate = .gitClean(force: try flag("flag_force"), directories: try flag("directories"))
        case "filesystemDelete":
            predicate = .filesystemDelete(recursive: try flag("recursive"), force: try flag("flag_force"))
        default:
            predicate = .filesystemMove
        }
        var english: String?
        if let text = try string("english") {
            guard text.count <= maximumEnglish, isOneLine(text) else {
                throw ManagedPolicyError("\"\(path).english\" must be one line of at most \(maximumEnglish) characters")
            }
            english = text
        }
        return PolicyDocumentRule(id: id, verdict: verdict, predicate: predicate, english: english)
    }

    /// No control characters: the text reaches terminals and logs.
    private static func isOneLine(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }
}
