import Testing
import RVDomain
@testable import RVEngine

// MARK: - Single entry: matching-view goldens mirror NormalizeTests/CommandPeelTests

@Suite struct ShellPipelineTests {
    @Test func parse_matchingMasksDataRoles() {
        // Exact goldens mirror NormalizeTests: data payloads become spaces,
        // structure survives. Negative `contains` checks alone would pass even
        // if masking silently stopped working.
        let masked16 = String(repeating: " ", count: 16)
        let commit = ShellPipeline.parse("git commit -m \"git reset --hard\"").matching
        #expect(commit.rawValue == "git commit -m " + masked16)
        let attached = ShellPipeline.parse("git commit --message=\"git reset --hard\"").matching
        #expect(attached.rawValue == "git commit --message=" + masked16)
        let search = ShellPipeline.parse("git grep -n \"rm -rf\"").matching
        #expect(search.rawValue == "git grep -n " + String(repeating: " ", count: 6))
    }

    @Test func parse_matchingMasksHeredocWriteBodyKeepsExecutingSink() {
        let write = ShellPipeline.parse(
            "cat > /tmp/note.md << 'EOF'\nSee git reset --hard\nEOF"
        ).matching
        #expect(write.rawValue.contains("reset") == false)
        #expect(write.rawValue.contains("cat"))
        // Exact golden: the masked body line leaves no tokens behind, so
        // only the de-quoted header and the delimiter survive.
        #expect(write.rawValue == "cat > /tmp/note.md << EOF\nEOF")
        let executing = ShellPipeline.parse(
            "cat <<'EOF' | bash\ngit reset --hard\nEOF"
        ).matching
        #expect(executing.rawValue.contains("git reset --hard"))
    }

    @Test func parse_matchingSurfacesAnsiCArgv0BeforeStrip() {
        // Mask-before-strip order is load-bearing: `$'sudo'` must surface as
        // a wrapper before the strip loop runs.
        #expect(ShellPipeline.parse("$'sudo' git status").matching == "git status")
    }

    @Test func adapters_agreeWithSingleParse() {
        // Both thin adapters must agree with the facade on every input shape,
        // including the empty and budget-limited paths. The matching entries
        // use the matching-only fast path while `peel` delegates to `parse`;
        // `bash -c` is the only shape where a complete peel carries
        // `executing` != `matching`.
        let inputs = [
            "sudo git reset --hard",
            "\"git\" reset --hard",
            "git commit -m \"git reset --hard\"",
            "bash -c 'git reset --hard'",
            "cat > /tmp/note.md << 'EOF'\nSee git reset --hard\nEOF",
            "cat <<'EOF' | bash\ngit reset --hard\nEOF",
            "$'sudo' git status",
            "sudo --not-a-flag git status",
            "",
            "   ",
        ]
        for input in inputs {
            let parsed = ShellPipeline.parse(input)
            #expect(Normalize.matchingView(of: input) == parsed.matching)
            #expect(
                Normalize.matchingView(of: ShellCommand(rawValue: input)) == parsed.matching
            )
            #expect(CommandPeelCore.matchingView(of: input) == parsed.matching)
            switch CommandPeelCore.peel(ShellCommand(rawValue: input)) {
            case .complete(let matching, let executing, let layers):
                #expect(matching == parsed.matching)
                #expect(parsed.executing == executing)
                #expect(layers == parsed.layers)
            case .limited(let matching, let layers):
                #expect(matching == parsed.matching)
                #expect(parsed.executing == nil)
                #expect(layers == parsed.layers)
            }
        }
    }
}

// MARK: - Single entry: stage outputs and typed errors

@Suite struct ShellPipelineStagesTests {
    @Test func parse_splitsSegmentsOnNewlines() {
        let parsed = ShellPipeline.parse("echo a\ngit status")
        #expect(parsed.segments.map(\.program) == ["echo", "git"])
        #expect(parsed.segments.map(\.args) == [["a"], ["status"]])
        #expect(parsed.error == nil)
    }

    @Test func parse_segmentsIncludeHeredocBodyLines() {
        // Segments derive from raw (unpeeled) tokens: the masked body line
        // still surfaces as an `Argv` segment. Only `matching` sees the
        // heredoc-masked text.
        let parsed = ShellPipeline.parse(
            "cat > /tmp/note.md << 'EOF'\nSee git reset --hard\nEOF"
        )
        #expect(parsed.segments.map(\.program) == ["cat", "See", "EOF"])
        #expect(
            parsed.segments.map(\.args) == [
                [">", "/tmp/note.md", "<<", "EOF"],
                ["git", "reset", "--hard"],
                [],
            ]
        )
        #expect(parsed.matching.rawValue.contains("reset") == false)
    }

    @Test func parse_emptyInput_reportsEmptyCommand() {
        for input in ["", "   "] {
            let parsed = ShellPipeline.parse(input)
            #expect(parsed.error == .emptyCommand)
            #expect(parsed.segments == [])
            #expect(parsed.tokens == [])
            #expect(parsed.matching == "")
        }
    }

    @Test func parse_newlineOnlyInput_reportsEmptyCommand() {
        // Structural newlines are tokens but carry no command words, so the
        // parse stage still reports `.emptyCommand` with an empty grant key.
        for input in ["\n", "\n\n"] {
            let parsed = ShellPipeline.parse(input)
            #expect(parsed.error == .emptyCommand)
            #expect(parsed.segments == [])
            #expect(parsed.tokens == [ShellPipeline.Token(lexeme: "\n", wasQuoted: false)])
            #expect(parsed.matching == "")
        }
    }

    @Test func parse_bashDashC_keepsGrantKey() {
        let parsed = ShellPipeline.parse("bash -c 'git reset --hard'")
        #expect(parsed.matching.rawValue == "bash -c git reset --hard")
        #expect(parsed.executing?.rawValue == "git reset --hard")
        #expect(parsed.layers == [.bash])
        #expect(parsed.error == nil)
    }

    @Test func parse_limitedUnwrap_reportsTypedError() {
        let parsed = ShellPipeline.parse("sudo --not-a-flag git status")
        #expect(parsed.error == .unwrapLimited(layers: [.sudo]))
        #expect(parsed.executing == nil)
        #expect(parsed.layers == [.sudo])
        #expect(parsed.matching.rawValue == "sudo --not-a-flag git status")
    }

    @Test func peelStage_masksHeredocWriteBody() {
        let write = ShellPipeline.peelStage(
            "cat > /tmp/note.md << 'EOF'\nSee git reset --hard\nEOF"
        )
        #expect(write.contains("reset") == false)
        #expect(write.contains("cat"))
        // Exact golden mirrors the facade golden: the masked body line keeps
        // its width as spaces while the header and delimiter survive verbatim.
        #expect(
            write == "cat > /tmp/note.md << 'EOF'\n"
                + String(repeating: " ", count: "See git reset --hard".count)
                + "\nEOF"
        )
        let sink = "cat <<'EOF' | bash\ngit reset --hard\nEOF"
        #expect(ShellPipeline.peelStage(sink) == sink)
        #expect(ShellPipeline.peelStage("   ") == "")
    }
}
