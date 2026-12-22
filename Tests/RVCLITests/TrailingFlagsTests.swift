import Testing

@testable import RVCLI

struct TrailingFlagsTests {
    @Test func flagsAfterAQuotedCommandAreRvs() throws {
        let flags = try TrailingFlags.split(["git push --force", "--json", "--all"], verb: "why", extra: "--all")
        #expect(flags.command == ["git push --force"])
        #expect(flags.json)
        #expect(flags.extra)
    }

    @Test func unquotedWordsStayTheCommand() throws {
        let parts = ["git", "push", "--force"]
        #expect(try TrailingFlags.split(parts, verb: "why", extra: "--all").command == parts)
        #expect(try TrailingFlags.split(["nope", "--bogus"], verb: "why", extra: "--all").command == ["nope", "--bogus"])
    }

    @Test func anUnknownFlagAfterAQuotedCommandIsAUsageError() {
        #expect(throws: CLIUsageError.self) {
            try TrailingFlags.split(["git status", "--bogus"], verb: "test", extra: "--explain")
        }
    }

    @Test func aQuotedCommandFollowedByWordsIsLeftAlone() throws {
        let parts = ["git status", "and", "--more"]
        #expect(try TrailingFlags.split(parts, verb: "test", extra: "--explain").command == parts)
    }
}
