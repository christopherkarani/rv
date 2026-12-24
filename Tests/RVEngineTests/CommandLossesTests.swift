import Testing
import RVDomain
@testable import RVEngine

/// The files rv copies before a command runs, read from its text.
@Suite("What a command deletes and writes over")
struct CommandLossesTests {
    /// `rm a b`, `> f`, `cp x f`: the paths, seen from `/repo` with home `/home/me`.
    private func read(_ command: String) throws -> CommandLosses {
        CommandLosses.of(
            ShellCommand(rawValue: command), workingDirectory: try #require(WorkingDirectory(validating: "/repo")),
            home: HomePath(validating: "/home/me"))
    }

    @Test(arguments: [
        ("rm notes.txt", ["/repo/notes.txt"]),
        ("rm -r src", ["/repo/src"]),
        ("rm -f a.txt b/c.txt", ["/repo/a.txt", "/repo/b/c.txt"]),
        ("rm *.txt", ["/repo/*.txt"]),
        ("unlink notes.txt", ["/repo/notes.txt"]),
        ("cd sub && rm x.txt", ["/repo/sub/x.txt"]),
        ("cd /tmp/a; cd b && rm -r c", ["/tmp/a/b/c"]),
        ("ls && rm -rf src; echo done", ["/repo/src"]),
        ("bash -c 'rm -r src && echo ok'", ["/repo/src"]),
        ("sudo rm ~/notes.txt", ["/home/me/notes.txt"]),
        ("rsync -a --delete empty/ src/", ["/repo/src"]),
        ("tar --remove-files -cf a.tar src docs", ["/repo/src", "/repo/docs"]),
        ("tar cf a.tar --remove-files --add-file=src", ["/repo/src"]),
        ("tar cf a.tar src -C sub x -C deep y --remove-f", ["/repo/src", "/repo/sub/x", "/repo/sub/deep/y"]),
        ("rm \"my notes.txt\"", ["/repo/my notes.txt"]),
        ("rm my\\ notes.txt", ["/repo/my notes.txt"]),
        ("rm -f src/{main,util}.py", ["/repo/src/main.py", "/repo/src/util.py"]),
        ("git rm -rf src notes.txt", ["/repo/src", "/repo/notes.txt"]),
        ("git worktree remove --force wt", ["/repo/wt"]), ("git worktree remove -f wt", ["/repo/wt"]),
        ("git -C sub rm x.txt 2>/dev/null", ["/repo/sub/x.txt"]),
        ("npx rimraf dist old", ["/repo/dist", "/repo/old"]),
        ("npx -y rimraf@5 --glob dist", ["/repo/dist"]),
        ("cd web && ./node_modules/.bin/rimraf dist", ["/repo/web/dist"]),
        ("eval 'rm notes.txt'", ["/repo/notes.txt"]),
        ("cd sub && eval \"rm x.txt && ls\"", ["/repo/sub/x.txt"]),
        ("`rm notes.txt`", ["/repo/notes.txt"]),
        ("find src -name '*.pyc' -delete", ["/repo/src/**/*.pyc"]),
        ("find . -type f -name '*.log' -mtime +3 -exec rm -f {} +", ["/repo/**/*.log"]),
        ("sudo find . docs -name x.log -delete", ["/repo/**/x.log", "/repo/docs/**/x.log"]),
        ("find build -type d -delete", ["/repo/build"]),
        ("find . -name a.txt -o -name b.txt -delete", ["/repo"]),
        ("find src -name '*.tmp' -exec rm {} \\; -exec echo {} \\;", ["/repo/src/**/*.tmp"]),
    ])
    func deletes(command: String, paths: [String]) throws {
        #expect(try read(command).deleted.map(\.canonical) == paths, "\(command)")
    }

    @Test(arguments: [
        ("echo x > notes.txt", ["/repo/notes.txt"]),
        ("echo x >notes.txt 2>err.log", ["/repo/notes.txt", "/repo/err.log"]),
        ("cat /dev/null >| src/main.py", ["/repo/src/main.py"]),
        ("cat > f.txt <<'EOF'\nrm other.txt\nEOF", ["/repo/f.txt"]),
        ("cp new.txt notes.txt", ["/repo/notes.txt"]),
        ("mv new.txt notes.txt", ["/repo/notes.txt"]),
        ("mv new.txt notes.txt > log 2>&1", ["/repo/log", "/repo/notes.txt"]),
        ("install new.txt notes.txt", ["/repo/notes.txt"]),
        ("ln -sf /dev/null notes.txt", ["/repo/notes.txt"]),
        ("shuf -o notes.txt a.txt", ["/repo/notes.txt"]),
        ("dd if=/dev/zero of=notes.txt count=1", ["/repo/notes.txt"]),
        ("cd src && apply_patch <<'X'\n*** Update File: a.py\n*** Move to: b.py\n*** Delete File: ~/c.txt\nX",
            ["/repo/src/a.py", "/repo/src/b.py", "/home/me/c.txt"]),
        ("truncate -s 0 notes.txt", ["/repo/notes.txt"]),
        ("truncate --size=0 ./src/main.py", ["/repo/src/main.py"]),
        ("shred notes.txt", ["/repo/notes.txt"]), ("gshred -zu -n 1 notes.txt", ["/repo/notes.txt"]),
        ("sed -i d notes.txt", ["/repo/notes.txt"]),
        ("perl -i -pe 's/.*//' src/main.py", ["/repo/src/main.py"]),
        ("tee notes.txt < new.txt", ["/repo/notes.txt"]),
        ("python3 -c \"open('notes.txt','w').close()\"", ["/repo/notes.txt"]),
        ("awk 'BEGIN{printf \"\" > \"../Documents/tax.pdf\"}'", ["/Documents/tax.pdf"]),
        ("awk '{ print $1, \"a > b\" > \"out.txt\"; print > \"b.txt\" }' in.txt", ["/repo/out.txt", "/repo/b.txt"]),
        ("cd sub && sed -i s/a/b/ x.txt", ["/repo/sub/x.txt"]),
        ("git mv -f new.txt notes.txt", ["/repo/notes.txt"]),
        ("curl -sSo data.json https://example.com/x", ["/repo/data.json"]),
        ("find src -name '*.py' -exec sed -i s/a/b/ {} +", ["/repo/src/**/*.py"]),
        ("sort -u notes.txt -o notes.txt", ["/repo/notes.txt"]),
        ("sort -k 2 --output=out.txt in.txt", ["/repo/out.txt"]),
        ("sort x.txt | sponge notes.txt", ["/repo/notes.txt"]),
        ("patch -R notes.txt < a.diff", ["/repo/notes.txt"]),
        ("patch -d sub -o out.txt x.txt a.diff", ["/repo/sub/out.txt"]),
        ("sqlite3 app.db 'DROP TABLE users'", ["/repo/app.db", "/repo/app.db-wal"]),
    ])
    func writesOver(command: String, paths: [String]) throws {
        #expect(try read(command).landings.map(\.target.canonical) == paths, "\(command)")
    }

    @Test("what holds its content is no loss", arguments: [
        "ls -la", "git status", "cat notes.txt", "echo x >> notes.txt", "echo x >>notes.txt 2>>err.log", "echo x | tee -a notes.txt",
        "tee --append notes.txt < x", "touch notes.txt", "mkdir -p src", "chmod +x run.sh", "swift build 2>&1 | tail -5",
        "grep -r foo src", "echo 'rm notes.txt'", "git commit -m 'rm notes.txt > x'",
        "awk '{ print >> \"log.txt\" }' in.txt", "awk '{ print > \"/dev/stderr\" }' in.txt", "awk '{ print ($1 > \"b\") }' in.txt",
        "npm install rimraf", "git rm --cached notes.txt", "git rm -n notes.txt", "git add notes.txt", "git mv --dry-run a b", "git worktree remove wt", "git worktree add -f wt",
        "find . -name '*.md' -exec grep -l foo {} +", "ls | xargs -n1 basename", "ls | xargs mkdir -p", "rsync -a src/ host:/backup",
        "$TOOL notes.txt", "install -d build/out", "tar -tf y.tar", "echo '`rm notes.txt`'",
        "curl -sSL https://example.com/i.sh | sh", "wget https://example.com/a.tgz", "find . -empty -delete",
        "rm -rf \"${TMPDIR:-/tmp}/x\" $TMPDIR/y", "sort -k 2 -t o notes.txt", "sort x | sponge -a notes.txt",
        "patch --dry-run -p1 < a.diff", "git apply --check a.diff", "sqlite3 app.db 'select * from users'", "sqlite3 app.db .dump",
    ])
    func nothing(command: String) throws {
        #expect(try read(command).changesNoFile, "\(command)")
    }

    @Test("a file rv can't place may be any file in the project", arguments: [
        "apply_patch < x.patch", "cat x.patch | apply_patch",
        "rm \"$X\"", "echo x > \"$OUT\"", "cd \"$D\" && rm notes.txt", "mv a.txt \"$DEST\"", "sed -i d $(grep -rl a src)",
        "ls *.log | xargs rm", "find . | xargs -0 sed -i d", "parallel 'rm {}' ::: a b", "while read f; do rm \"$f\"; done < list",
        "git ls-files -d | xargs git rm", "eval \"rm $X\"", "awk '{ print > $1 \".txt\" }' in.txt",
        "awk '{ print > \"out\" NR }' in.txt", "git apply a.diff", "git apply -R --3way a.diff",
    ])
    func unplaced(command: String) throws {
        let losses = try read(command)
        #expect(losses.unplaced && losses.deleted.isEmpty && losses.landings.isEmpty, "\(command)")
    }

    @Test("what a heredoc writes is no command")
    func heredocData() throws {
        let losses = try read("cat > f.txt <<'EOF'\nrm other.txt\n$(rm more.txt)\nEOF")
        #expect(losses.deleted.isEmpty && losses.unplaced == false)
        #expect(losses.landings.map(\.target.canonical) == ["/repo/f.txt"])
    }

    @Test("a folder takes each source under its own name", arguments: [
        ("cp a.txt b.txt docs", ["/repo/a.txt", "/repo/b.txt"]),
        ("cp -t docs a.txt b.txt", ["/repo/a.txt", "/repo/b.txt"]),
        ("cp -r src/ docs", ["/repo/src/"]),
        ("cp -r src/. docs", ["/repo/src/"]),
        ("cp -rT src docs", ["/repo/src/"]),
        ("cp a.txt docs < /dev/null", ["/repo/a.txt"]),
        ("env -C /repo cp a.txt docs", ["/repo/a.txt"]),
        ("mv a.txt b.txt docs", ["/repo/a.txt", "/repo/b.txt"]),
        ("install a.txt docs", ["/repo/a.txt"]),
        ("ln -sf ../a.txt docs", ["/a.txt"]),
        ("rsync -a src/ docs", ["/repo/src/"]),
        ("ditto src docs", ["/repo/src/"]),
        ("find src -name '*.md' -exec mv {} docs \\;", ["/repo/src/**/*.md"]),
    ])
    func sources(command: String, sources: [String]) throws {
        let landing = try #require(try read(command).landings.first, "\(command)")
        #expect(landing.target.canonical == "/repo/docs", "\(command)")
        #expect(landing.sources == sources || landing.sources.dropLast() == sources[...], "\(command)")
    }

    @Test("a download into a folder is named after its address")
    func download() throws {
        let landing = try #require(try read("curl -LO https://example.com/dist/a.tgz?x=1").landings.first)
        #expect(landing.target.canonical == "/repo")
        #expect(landing.sources.map { $0.split(separator: "/").last } == ["a.tgz"])
    }

    @Test("with no source named, any file in the folder may be written over", arguments: [
        ("tar -xf y.tar", "/repo"), ("tar -xzf y.tgz -C out", "/repo/out"), ("unzip -o -q x.zip -d out", "/repo/out"),
        ("cd sub && tar xf y.tar", "/repo/sub"), ("find src -type f -exec sed -i d {} +", "/repo/src"),
        ("rsync -a host:/x/ src", "/repo/src"), ("cp \"$X\" src/", "/repo/src"), ("patch -p1 < a.diff", "/repo"),
        ("cd sub && patch -p0 -i ../a.diff", "/repo/sub"), ("patch -p1 -i a.diff -d sub", "/repo/sub"),
        ("7z x -y a.7z -oout", "/repo/out"), ("cd sub && cpio -idm < a.cpio", "/repo/sub"), ("scp -r host:x sub", "/repo/sub"),
        ("cp --parents a/b.txt sub", "/repo/sub"), ("rsync -aR a/b.txt sub", "/repo/sub"), ("curl -OJ https://x.example/a", "/repo"),
    ])
    func anyFile(command: String, folder: String) throws {
        let losses = try read(command)
        #expect(losses.landings.map(\.target.canonical) == [folder], "\(command)")
        #expect(losses.landings.allSatisfy(\.sources.isEmpty) && losses.unplaced == false, "\(command)")
    }

    @Test("git's work is thrown away in the folder it runs in", arguments: [
        ("git reset --hard", "/repo"), ("git reset --hard && ls", "/repo"), ("cd sub; git checkout -- .", "/repo/sub"),
        ("git -C ../other clean -fd > log", "/other"), ("git checkout-index -f -a", "/repo"), ("git read-tree -u --reset HEAD", "/repo"),
        ("git merge --abort", "/repo"), ("git rebase --skip", "/repo"), ("cd \"$D\" && git reset --hard", nil),
        ("git checkout -f \"$B\"", "/repo"), ("env -C sub git checkout -- .", "/repo/sub"),
    ])
    func git(command: String, folder: String?) throws {
        #expect(try read(command).gitRuns.map(\.folder) == [folder], "\(command)")
    }

    @Test("another repository's git is left out", arguments: ["git --git-dir=/x/.git reset --hard", "git merge main"])
    func gitElsewhere(command: String) throws {
        #expect(try read(command).gitRuns.isEmpty, "\(command)")
    }

    @Test("a secret file is named as one")
    func secret() throws {
        #expect(try read("rm .env").deleted.first?.protectedMatch != nil)
    }

    @Test("each eval inside another is read once, and its delete still found")
    func nestedEvals() throws {
        var command = "rm a.txt"
        for _ in 0..<12 { command = "eval $(\(command))" }
        let segments = segmentsRun(by: ShellCommand(rawValue: command), in: .empty)
        // Read twice per level, these are many thousands.
        #expect(segments.count < 1_000, "\(segments.count)")
        #expect(segments.contains { $0.words == ["rm", "a.txt"] })
    }
}
