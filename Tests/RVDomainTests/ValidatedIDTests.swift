import RVDomain
import Testing

/// Validated ids have one public way in, `init?(rawValue:)`, and it
/// validates. Constants rv writes down use `init(unchecked:)`; these
/// tests prove each one would have passed validation anyway.
@Suite struct ValidatedIDTests {
    @Test(arguments: [
        PackID.coreFilesystem, .coreGit, .coreSecrets, .coreJudge, .coreMCP, .systemDisk, .strictGit, .typedGit,
    ])
    func packConstantsAreValid(_ id: PackID) {
        #expect(PackID(rawValue: id.rawValue) == id)
    }

    @Test(arguments: ["", "Core.git", "core..git", "core.", "../x", "core git", "core.git/x"])
    func invalidPackSpellingsAreRefused(_ raw: String) {
        #expect(PackID(rawValue: raw) == nil)
    }

    /// Where a `PackID` is wanted, a literal gives one; the same spelling
    /// held in a variable is text, and is validated.
    @Test func aLiteralNeedsNoUnwrap() {
        let rule = RuleID(pack: PackID(rawValue: "core.git"), pattern: "reset-hard")
        #expect(rule.pack == .coreGit)
        let text = "Core.git"
        #expect(PackID(rawValue: text) == nil)
    }

    @Test func invalidAgentDefinitionNameIsRefused() {
        #expect(AgentDefinitionID(rawValue: "") == nil)
        #expect(AgentDefinitionID(rawValue: "../etc") == nil)
    }

    @Test func contentDigestNeedsLowercaseHex64() {
        #expect(ContentPayloadDigest(rawValue: String(repeating: "a", count: 64)) != nil)
        #expect(ContentPayloadDigest(rawValue: String(repeating: "A", count: 64)) == nil)
        #expect(ContentPayloadDigest(rawValue: "abc") == nil)
    }
}
