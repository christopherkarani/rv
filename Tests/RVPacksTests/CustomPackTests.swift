import Foundation
import Testing
import RVDomain
@testable import RVPacks

/// G5: what a custom pack may hold, and why one is refused.
@Suite struct CustomPackTests {
    static let index: PackIndex = {
        // Pack selection only needs the bundled index's names.
        (try? PackRegistry.loadIndex())!
    }()

    static func rule(_ overrides: [String: Any] = [:], dropping: [String] = []) -> [String: Any] {
        var rule: [String: Any] = [
            "name": "prod-rollback",
            "pattern": #"\bacme\s+rollback\s+--env\s+prod\b"#,
            "severity": "critical",
            "description": "Rolls production back.",
            "safer_command": "acme status --env prod",
            "examples": ["stop": ["acme rollback --env prod"], "allow": ["acme rollback --env staging"]],
        ]
        for (key, value) in overrides { rule[key] = value }
        for key in dropping { rule.removeValue(forKey: key) }
        return rule
    }

    static func pack(_ overrides: [String: Any] = [:], rules: [[String: Any]]? = nil, id: String = "custom.acme") -> Data {
        var pack: [String: Any] = [
            "schema_version": 1,
            "id": id,
            "name": "Acme",
            "description": "Acme deploy tool.",
            "keywords": ["acme"],
            "destructive_patterns": rules ?? [rule()],
        ]
        for (key, value) in overrides { pack[key] = value }
        return try! JSONSerialization.data(withJSONObject: pack)
    }

    static func load(_ data: Data, fileName: String = "acme.json", compiles: Bool = true) -> Result<PackDocument, CustomPackProblem> {
        CustomPack.load(fileName: fileName, data: data, builtIn: index) { _ in compiles ? nil : "bad" }
    }

    static func why(_ result: Result<PackDocument, CustomPackProblem>) -> String? {
        if case .failure(let problem) = result { return problem.why }
        return nil
    }

    @Test func validPack_loadsAsCustomCategoryAndOff() throws {
        let document = try Self.load(Self.pack()).get()
        #expect(document.id.rawValue == "custom.acme")
        #expect(document.category == "custom")
        #expect(document.enabledByDefault == false)
        #expect(document.safe.isEmpty)
        #expect(document.destructive.map(\.severity) == [.critical])
        #expect(document.guidance.first?.saferCommand == "acme status --env prod")
        #expect(document.guidance.first?.examples.stop == ["acme rollback --env prod"])
    }

    @Test func idMustBeCustomDotFileName() {
        #expect(Self.why(Self.load(Self.pack(id: "database.redis")))?.contains("id must be custom.acme") == true)
        #expect(Self.why(Self.load(Self.pack(id: "custom.other")))?.contains("id must be custom.acme") == true)
        #expect(Self.why(Self.load(Self.pack(), fileName: "Acme-Deploy.json"))?.contains("file name") == true)
    }

    @Test("a pack is refused for its version, an empty word and a text that is too long")
    func boundsOnWhatAPackSays() {
        #expect(CustomPack.packID(stem: "acme")?.rawValue == "custom.acme")
        for stem in ["", "a.b", "Acme", "a b"] { #expect(CustomPack.packID(stem: stem) == nil, "\(stem)") }
        #expect(Self.why(Self.load(Self.pack(["schema_version": 2]))) == "schema_version must be 1")
        #expect(Self.why(Self.load(Self.pack(["keywords": [" "]]))) == "keyword is empty")
        let long = String(repeating: "a", count: CustomPackLimits.maxReasonLength + 1)
        #expect(Self.why(Self.load(Self.pack(["description": long])))
            == "description is over \(CustomPackLimits.maxReasonLength) characters")
    }

    @Test func builtInIDsCategoriesAndPresetsCanNeverBeTaken() {
        // Every bundled id lives outside the custom namespace, so no custom
        // pack can be one; and an index that used it would turn custom packs off.
        #expect(Self.index.packIDs.allSatisfy { CustomPack.stem(of: $0) == nil })
        #expect(Self.index.categories["custom"] == nil && Self.index.presets["custom"] == nil)
        var clashing = Self.index
        clashing.categories["custom"] = [PackID(unchecked: "custom.acme")]
        let result = CustomPack.load(fileName: "acme.json", data: Self.pack(), builtIn: clashing) { _ in nil }
        #expect(Self.why(result)?.contains("rv's own packs use the name custom") == true)
    }

    @Test func allowTypeRulesAreRefused() {
        let safe = Self.pack(["safe_patterns": [["name": "ok", "pattern": "acme"]]])
        #expect(Self.why(Self.load(safe)) == "custom packs only add stops: remove safe_patterns")
        let medium = Self.pack(rules: [Self.rule(["severity": "medium"])])
        #expect(Self.why(Self.load(medium))?.contains("severity must be critical or high") == true)
        let low = Self.pack(rules: [Self.rule(["severity": "low"])])
        #expect(Self.why(Self.load(low))?.contains("severity must be critical or high") == true)
        let onByDefault = Self.pack(["enabled_by_default": true])
        #expect(Self.why(Self.load(onByDefault))?.contains("custom packs start off") == true)
    }

    @Test func everyRuleNeedsSaferCommandAndStopExample() {
        let noSafer = Self.pack(rules: [Self.rule(dropping: ["safer_command"])])
        #expect(Self.why(Self.load(noSafer)) == "rule prod-rollback: missing safer_command (what to run instead)")
        let noStop = Self.pack(rules: [Self.rule(["examples": ["allow": ["acme status"]]])])
        #expect(Self.why(Self.load(noStop))?.contains("examples.stop needs at least one") == true)
        let noReason = Self.pack(rules: [Self.rule(dropping: ["description"])])
        #expect(Self.why(Self.load(noReason))?.contains("missing description") == true)
        let duplicate = Self.pack(rules: [Self.rule(), Self.rule()])
        #expect(Self.why(Self.load(duplicate))?.contains("two rules are named") == true)
    }

    @Test func badJSONAndBadRegexFailClosedWithOneLine() {
        let broken = Self.load(Data("{ not json".utf8))
        #expect(Self.why(broken) == "not valid JSON (a pack is one JSON object)")
        let regex = Self.load(Self.pack(), compiles: false)
        #expect(Self.why(regex) == "rule prod-rollback: pattern does not compile (bad)")
        for result in [broken, regex] {
            if case .failure(let problem) = result {
                #expect(problem.why.contains("\n") == false)
                #expect(problem.packID?.rawValue == "custom.acme")
            }
        }
    }

    @Test func unknownKeysAreRefusedNotDropped() {
        #expect(Self.why(Self.load(Self.pack(["destructive_pattern": []])))?.contains("unknown key destructive_pattern") == true)
        let typo = Self.pack(rules: [Self.rule(["saferCommand": "x"])])
        #expect(Self.why(Self.load(typo))?.contains("unknown key saferCommand") == true)
        let examplesTypo = Self.pack(rules: [Self.rule(["examples": ["stop": ["acme rollback --env prod"], "deny": ["x"]]])])
        #expect(Self.why(Self.load(examplesTypo)) != nil)
    }

    @Test func sizesAreBounded() {
        let long = String(repeating: "a", count: CustomPackLimits.maxPatternLength + 1)
        #expect(Self.why(Self.load(Self.pack(rules: [Self.rule(["pattern": long])])))?.contains("pattern must be 1 to") == true)
        let many = (0...CustomPackLimits.maxRules).map { Self.rule(["name": "r\($0)"]) }
        #expect(Self.why(Self.load(Self.pack(rules: many)))?.contains("more than") == true)
        let big = Data(repeating: 0x20, count: CustomPackLimits.maxFileBytes + 1)
        #expect(Self.why(Self.load(big))?.contains("KB") == true)
        #expect(Self.why(Self.load(Self.pack(["keywords": [String]()])))?.contains("keywords needs") == true)
    }

    @Test func controlCharactersInShownTextAreRefused() {
        let name = Self.pack(["name": "Acme\u{1B}[2J"])
        #expect(Self.why(Self.load(name)) == "name has a control character")
        let safer = Self.pack(rules: [Self.rule(["safer_command": "acme status\u{202E}"])])
        #expect(Self.why(Self.load(safer))?.contains("control character") == true)
    }

    @Test func setKeepsAtMostMaxPacksAndSortsByFile() throws {
        let results = try (0..<(CustomPackLimits.maxPacks + 2)).map { index in
            let stem = String(format: "p%03d", index)
            let document = try Self.load(Self.pack(id: "custom.\(stem)"), fileName: stem + ".json").get()
            return (fileName: stem + ".json", result: Result<PackDocument, CustomPackProblem>.success(document))
        }
        let set = CustomPackSet(results: results)
        #expect(set.loaded.count == CustomPackLimits.maxPacks)
        #expect(set.refused.count == 2)
        #expect(set.refused.allSatisfy { $0.why.contains("at most") })
    }

    // MARK: - Review: one id, read one way

    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @Test func duplicateID_cannotShadowAnotherPack() {
        // JSONSerialization keeps the last "id", JSONDecoder the first.
        let spoof = Self.text(Self.pack(id: "custom.aaa"))
            .replacingOccurrences(of: #""id":"custom.aaa""#, with: #""id":"custom.acme","id":"custom.aaa""#)
        #expect(spoof.contains(#""id":"custom.acme","id":"custom.aaa""#))
        let result = Self.load(Data(spoof.utf8), fileName: "aaa.json")
        #expect(Self.why(result) == "the key id is written twice in one object")
        let bundled = Self.text(Self.pack(id: "custom.bbb"))
            .replacingOccurrences(of: #""id":"custom.bbb""#, with: #""id":"database.redis","id":"custom.bbb""#)
        #expect(Self.why(Self.load(Data(bundled.utf8), fileName: "bbb.json")) == "the key id is written twice in one object")
    }

    @Test func duplicateOrEscapedKeys_atAnyDepth_areRefused() {
        let nested = Self.text(Self.pack()).replacingOccurrences(of: #""severity":"critical""#,
                                                                with: #""severity":"critical","severity":"low""#)
        #expect(Self.why(Self.load(Data(nested.utf8)))?.contains("severity is written twice") == true)
        let escaped = Self.text(Self.pack()).replacingOccurrences(of: #""id":"custom.acme""#,
                                                                 with: #""\u0069d":"custom.acme""#)
        #expect(Self.why(Self.load(Data(escaped.utf8)))?.contains("uses an escape") == true)
        // Escapes inside values (every pattern has them) are fine.
        #expect((try? Self.load(Self.pack()).get()) != nil)
        // The same key in two different objects is fine.
        let two = Self.pack(rules: [Self.rule(), Self.rule(["name": "other"])])
        #expect((try? Self.load(two).get()) != nil)
    }

    @Test func set_refusesALoadedDocumentWhoseIDIsNotItsFile() throws {
        let acme = try Self.load(Self.pack()).get()
        let set = CustomPackSet(results: [(fileName: "aaa.json", result: .success(acme)), (fileName: "acme.json", result: .success(acme))])
        #expect(set.loaded.map(\.id.rawValue) == ["custom.acme"])
        #expect(set.refused.map(\.fileName) == ["aaa.json"])
    }

    @Test func nonUTF8Input_isRefusedBeforeTheKeyScan() throws {
        let utf8 = Self.text(Self.pack())
        // UTF-16 and UTF-32: both parsers read them, the key scan would not.
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf16, .utf32LittleEndian, .utf32] {
            let data = try #require(utf8.data(using: encoding))
            #expect(Self.why(Self.load(data))?.contains("not UTF-8 JSON") == true, "\(encoding)")
        }
        // A spoof only another encoding would show: refused, never loaded.
        let spoof = utf8.replacingOccurrences(of: #""id":"custom.acme""#, with: #""id":"custom.acme","id":"custom.aaa""#)
        let wide = try #require(spoof.data(using: .utf16LittleEndian))
        #expect(Self.why(Self.load(wide))?.contains("not UTF-8 JSON") == true)
        #expect(Self.why(Self.load(Data(("[" + utf8 + "]").utf8)))?.contains("not UTF-8 JSON") == true)
        #expect(Self.why(Self.load(Data((utf8 + "\u{0}").utf8)))?.contains("not UTF-8 JSON") == true)
        // Leading whitespace is fine.
        #expect((try? Self.load(Data(("\n  " + utf8).utf8)).get()) != nil)
    }

    @Test func setRefusals_keepTheDocumentsKeywords() throws {
        let acme = try Self.load(Self.pack()).get()
        let mismatch = CustomPackSet(results: [(fileName: "aaa.json", result: .success(acme))])
        #expect(mismatch.refused.first?.keywords == ["acme"])
        let many = try (0..<(CustomPackLimits.maxPacks + 1)).map { index in
            let stem = String(format: "p%03d", index)
            let document = try Self.load(Self.pack(id: "custom.\(stem)"), fileName: stem + ".json").get()
            return (fileName: stem + ".json", result: Result<PackDocument, CustomPackProblem>.success(document))
        }
        let capped = CustomPackSet(results: many)
        #expect(capped.refused.count == 1)
        #expect(capped.refused.first?.keywords == ["acme"])
    }

    @Test func refusal_keepsKeywords_andLibraryFailsClosedForThem() throws {
        let low = Self.pack(rules: [Self.rule(["severity": "low"])])
        guard case .failure(let problem) = Self.load(low) else {
            Issue.record("a low rule must be refused")
            return
        }
        #expect(problem.keywords == ["acme"])
        let library = PackLibrary(builtInIndex: Self.index, custom: CustomPackSet(refused: [problem]))
        #expect(library.customDocuments.isEmpty)
        let standIn = try #require(library.failClosedDocuments.first)
        #expect(standIn.id.rawValue == "custom.acme")
        #expect(standIn.destructive.map(\.severity) == [.high])
        #expect(standIn.destructive.first?.reason.contains("did not load") == true)
        #expect(library.index.categories["custom"] == [standIn.id])
        #expect(library.customSelections == ["custom.acme"])
        // Not valid JSON: no keywords, no stand-in, still a known selection.
        guard case .failure(let garbled) = Self.load(Data("{ nope".utf8), fileName: "bad.json") else { return }
        let none = PackLibrary(builtInIndex: Self.index, custom: CustomPackSet(refused: [garbled]))
        #expect(none.failClosedDocuments.isEmpty && none.index == Self.index)
        #expect(none.customSelections == ["custom.bad"])
    }

    @Test func library_withNoCustomPacks_isTheBundledIndexExactly() {
        let library = PackLibrary(builtInIndex: Self.index, custom: .empty)
        #expect(library.index == Self.index)
        #expect(library.customSnapshots.isEmpty)
    }

    @Test func library_addsLoadedPacksAsTheCustomCategory() throws {
        let document = try Self.load(Self.pack()).get()
        let refused = CustomPackProblem(fileName: "bad.json", packID: PackID(unchecked: "custom.bad"), why: "x")
        let library = PackLibrary(builtInIndex: Self.index, custom: CustomPackSet(loaded: [document], refused: [refused]))
        #expect(library.index.categories["custom"] == [document.id])
        #expect(library.index.packCount == Self.index.packCount + 1)
        #expect(library.index.packIDs.contains(document.id))
        #expect(library.index.packIDs.contains(PackID(unchecked: "custom.bad")) == false)
        #expect(library.custom.problem(for: PackID(unchecked: "custom.bad"))?.why == "x")
        // Selection treats it like any pack; the bundled order is unchanged.
        let ordered = PackSet.order(Set(Self.index.packIDs).union([document.id]), index: library.index)
        #expect(ordered.filter { $0 != document.id } == PackSet.order(Set(Self.index.packIDs), index: Self.index))
    }
}
