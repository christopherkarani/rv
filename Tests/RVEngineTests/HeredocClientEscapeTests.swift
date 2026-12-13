import Testing
@testable import RVEngine

/// A database client's heredoc body is data, except the client's own
/// shell escapes: each comes back as a command line of its own.
@Suite struct HeredocClientEscapeTests {
    @Test(arguments: [
        ("mysql <<EOF", "system rm -rf ~", ["rm -rf ~"]),
        ("mysql <<EOF", "SELECT 1; \\! ls -la", ["ls -la"]),
        ("mysql <<EOF", "pager less -S", ["less -S"]),
        ("psql <<EOF", "\\! rm -rf ~", ["rm -rf ~"]),
        ("psql <<EOF", "SELECT 1 \\g | sh x.sh", ["sh x.sh"]),
        ("psql <<EOF", "\\o |cat > f", ["cat > f"]),
        ("sqlite3 a.db <<EOF", ".shell rm -rf ~", ["rm -rf ~"]),
        ("sqlite3 a.db <<EOF", ".once '|tee out'", ["tee out"]),
        ("sqlcmd <<EOF", ":!! dir", ["dir"]),
    ])
    func escapesBecomeCommands(header: String, body: String, commands: [String]) {
        #expect(heredocClientEscapeLines(header: header, body: body) == commands)
    }

    @Test(arguments: [
        ("mysql <<EOF", "SELECT 'system rm' FROM t;\nUPDATE t SET a = 'x';"),
        ("psql <<EOF", "\\dt\n\\set x 1\n\\o out.txt\nSELECT '\\! rm';"),
        ("sqlite3 a.db <<EOF", ".headers on\n.mode csv\n.output out.csv\nSELECT 1;"),
        ("sqlcmd <<EOF", "SELECT 1\nGO"),
    ])
    func plainScriptsHaveNoCommands(header: String, body: String) {
        #expect(heredocClientEscapeLines(header: header, body: body) == [])
    }

    @Test(arguments: [
        ("sqlite3 a.db <<EOF", ".load ./evil"),
        ("sqlite3 a.db <<EOF", ".once -x"),
        ("psql <<EOF", "COPY t TO PROGRAM 'rm -rf ~';"),
        ("mongosh <<EOF", "runProgram('rm', '-rf', '/')"),
        ("mongosh <<EOF", "require('child_process').execSync('id')"),
    ])
    func unreadableEscapesFailClosed(header: String, body: String) {
        #expect(heredocClientEscapeLines(header: header, body: body) == [unscannableSegment])
    }

    @Test func otherProgramsAreNotClients() {
        #expect(heredocClientEscapeLines(header: "cat > notes.md <<EOF", body: "system rm -rf ~") == nil)
    }

    @Test func theMaskedViewKeepsTheEscapeAsALine() {
        let view = maskNonExecutingHeredocBodies("mysql <<EOF\nSELECT 1;\nsystem rm -rf ~\nEOF")
        #expect(view.contains("SELECT") == false)
        #expect(view.split(separator: "\n").contains("rm -rf ~"))
    }

    @Test func anUnplacedBodyStillAddsTheEscape() {
        let view = maskNonExecutingHeredocBodies("mysql <<EOF\nsystem rm -rf ~")
        #expect(view.split(separator: "\n").last == "rm -rf ~")
    }
}
