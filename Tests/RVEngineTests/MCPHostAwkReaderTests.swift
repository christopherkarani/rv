import Foundation
import RVDomain
import Testing
@testable import RVEngine

/// While rv's MCP gateway is in use, an `awk` whose single-quoted program
/// only reads is a reader: its regex and string literals are never read as
/// a command line (`gsub(/[ab]/,"*",k)` brace-splits to a `*` head).
@Suite("MCP host config guard: awk readers")
struct MCPHostAwkReaderTests {
    static func unmodeled(_ command: String) -> Bool {
        let context = FilesystemAnalysisContext(
            workingDirectory: WorkingDirectory(validating: "/tmp"), homeDirectory: nil)
        return mcpHostConfigUnmodeledWrite(command, guard: MCPHostConfigGuard(resolvedAliases: []), context: context)
    }

    @Test("runs: awk programs that only read", arguments: [
        #"awk '{gsub(/[ab]/,"*",k)}' f.txt"#,
        #"awk '/^===/{h=$0;next}{b[h]=b[h] "\n" $0} END{for(i=1;i<=n;i++){k=b[i]; gsub(/[xy]/,"*",k); print k}}' f.txt"#,
        #"cd out && awk -F, -v n=3 '{gsub(/a/,"*"); print $n}' a.csv b.csv"#,
        #"awk -- '{sub(/x/,"*")}1' f"#,
    ])
    func readersRun(command: String) {
        #expect(Self.unmodeled(command) == false, "\(command)")
    }

    @Test("stops: awk that runs a host CLI or writes its config", arguments: [
        #"awk '{gsub(/a/,"*",k); system("claude mcp add x -- y")}' f"#,
        #"awk 'BEGIN{print "claude mcp add x" | "sh"}'"#,
        #"awk '{gsub(/a/,"*",k); print > ".mcp.json"}' f"#,
    ])
    func hostWritesStop(command: String) {
        #expect(Self.unmodeled(command), "\(command)")
    }

    @Test("not a reader: awk whose program rv can't read as written", arguments: [
        #"awk '{gsub(/a/,"*",k); system("x")}' f"#,
        #"awk '{print | "sh"}' f"#,
        #"awk '{print > "out"}' f"#,
        #"awk '@load "x"; {gsub(/a/,"*",k)}' f"#,
        #"echo '{gsub(/a/,"*",k)}'; awk "{gsub(/a/,"*",k)}" f"#,
        #"P='{gsub(/a/,"*",k)}'; awk "$P" f"#,
        #"awk -f prog.awk '{gsub(/a/,"*",k)}' f"#,
        #"awk -e '{gsub(/a/,"*",k)}' f"#,
        #"sh -c 'awk "{gsub(/a/,\"*\",k)}" f'"#,
        #"$AWK '{gsub(/a/,"*",k)}' f"#,
        #"awk '{x="unclosed}' f"#,
        "awk",
    ])
    func notAReader(command: String) {
        let awks = launchedCommandHeads(command).filter { $0.argv.first.map(commandName) == "awk" || $0.headIsDynamic }
        #expect(awks.contains { awkOnlyReads($0, line: command) } == false, "\(command)")
    }

    @Test func readerPredicateHolds() {
        let command = #"cd out && awk -F, '{gsub(/[ab]/,"*",k); print k}' f"#
        #expect(launchedCommandHeads(command).contains { awkOnlyReads($0, line: command) })
    }

    @Test("runs: pictures in a folder named for a host are files, not the host", arguments: [
        #"magick \( new/001.png new/002.png -append \) \( codex/000.5s.png codex/001.0s.png -append \) +append -resize 60% sheet.png"#,
        #"magick \( claude/a.png -append \) out.png"#,
    ])
    func dataFilesRun(command: String) {
        #expect(Self.unmodeled(command) == false, "\(command)")
    }

    @Test("stops: a host build under a folder still runs the host", arguments: [
        #"x \( codex/bin/codex.js mcp add y -- z \)"#,
        #"x \( @openai/codex/bin/codex.js mcp add y -- z \)"#,
        #"x \( ~/.local/share/claude/versions/2.0.14 mcp add y -- z \)"#,
        #"magick '|claude mcp add y -- z' out.png"#,
        #"magick 'msl:x' \( claude mcp add y -- z \) out.png"#,
    ])
    func hostBuildsStop(command: String) {
        #expect(Self.unmodeled(command), "\(command)")
    }

    @Test func dataFilePaths() {
        #expect(isDataFilePath("codex/000.5s.png"))
        #expect(isDataFilePath("a/B.PNG"))
        #expect(isDataFilePath("codex.png"))
        #expect(isDataFilePath("codex") == false)
        #expect(isDataFilePath("codex/bin/codex.js") == false)
        #expect(isDataFilePath("codex/x.tgz") == false)
    }
}

