import Foundation
import RVDomain
import Testing
@testable import RVEngine

/// While rv's MCP gateway is in use, a `sed` whose single-quoted scripts
/// only print or edit the stream is a reader: its regex (`([^)]*)`, which
/// brace and glob readings can spell as a host name) is never read as a
/// command line.
@Suite("MCP host config guard: sed readers")
struct MCPHostSedReaderTests {
    @Test("runs: sed scripts that only read", arguments: [
        #"sed -E 's/  \(in ([^)]*)\)[^[]*\[0x[0-9a-f]+\]/ <\1>/; s/load address.*//' f.txt"#,
        #"sed -n '59,200p' f.txt | sed -E 's/\(in ([^)]*)\)//' | cut -c1-190"#,
        #"sed -nE -e 's/([^)]*)//p' -e '/x/d' f.txt"#,
        #"sed --expression='s/([^)]*)//' f.txt"#,
    ])
    func readersRun(command: String) {
        #expect(MCPHostAwkReaderTests.unmodeled(command) == false, "\(command)")
    }

    @Test("stops: sed that runs or writes, or a host CLI in printed text", arguments: [
        #"sed 's/x/claude mcp add y -- z/e' f"#,
        #"sed -n 's/x/claude mcp add y/p' f | sh"#,
        #"sed '1e claude mcp add y -- z' f"#,
        #"sed 's/([^)]*)//w .mcp.json' f"#,
    ])
    func hostWritesStop(command: String) {
        #expect(MCPHostAwkReaderTests.unmodeled(command), "\(command)")
    }

    @Test("not a reader: sed whose script rv can't read as written, or that edits files", arguments: [
        #"sed 's/([^)]*)//e' f"#,
        #"sed 's/([^)]*)//w out' f"#,
        #"sed -i 's/([^)]*)//' f"#,
        #"sed -i.bak 's/([^)]*)//' f"#,
        #"sed --in-place 's/([^)]*)//' f"#,
        #"sed -f prog.sed f"#,
        #"sed "s/([^)]*)//" f"#,
        #"echo 's/([^)]*)//'; sed "s/([^)]*)//" f"#,
        #"P='s/([^)]*)//'; sed "$P" f"#,
        #"$SED 's/([^)]*)//' f"#,
        #"/usr/bin/sed 's/([^)]*)//' f"#,
        #"sed -l 5 's/([^)]*)//' f"#,
        #"sed 's/unclosed f"#,
        "sed",
    ])
    func notAReader(command: String) {
        let seds = launchedCommandHeads(command).filter { $0.argv.first.map(commandName) == "sed" || $0.headIsDynamic }
        #expect(seds.contains { sedOnlyReads($0, line: command) } == false, "\(command)")
    }

    @Test("scripts read as data: single quotes, or double quotes the shell leaves alone")
    func readOnlyScripts() {
        #expect(readOnlySedScripts(in: ##"sed "s#'/a/rv'#'/b/rv'#" a.py > b.py"##) == ["s#'/a/rv'#'/b/rv'#"])
        #expect(readOnlySedScripts(in: "sed -n 's/x/y/p' f; sed -E -e 's/a/b/' g") == ["s/x/y/p", "s/a/b/"])
        #expect(readOnlySedScripts(in: ##"sed "s#$X#y#" f"##).isEmpty)
        #expect(readOnlySedScripts(in: ##"sed "s#\x#y#" f"##).isEmpty)
        #expect(readOnlySedScripts(in: "sed -i 's/x/y/' f").isEmpty)
        #expect(readOnlySedScripts(in: "sed 's/x/y/w out' f").isEmpty)
        #expect(readOnlySedScripts(in: "echo s/x/y/; sed 's/x/y/' f").isEmpty)
    }

    @Test func readerPredicateHolds() {
        let command = #"sed -E 's/\(in ([^)]*)\)//' f"#
        #expect(launchedCommandHeads(command).contains { sedOnlyReads($0, line: command) })
    }
}
