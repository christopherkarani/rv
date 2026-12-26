import Testing
@testable import RVEngine

/// A database client's heredoc body is data, except the client's own
/// shell escapes: each comes back as a command line of its own.
@Suite struct HeredocClientEscapeTests {
    private func clientLines(_ header: String, _ body: String) -> [String]? {
        heredocClientEscapeLines(header: header, body: body, delimiterQuoted: header.contains("'"))
    }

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
        // The client's name glued to an operator, or continued onto the line.
        ("mysql<<EOF", "system ls", ["ls"]),
        ("cat <<EOF|mysql", "system ls", ["ls"]),
        ("ls\n/usr/bin/mysql -u root \\\n  <<EOF", "system ls", ["ls"]),
        // psql: backticks, pipes after options or in quotes, quoting rules.
        ("psql <<'EOF'", "\\set k `cat f`\n\\echo '`no`' \"`no`\" x`id`y", ["cat f", "id"]),
        ("psql <<'EOF'", "SELECT 1 \\g (format=csv fieldsep='|') |sh x.sh", ["sh x.sh"]),
        ("psql <<'EOF'", "\\o '|sh x.sh'", ["sh x.sh"]),
        ("psql <<'EOF'", "SELECT 'a\nb'; \\! ls", ["ls"]),
        ("psql <<'EOF'", "/* a /* don't */ it's */ \\! ls", ["ls"]),
        ("psql <<'EOF'", "SELECT $t$ don't $t$, E'a\\'b'; \\! ls", ["ls"]),
        ("psql <<'EOF'", "\\echo it's\n\\! ls", ["ls"]),
        ("mysql <<'EOF'", "SELECT `it's` # don't\n, 1 -- don't\n; \\! ls", ["ls"]),
        ("mysql <<'EOF'", "SELECT 1;\r\nsystem ls\r\n", ["ls"]),
        // sqlite: short names, options first, arguments quoted again.
        ("sqlite3 a.db <<EOF", ".sh ls\n.sy id\n.o |cat -n", ["ls", "id", "cat -n"]),
        ("sqlite3 a.db <<EOF", ".import --csv --colsep '|' \"|ls -la\" t", ["ls -la"]),
        ("sqlite3 a.db <<EOF", ".shell echo 'a;id' 'b c'", ["echo a;id \"b c\""]),
        // psql puts a variable's value where `:name` stands.
        ("psql <<'EOF'", "\\set c '|sh x.sh'\n\\o :c", ["sh x.sh"]),
        ("psql <<'EOF'", "\\set c '|sh x.sh'\nSELECT 1 \\g :c", ["sh x.sh"]),
        ("psql <<'EOF'", "\\set d 'x.sh'\n\\set c '|sh ' :d\n\\w :c", ["sh x.sh"]),
        ("psql <<'EOF'", "\\set c '\\\\! ls'\n:c", ["ls"]),
        ("psql -v 'c=|ls' <<'EOF'", "\\o :c", ["ls"]),
        ("psql --set='c=|ls' <<'EOF'", "\\o :c", ["ls"]),
        ("psql <<'EOF'", "\\setenv PSQL_EDITOR 'sh x.sh'\n\\e", ["sh x.sh"]),
        // sqlite's `edit()` starts its second argument.
        ("sqlite3 a.db <<'EOF'", "UPDATE t SET a = edit(a, 'sh x.sh');", ["sh x.sh"]),
        ("sqlite3 a.db <<'EOF'", "SELECT \"EDIT\" /* ( */ (f(a, 'b'),\n 'echo ''a''');", ["echo 'a'"]),
        // An unquoted body as bash hands it over.
        ("psql <<EOF", "\\\\! ls", ["ls"]),
        ("mysql <<EOF", "system ls \\\n-la", ["ls -la"]),
        ("mysql <<EOF", "SELECT $(echo \"don't\"); \\! ls $(pwd)", ["ls $(pwd)"]),
    ])
    func escapesBecomeCommands(header: String, body: String, commands: [String]) {
        #expect(clientLines(header, body) == commands)
    }

    @Test(arguments: [
        ("mysql <<EOF", "SELECT 'system rm' FROM t;\nUPDATE t SET a = 'x';"),
        ("psql <<EOF", "\\dt\n\\set x 1\n\\o out.txt\nSELECT '\\! rm';"),
        ("sqlite3 a.db <<EOF", ".headers on\n.mode csv\n.output out.csv\nSELECT 1;"),
        ("sqlcmd <<EOF", "SELECT 1\nGO"),
        ("psql <<EOF", "\\echo `date`"),
        ("psql <<'EOF'", "SELECT 'program', 'copy';\nCOPY t TO STDOUT;\n\\g (format=csv) out.csv"),
        ("sqlite3 a.db <<EOF", ".import --csv --colsep \"|\" in.csv t\n.schema\n.separator |\n.log off"),
        ("psql <<'EOF'", "\\set f out.txt\n\\o :f\nSELECT a::text, :'id' FROM t;\n\\o"),
        ("psql <<'EOF'", "\\set c '|ls'\n\\o :'c'\n\\o x:c\n\\unset c\n\\o :c"),
        ("psql <<'EOF'", "\\setenv PGAPPNAME 'rm'\n\\prompt 'id' id\nSELECT :id;"),
        ("sqlite3 a.db <<'EOF'", "SELECT edit(a), 'edit(a, ''rm'')' FROM edits; -- edit(a, 'rm')\nSELECT edit FROM t;"),
        ("sqlite3 a.db <<'EOF'", ".w\n.width 1 2\nSELECT 1;"),
        ("mongosh <<'EOF'", "async function run() { print(1) }\nrun()"),
        ("mongosh <<'EOF'", "db.a.find();\nconst run = async () => { print(1) };\nawait run()"),
    ])
    func plainScriptsHaveNoCommands(header: String, body: String) {
        #expect(clientLines(header, body) == [])
    }

    @Test(arguments: [
        ("sqlite3 a.db <<EOF", ".load ./evil"),
        ("sqlite3 a.db <<EOF", ".once -x"),
        ("psql <<EOF", "COPY t TO PROGRAM 'rm -rf ~';"),
        ("psql <<'EOF'", "COPY t\nTO -- x\nPROGRAM'rm -rf ~';"),
        ("psql <<'EOF'", "\\echo `:cmd`"),
        ("psql <<'EOF'", "\\echo `ls"),
        ("psql <<'EOF'", "\\o '|r\\155 x'"),
        ("sqlite3 a.db <<EOF", ".lo ./evil"),
        ("sqlite3 a.db <<'EOF'", ".read \"|r\\155 x\""),
        ("sqlite3 a.db <<'EOF'", ".excel\nSELECT 1;"),
        ("sqlite3 a.db <<'EOF'", ".www\nSELECT 1;"),
        ("sqlite3 a.db <<'EOF'", "SELECT edit(a, 'rm'||' x');"),
        ("sqlite3 a.db <<'EOF'", "SELECT load_extension('./evil');"),
        ("psql <<'EOF'", "SELECT 'x' AS c \\gset\n\\o :c"),
        ("psql <<'EOF'", "\\prompt c\n\\o :c"),
        ("psql <<'EOF'", "\\getenv c C\n\\o :c"),
        ("psql <<'EOF'", "\\set c '|r\\155 x'\n\\o :c"),
        ("psql -v \"c=$C\" <<'EOF'", "\\o :c"),
        ("mongosh <<'EOF'", "run('rm')\nfunction run() {}"),
        ("mongosh <<'EOF'", "if (x) {\n  function run() {}\n}\nrun('rm')"),
        ("mongosh <<'EOF'", "/*\nfunction run() {}\n*/\nrun('rm')"),
        ("mongosh <<'EOF'", "const run = runProgram\nrun('rm')"),
        ("mongosh <<EOF", "runProgram('rm', '-rf', '/')"),
        ("mongosh <<EOF", "require('child_process').execSync('id')"),
    ])
    func unreadableEscapesFailClosed(header: String, body: String) {
        #expect(clientLines(header, body) == [unscannableSegment])
    }

    /// Left open, each of these would take the next shell line into itself.
    @Test(arguments: [
        "echo don't", "echo \"a", "echo a \\", "echo $(ls", "(ls", "echo `ls", "ls &&", "ls |", "cat <<X", "if true; then",
        "ls # don't",
    ])
    func anEscapeThatDoesNotEndIsUnreadable(command: String) {
        #expect(clientLines("psql <<'EOF'", "\\! " + command) == [unscannableSegment])
        let view = maskNonExecutingHeredocBodies("psql <<'EOF'\n\\! \(command)\nEOF\nrm -rf ~")
        #expect(splitSegments(view).last == "rm -rf ~")
    }

    /// The launch view keeps the command after the heredoc in sight, for an
    /// escape that cannot be read and one that starts a shell.
    @Test(arguments: ["\\! echo don't", "\\! bash -c 'cat' # don't", "\\! bash"])
    func theLaunchViewKeepsWhatFollows(script: String) {
        let view = selfProtectionLaunchView("psql <<'EOF'\n\(script)\nEOF\nrv uninstall")
        #expect(launchedCommandHeads(view).contains { $0.guardArgv == ["rv", "uninstall"] })
    }

    @Test func manyBackslashCommandsOnOneLineStayBounded() {
        let body = String(repeating: "\\a", count: 30_000) + "\n\\! ls"
        #expect(clientLines("psql <<'EOF'", body) == ["ls"])
    }

    @Test func otherProgramsAreNotClients() {
        #expect(clientLines("cat > notes.md <<EOF", "system rm -rf ~") == nil)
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
