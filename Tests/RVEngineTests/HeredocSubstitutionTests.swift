import Testing
@testable import RVEngine
import Foundation

/// An unquoted heredoc body runs its substitutions: each becomes its own
/// `: $(...)` line; the rest of the body stays data.
@Suite struct HeredocSubstitutionTests {
    @Test func eachSubstitutionIsItsOwnLine_outOfCommandPosition() {
        #expect(heredocSubstitutionLines("feat: add $(date) and `whoami`") == ": $(date)\n: `whoami`")
        #expect(heredocSubstitutionLines("plain text") == String(repeating: " ", count: 10))
    }

    @Test func escapedSubstitutionsAreText() {
        #expect(heredocSubstitutionLines(#"cost \$(date) and \`x\`"#).trimmingCharacters(in: .whitespaces).isEmpty)
        // An escaped backslash leaves the `$(` live.
        #expect(heredocSubstitutionLines(#"a \\$(date)"#) == ": $(date)")
    }

    @Test func quotedCloserIsMatched_commentOrCaseKeepsTheRestVisible() {
        #expect(heredocSubstitutionLines("$( echo ')' ; cat k )") == ": $( echo ')' ; cat k )")
        #expect(heredocSubstitutionLines("$(# )\ncat k)") == "$(# )\ncat k)")
        #expect(heredocSubstitutionLines("$(case x in x) cat k;; esac)") == "$(case x in x) cat k;; esac)")
        #expect(heredocSubstitutionLines("$(cat k") == "$(cat k")
    }

    @Test func lineContinuationsAreJoinedBeforeScanning() {
        #expect(heredocSubstitutionLines("$\\\n(cat k)") == ": $(cat k)")
        #expect(heredocSubstitutionLines("`cat \\\nk`") == ": `cat k`")
        // An escaped backslash before the newline is text, not a continuation.
        #expect(heredocSubstitutionLines("$\\\\\n(cat k)").contains(": $(") == false)
    }

    @Test func pastTheCap_theBodyIsUnscannable() {
        let lines = heredocSubstitutionLines(String(repeating: "a$(b)", count: 9_000))
            .split(separator: "\n").map(String.init)
        #expect(lines.count == maxHeredocSubstitutions + 1)
        #expect(lines.last == unscannableSegment)
    }

    @Test func backslashDelimiterIsQuoted() {
        #expect(locateHeredoc("cat <<\\EOF > f\n$(date)\nEOF")?.delimiterQuoted == true)
        #expect(locateHeredoc("cat <<'EOF' > f\n$(date)\nEOF")?.delimiterQuoted == true)
        #expect(locateHeredoc("cat <<EOF > f\n$(date)\nEOF")?.delimiterQuoted == false)
    }
}
