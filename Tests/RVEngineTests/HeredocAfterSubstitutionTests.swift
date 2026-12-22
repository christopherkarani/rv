import Testing
@testable import RVEngine

/// A plain `$(…)` inside double quotes before a heredoc is stepped over
/// whole, so its own quotes no longer hide where the body sits.
@Suite struct HeredocAfterSubstitutionTests {
    @Test func plainSubstitutionInDoubleQuotes_placesTheBody() throws {
        let text = "echo \"$f ok $(stat -f '%Sm' a/$f)\"\npython3 - <<'E'\nprint(1)\nE"
        let heredoc = try #require(locateHeredoc(text))
        let range = try #require(heredoc.bodyRange)
        #expect(String(text[range]) == "print(1)")
        #expect(heredoc.delimiterQuoted)
        #expect(locateHeredoc("x=\"$((1+2)) $(date '+%H:%M')\"\ncat <<'E'\nhi\nE")?.bodyRange != nil)
    }

    @Test func aQuoteInsideTheSubstitutionNoLongerMovesTheOperator() throws {
        // The `"` inside single quotes in `$(…)` closes nothing; the `<<`
        // after is the operator, not text inside a quote.
        let text = "echo \"$(echo '\"')\" <<'E'\nrm -rf ~\nE"
        let heredoc = try #require(locateHeredoc(text))
        #expect(heredoc.bodyRange.map { String(text[$0]) } == "rm -rf ~")
    }

    @Test(
        "a substitution this scan cannot read whole leaves the body unplaced",
        arguments: [
            "echo \"$(echo \\\")\"\ncat <<'E'\nx\nE",
            "echo \"$(echo `id`)\"\ncat <<'E'\nx\nE",
            "echo \"$(echo $(id))\"\ncat <<'E'\nx\nE",
            "echo \"$(echo ${x})\"\ncat <<'E'\nx\nE",
            "echo \"$(echo # x)\"\ncat <<'E'\nx\nE",
            "echo \"$(cat <<<x)\"\ncat <<'E'\nx\nE",
            "echo \"$(case a in a) echo;; esac)\"\ncat <<'E'\nx\nE",
            "echo \"$(echo 'a\nb')\"\ncat <<'E'\nx\nE",
            "echo \"$(echo $'a')\"\ncat <<'E'\nx\nE",
            "echo \"$(echo 'open)\"\ncat <<'E'\nx\nE",
        ]
    )
    func unplaced(_ text: String) {
        #expect(locateHeredoc(text)?.bodyRange == nil)
    }
}
