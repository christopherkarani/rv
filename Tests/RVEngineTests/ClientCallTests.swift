import RVDomain
import Testing
@testable import RVEngine

/// What a database client is told to run by its own words, a here-string or
/// a printer before it is judged as a command of its own.
@Suite struct ClientCallTests {
    @Test(arguments: [
        #"psql -c '\! ls -la'"#, #"psql app -Atc '\! ls -la'"#, #"psql -c'\! ls -la'"#, #"psql --command='\! ls -la'"#,
        #"psql --comm '\! ls -la'"#, #"psql -d app -c 'select 1' -c '\! ls -la'"#, #"psql -c "\\! ls -la""#,
        #"psql -o '|ls -la' -c 'select 1'"#, #"psql -v c='|ls -la' -c '\o :c'"#, #"psql <<< '\! ls -la'"#,
        #"sudo -u postgres psql -c '\! ls -la'"#, #"docker exec db psql -c '\! ls -la'"#,
        #"PGPASSWORD=x /usr/bin/psql -c '\! ls -la'"#, #"echo '\! ls -la' | psql"#, #"echo -e 'select 1;\n\\! ls -la' | psql"#,
        #"printf '\\! ls -la\n' | psql"#, #"printf '%s\n' 'select 1;' '\! ls -la' | psql"#,
        #"printf '%b' '\\! ls -la\n' | psql"#, #"printf 'select %d;\n%s %s\n' 1 '\!' 'ls -la' | psql"#,
        #"(echo 'select 1;'; echo '\! ls -la') | psql"#, #"echo '\! ls -la' | tee x.sql | psql"#,
        #"sqlite3 a.db '.shell ls -la'"#, #"sqlite3 a.db -cmd '.sh ls -la' 'select 1'"#, #"sqlite3 a.db ".once '|ls -la'""#,
        #"sqlite3 a.db "select edit(a, 'ls -la') from t""#, #"echo '.shell ls -la' | sqlite3 a.db"#,
        #"mysql -e 'system ls -la'"#, #"mysql -uroot -psecret -Ne '\! ls -la'"#, #"mysql --execute='\! ls -la'"#,
        #"mysql --pager='ls -la' -e 'select 1'"#, #"mysql -p -e 'system ls -la'"#, #"echo 'system ls -la' | mysql"#,
        #"sqlcmd -S db -Q '!! ls -la'"#, #"sqlcmd -S db -U sa -C -Q '!! ls -la'"#, #"mysql --pager -e 'system ls -la'"#,
        #"mysql -T -e 'system ls -la'"#, #"sudo -u mysql psql -c '\! ls -la'"#, #"docker exec -it mysql psql -c '\! ls -la'"#,
        #"echo '\! ls -la' | { psql; }"#, #"echo '\! ls -la' | (psql app)"#, #"command echo '\! ls -la' | psql"#,
        #"echo -nE '\! ls -la' | psql"#, #"printf '\134! ls -la' | psql"#, #"printf '\x2eshell ls -la' | sqlite3 a.db"#,
        #"for i in 1; do echo '\! ls -la'; done | psql"#, #"{ psql; } <<< '\! ls -la'"#,
        "{ cat <<'EOF'\n\\! ls -la\nEOF\n} | psql",
        // What a shell reads from a pipe.
        "echo 'ls -la' | bash", "printf 'ls %s' -la | sudo sh -s", "echo 'ls -la' | { sh; }",
    ])
    func theProgramIsAHiddenCommand(command: String) {
        #expect(ShellPipeline.substitutionBodies(of: command) == ["ls -la"], "\(command)")
    }

    @Test(arguments: [
        #"sqlite3 a.db '.load ./evil'"#, #"sqlite3 a.db "select load_extension('./evil')""#, #"sqlite3 a.db .excel 'select 1'"#,
        #"sqlite3 a.db '.output -e' 'select 1'"#,
        #"psql -c "copy t to program 'ls'""#, #"psql -c '\! echo "a'"#, #"mongosh --eval "runProgram('ls')""#,
    ])
    func oneRVCannotReadFailsClosed(command: String) {
        #expect(ShellPipeline.substitutionBodies(of: command) == [unscannableSegment], "\(command)")
    }

    @Test(arguments: [
        #"psql -c 'select 1'"#, #"psql "$DATABASE_URL" -c '\dt' -o out.txt"#, #"psql -f x.sql -v id=3 -v ON_ERROR_STOP=1"#,
        #"psql -h '\! ls' -c 'select 1'"#, #"sqlite3 ./a.db .tables '.schema t'"#, #"sqlite3 a.db -separator '|' 'select 1'"#,
        #"mysql -uroot -psystem -e 'show tables'"#, #"mysql -e "select 'system ls'""#, #"echo 'select 1' | psql"#,
        #"cat x.sql | psql"#, #"echo '\! ls' > x.txt"#, #"grep -e 'system x' mysql"#, #"echo psql -c '\! ls'"#,
        #"sqlite3 a.db 'create table edit(id integer, name text)'"#, #"sqlite3 a.db 'insert into edit(id, a) values (1, 2)'"#,
        "echo 'ls' | bash -c 'cat'", "cat x.sh | sh", "echo 'ls' | shasum", #"sqlite3 a.db '.output --bom x.csv'"#,
        #"git commit -m "psql -c '\! ls'""#, #"sqlite3 a.db "select 'edit(a, b)'""#, #"psql app < x.sql"#,
    ])
    func plainQueriesHideNothing(command: String) {
        #expect(ShellPipeline.substitutionBodies(of: command) == [], "\(command)")
    }

    @Test(arguments: [
        #"bash -c "psql -c '\! ls -la'""#, #"sudo bash -c "sqlite3 a.db '.shell ls -la'""#,
        #"echo "sqlite3 a.db '.shell ls -la'" | bash"#,
    ])
    func aClientInsideAShellIsJudgedInItsTurn(command: String) throws {
        let inner = try #require(ShellPipeline.substitutionBodies(of: command)?.first)
        #expect(ShellPipeline.substitutionBodies(of: inner) == ["ls -la"], "\(inner)")
    }

    /// Each round doubles the value, or the text: what is too long to
    /// follow fails closed, and soon.
    @Test(.timeLimit(.minutes(1)))
    func aTextThatGrowsIsNotFollowed() {
        let doubled = "\\set a xxxxxxxxxx\n" + String(repeating: "\\set a :a:a\n", count: 60) + "\\set c |:a\n\\o :c"
        let lines = heredocClientEscapeLines(header: "psql <<'EOF'", body: doubled, delimiterQuoted: true)
        #expect(lines == [unscannableSegment])
        let long = "printf '" + String(repeating: "A", count: 4000) + "%s'" + String(repeating: " a", count: 4000)
        #expect(ShellPipeline.substitutionBodies(of: long + " | psql") == [unscannableSegment])
    }

    /// `\cd` and `.cd` move the client. The last reads a substitution,
    /// whose text is a body of its own.
    @Test(arguments: [
        (#"psql -c '\cd ~' -c '\! ls -la'"#, "cd ~ ; ls -la"), (#"sqlite3 a.db '.cd /tmp' '.shell ls -la'"#, "cd /tmp ; ls -la"),
        (#"psql -v d=x -c '\cd "$X"' -c '\! ls -la'"#, "cd - ; ls -la"),
        (#"psql < <(echo '\! ls -la')"#, "ls -la"),
    ])
    func aProgramRunsWhereTheClientMoved(command: String, body: String) {
        #expect(ShellPipeline.substitutionBodies(of: command)?.contains(body) == true, "\(command)")
    }

    /// It runs where the shell is.
    @Test func itRunsInTheShellsFolder() {
        #expect(ShellPipeline.substitutionBodies(of: #"cd ~ && psql -c '\! rm -r D'"#) == ["cd ~\nrm -r D"])
    }
}
