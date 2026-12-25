import Foundation
import RVDomain

/// Packs the owner writes (G5, Q8): `~/.config/rv/packs/<name>.json`, the
/// same schema as a bundled pack, loaded next to the bundled catalog as
/// `custom.<name>`.
///
/// A custom pack can only add stops. It is refused, whole, when it could do
/// anything else or when rv cannot read it exactly as written:
///
/// - its id is `custom.<file name>`, so it can never be, or shadow, a
///   bundled pack, category or preset;
/// - it has no `safe_patterns` (an allow-type rule) and every rule is
///   `critical` or `high` (a medium or low match lets the command run);
/// - every rule has a name, a reason, a safer command and at least one
///   `stop` example (G1), and every pattern compiles;
/// - sizes are bounded (`CustomPackLimits`), and no text holds a control
///   or format character that could rewrite a terminal line.
///
/// A refused pack is left out with a one-line reason; the bundled packs and
/// every other custom pack load as before. Pure: the file bytes come from
/// the caller, and so does the pattern check (the engine's own compile).
public enum CustomPack {
    /// The id prefix every custom pack carries.
    public static let namespace = PackID.ownerNamespace

    /// `custom.<stem>` for a valid stem (`acme_deploy`), else nil.
    public static func packID(stem: String) -> PackID? {
        guard isValidStem(stem) else { return nil }
        return PackID(validating: "\(namespace).\(stem)")
    }

    /// Whether every JSON parser reads `data` the same way: UTF-8, with no
    /// key written twice. Only then can a caller trust the `id` it reads.
    public static func readsUnambiguously(_ data: Data) -> Bool {
        JSONKeyScan.encodingProblem(data) == nil && JSONKeyScan.duplicateKeyProblem(data) == nil
    }

    /// The stem of a custom pack id (`custom.acme_deploy` → `acme_deploy`).
    public static func stem(of id: PackID) -> String? {
        let prefix = namespace + "."
        guard id.rawValue.hasPrefix(prefix) else { return nil }
        return String(id.rawValue.dropFirst(prefix.count))
    }

    /// Lowercase letter first, then lowercase letters, digits and `_`.
    public static func isValidStem(_ stem: String) -> Bool {
        guard let first = stem.unicodeScalars.first, stem.unicodeScalars.count <= CustomPackLimits.maxStemLength,
              (97...122).contains(first.value)
        else { return false }
        return stem.unicodeScalars.allSatisfy { scalar in
            (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar == "_"
        }
    }

    /// Validates one file. `fileName` is the name in the packs folder
    /// (`acme_deploy.json`); `builtIn` is the bundled index, whose names a
    /// custom pack may never take; `patternProblem` compiles a pattern the
    /// way the engine does and returns why it does not, or nil.
    public static func load(
        fileName: String,
        data: Data,
        builtIn: PackIndex,
        patternProblem: (String) -> String?
    ) -> Result<PackDocument, CustomPackProblem> {
        let stem = fileName.hasSuffix(".json") ? String(fileName.dropLast(5)) : fileName
        let derived = packID(stem: stem)
        func refuse(_ why: String) -> Result<PackDocument, CustomPackProblem> {
            .failure(CustomPackProblem(fileName: fileName, packID: derived, why: why, keywords: recoverKeywords(data)))
        }
        guard let id = derived else {
            return refuse("the file name must be lowercase letters, digits and _ (such as acme_deploy.json)")
        }
        if let clash = clash(builtIn: builtIn) { return refuse(clash) }
        guard data.count <= CustomPackLimits.maxFileBytes else {
            return refuse("the file is over \(CustomPackLimits.maxFileBytes / 1024) KB")
        }
        // Two parsers read this file (JSONSerialization keeps a repeated
        // key's last value, JSONDecoder its first), so a repeated key could
        // make the id rv checks differ from the id it loads. Refuse it.
        if let why = JSONKeyScan.encodingProblem(data) { return refuse(why) }
        if let why = JSONKeyScan.duplicateKeyProblem(data) { return refuse(why) }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            return refuse("not valid JSON (a pack is one JSON object)")
        }
        guard let object = parsed as? [String: Any] else {
            return refuse("not valid JSON (a pack is one JSON object)")
        }
        if let why = topLevelProblem(object, id: id) { return refuse(why) }
        let document: PackDocument
        do {
            document = try PackJSON.decodeDocument(data)
        } catch {
            return refuse(describe(error))
        }
        // The id the engine will run must be the id checked above.
        guard document.id == id else {
            return refuse("id must be \(id.rawValue), from the file name")
        }
        if let why = documentProblem(document, patternProblem: patternProblem) { return refuse(why) }
        var custom = document
        custom.category = namespace
        custom.enabledByDefault = false
        return .success(custom)
    }

    /// The `keywords` of a file rv refused, when it still reads as a JSON
    /// object with a plain, bounded keyword list; else none. Only ever used
    /// to stop commands (`PackLibrary.failClosedDocuments`).
    public static func recoverKeywords(_ data: Data) -> [String] {
        guard data.count <= CustomPackLimits.maxFileBytes,
              // swallow: a file that is not JSON has no keywords to recover; it stays refused and reported
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let keywords = object["keywords"] as? [String]
        else { return [] }
        return Array(keywords.filter { keyword in
            keyword.trimmingCharacters(in: .whitespaces).isEmpty == false
                && keyword.count <= CustomPackLimits.maxKeywordLength
                && keyword.unicodeScalars.contains(where: DisplayedText.needsEscape) == false
        }.prefix(CustomPackLimits.maxKeywords))
    }

    /// Why no custom pack can load next to this bundled index, or nil.
    static func clash(builtIn: PackIndex) -> String? {
        let taken = builtIn.categories[namespace] != nil || builtIn.presets[namespace] != nil
            || builtIn.packIDs.contains { $0.rawValue == namespace || $0.rawValue.hasPrefix(namespace + ".") }
        return taken ? "rv's own packs use the name \(namespace), so custom packs are off" : nil
    }

    private static let allowedKeys: Set<String> = [
        "schema_version", "id", "name", "version", "description", "keywords", "destructive_patterns",
    ]
    private static let allowedRuleKeys: Set<String> = [
        "name", "pattern", "severity", "description", "explanation", "safer_command", "who_acts", "examples",
    ]

    private static func topLevelProblem(_ object: [String: Any], id: PackID) -> String? {
        if object["safe_patterns"] != nil {
            return "custom packs only add stops: remove safe_patterns"
        }
        if object["enabled_by_default"] != nil {
            return "custom packs start off: remove enabled_by_default (turn one on with rv protect \(id.rawValue))"
        }
        if let unknown = object.keys.sorted().first(where: { allowedKeys.contains($0) == false }) {
            return "unknown key \(DisplayedText.field(unknown))"
        }
        guard (object["schema_version"] as? Int) == 1 else { return "schema_version must be 1" }
        guard let written = object["id"] as? String else { return "missing id" }
        guard written == id.rawValue else {
            return "id must be \(id.rawValue), from the file name (it says \(DisplayedText.field(written)))"
        }
        guard let rules = object["destructive_patterns"] as? [Any], rules.isEmpty == false else {
            return "destructive_patterns needs at least one rule"
        }
        guard rules.count <= CustomPackLimits.maxRules else {
            return "more than \(CustomPackLimits.maxRules) rules"
        }
        for (index, rule) in rules.enumerated() {
            guard let rule = rule as? [String: Any] else { return "destructive_patterns[\(index)] is not an object" }
            if let unknown = rule.keys.sorted().first(where: { allowedRuleKeys.contains($0) == false }) {
                return "\(ruleLabel(index, rule["name"])): unknown key \(DisplayedText.field(unknown))"
            }
            if rule["description"] == nil {
                return "\(ruleLabel(index, rule["name"])): missing description (the reason rv shows when it stops)"
            }
        }
        return nil
    }

    private static func documentProblem(_ document: PackDocument, patternProblem: (String) -> String?) -> String? {
        if let why = text(document.name, "name", max: CustomPackLimits.maxNameLength, required: true) { return why }
        if let why = text(document.description, "description", max: CustomPackLimits.maxReasonLength) { return why }
        guard document.keywords.isEmpty == false else {
            return "keywords needs at least one word (rv only runs a pack whose keyword is in the command)"
        }
        guard document.keywords.count <= CustomPackLimits.maxKeywords else {
            return "more than \(CustomPackLimits.maxKeywords) keywords"
        }
        for keyword in document.keywords {
            if let why = text(keyword, "keyword", max: CustomPackLimits.maxKeywordLength, required: true) { return why }
        }
        var names = Set<String>()
        for (index, (rule, guidance)) in zip(document.destructive, document.guidance).enumerated() {
            let label = ruleLabel(index, rule.name)
            guard isValidRuleName(rule.name) else {
                return "\(label): name must be lowercase letters, digits, - and _"
            }
            guard names.insert(rule.name).inserted else { return "\(label): two rules are named \(rule.name)" }
            guard rule.severity.blocksByDefault else {
                return "\(label): severity must be critical or high (custom rules stop commands)"
            }
            guard rule.pattern.isEmpty == false, rule.pattern.count <= CustomPackLimits.maxPatternLength else {
                return "\(label): pattern must be 1 to \(CustomPackLimits.maxPatternLength) characters"
            }
            if let why = patternProblem(rule.pattern) { return "\(label): pattern does not compile (\(why))" }
            if let why = text(rule.reason, "\(label): description", max: CustomPackLimits.maxReasonLength, required: true) {
                return why
            }
            if let why = rule.explanation.flatMap({ explanationProblem($0, label: label) }) { return why }
            guard let safer = guidance.saferCommand else {
                return "\(label): missing safer_command (what to run instead)"
            }
            if let why = text(safer, "\(label): safer_command", max: CustomPackLimits.maxCommandLength) { return why }
            if let why = guidance.whoActs.flatMap({ text($0, "\(label): who_acts", max: CustomPackLimits.maxNameLength) }) {
                return why
            }
            guard guidance.examples.stop.isEmpty == false else {
                return "\(label): examples.stop needs at least one command the rule stops"
            }
            let examples = guidance.examples.stop + guidance.examples.allow
            guard examples.count <= CustomPackLimits.maxExamples else {
                return "\(label): more than \(CustomPackLimits.maxExamples) examples"
            }
            for example in examples {
                if let why = text(example, "\(label): example", max: CustomPackLimits.maxCommandLength, required: true) {
                    return why
                }
            }
        }
        return nil
    }

    /// Plain one-line text, bounded. Nil when it is fine.
    private static func text(_ value: String, _ field: String, max: Int, required: Bool = false) -> String? {
        if required, value.trimmingCharacters(in: .whitespaces).isEmpty { return "\(field) is empty" }
        if value.count > max { return "\(field) is over \(max) characters" }
        if value.unicodeScalars.contains(where: DisplayedText.needsEscape) {
            return "\(field) has a control character"
        }
        return nil
    }

    /// Explanations may span lines (bundled ones do); nothing else may hide.
    private static func explanationProblem(_ value: String, label: String) -> String? {
        if value.count > CustomPackLimits.maxExplanationLength {
            return "\(label): explanation is over \(CustomPackLimits.maxExplanationLength) characters"
        }
        let hidden = value.unicodeScalars.contains { $0 != "\n" && DisplayedText.needsEscape($0) }
        return hidden ? "\(label): explanation has a control character" : nil
    }

    private static func isValidRuleName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.count <= CustomPackLimits.maxRuleNameLength,
              (97...122).contains(first.value) || (48...57).contains(first.value)
        else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar == "-" || scalar == "_"
        }
    }

    private static func ruleLabel(_ index: Int, _ name: Any?) -> String {
        if let name = name as? String, isValidRuleName(name) { return "rule \(name)" }
        return "rule \(index + 1)"
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            return "missing \(path(context.codingPath + [key]))"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return "\(path(context.codingPath)) has the wrong type"
        case DecodingError.dataCorrupted(let context):
            return context.codingPath.isEmpty
                ? "not valid JSON" : "\(path(context.codingPath)): \(DisplayedText.field(context.debugDescription))"
        case PackLoadError.invalidSeverity(let severity):
            return "severity \(DisplayedText.field(severity)) is not critical or high"
        default:
            return "rv cannot read it"
        }
    }

    private static func path(_ keys: [CodingKey]) -> String {
        keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .replacingOccurrences(of: ".[", with: "[")
    }
}

/// Bounds on what one custom pack may hold, so a pack's cost stays near a
/// bundled pack's. Pattern search time is bounded per evaluate as for
/// every pack (`PatternBudget`).
public enum CustomPackLimits {
    public static let maxPacks = 32
    public static let maxFileBytes = 64 * 1024
    public static let maxRules = 64
    public static let maxStemLength = 40
    public static let maxRuleNameLength = 48
    /// The longest bundled pattern is under 2,000 characters; a custom one
    /// stays well under it.
    public static let maxPatternLength = 1024
    public static let maxKeywords = 16
    public static let maxKeywordLength = 40
    public static let maxNameLength = 60
    public static let maxReasonLength = 200
    public static let maxExplanationLength = 2000
    public static let maxCommandLength = 300
    public static let maxExamples = 32
}

/// Every custom pack read from the packs folder: the ones that load and
/// the ones refused, each in file-name order.
public struct CustomPackSet: Equatable, Sendable {
    public var loaded: [PackDocument]
    public var refused: [CustomPackProblem]

    public init(loaded: [PackDocument] = [], refused: [CustomPackProblem] = []) {
        self.loaded = loaded.sorted { $0.id.rawValue < $1.id.rawValue }
        self.refused = refused.sorted { $0.fileName < $1.fileName }
    }

    public static let empty = CustomPackSet()

    /// The set from each file's own result, keeping at most
    /// `CustomPackLimits.maxPacks` loaded packs (by file name).
    public init(results: [(fileName: String, result: Result<PackDocument, CustomPackProblem>)]) {
        var loaded: [PackDocument] = []
        var refused: [CustomPackProblem] = []
        for entry in results.sorted(by: { $0.fileName < $1.fileName }) {
            switch entry.result {
            case .success(let document)
                where document.id != CustomPack.packID(stem: String(entry.fileName.dropLast(5)))
                    || loaded.contains(where: { $0.id == document.id }):
                refused.append(CustomPackProblem(
                    fileName: entry.fileName, packID: CustomPack.packID(stem: String(entry.fileName.dropLast(5))),
                    why: "id must be custom.<file name>", keywords: document.keywords))
            case .success(let document) where loaded.count < CustomPackLimits.maxPacks:
                loaded.append(document)
            case .success(let document):
                refused.append(CustomPackProblem(
                    fileName: entry.fileName, packID: document.id,
                    why: "rv reads at most \(CustomPackLimits.maxPacks) custom packs", keywords: document.keywords))
            case .failure(let problem):
                refused.append(problem)
            }
        }
        self.init(loaded: loaded, refused: refused)
    }

    /// The refusal for a pack id, if that pack did not load.
    public func problem(for id: PackID) -> CustomPackProblem? {
        refused.first { $0.packID == id }
    }
}

/// Finds a key written twice in one JSON object, at any depth, and any key
/// written with a backslash escape (`"\u0069d"` is `"id"`), which would let
/// two spellings name one key. Scans bytes only; the parsers decide the rest.
enum JSONKeyScan {
    /// The key scan reads UTF-8 bytes, but both parsers also take UTF-16
    /// and UTF-32, which the scan would read out of step. A pack is one
    /// UTF-8 JSON object: no NUL byte, valid UTF-8, `{` first.
    static func encodingProblem(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let first = bytes.first { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
        guard bytes.contains(0) == false, first == UInt8(ascii: "{"),
              String(validating: bytes, as: UTF8.self) != nil
        else { return "not UTF-8 JSON (a pack is one JSON object, saved as UTF-8)" }
        return nil
    }

    static func duplicateKeyProblem(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        // One entry per open container: nil for an array, the keys so far for an object.
        var stack: [Set<[UInt8]>?] = []
        var expectingKey = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "{"):
                stack.append([])
                expectingKey = true
            case UInt8(ascii: "["):
                stack.append(nil)
                expectingKey = false
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if stack.isEmpty == false { stack.removeLast() }
                expectingKey = false
            case UInt8(ascii: ","):
                expectingKey = stack.last.map { $0 != nil } ?? false
            case UInt8(ascii: "\""):
                var end = index + 1
                var escaped = false
                while end < bytes.count {
                    if bytes[end] == UInt8(ascii: "\\") { escaped = true; end += 2; continue }
                    if bytes[end] == UInt8(ascii: "\"") { break }
                    end += 1
                }
                if expectingKey, let top = stack.indices.last, var keys = stack[top] {
                    let key = Array(bytes[(index + 1)..<min(end, bytes.count)])
                    let shown = String(decoding: key, as: UTF8.self)
                    if escaped { return "the key \(DisplayedText.field(shown)) uses an escape; write it plainly" }
                    if keys.insert(key).inserted == false {
                        return "the key \(DisplayedText.field(shown)) is written twice in one object"
                    }
                    stack[top] = keys
                    expectingKey = false
                }
                index = end
            default:
                break
            }
            index += 1
        }
        return nil
    }
}
