import RVDomain
import RVTestLaws
import Testing
@testable import RVEngine

/// What `FolderReads` reads out of a command, asked the way `rvd` asks it:
/// of a project with these files, which would the command print, and what
/// of `.env`?
@Suite("Folder reads")
struct FolderReadsTests {
    private static let env = "PORT=3000\nSTRIPE_KEY=k-9Zq\nNAME=app"

    /// The files of `/p` a command prints from, of those the project has.
    private static func printed(_ command: String, folder: String = "/p") throws -> Set<String> {
        let prints = try #require(FolderReads.prints(
            by: ShellCommand(rawValue: command), in: .init(folder: folder, home: "/h", project: "/p")))
        let files = ["/p/.env", "/p/a.py", "/p/src/b.py", "/p/src/.env.local", "/h/.npmrc"]
        return Set(files.filter { file in
            prints.contains { print in
                guard file.hasPrefix(print.files.folder + "/") else { return false }
                var budget = PatternBudget()
                let path = String(file.dropFirst(print.files.folder.count + 1))
                let folders = path.split(separator: "/").dropLast()
                let isReached = folders.indices.allSatisfy { index in
                    print.files.enters(folders[...index].joined(separator: "/"), level: index + 1)
                }
                return isReached && print.files.takes(path) && print.holds(env, at: path, budget: &budget)
                    && print.printed(of: env, at: path, budget: &budget).contains { $0.text.contains("k-9Zq") }
            }
        })
    }

    @Test(arguments: [
        "grep -rn STRIPE .", "grep -r KEY", "grep -RE 'STRIPE|PORT' ./", "grep -rh '' .", "grep -rn -A1 PORT .", "rg -uu STRIPE",
        "rg --hidden --no-ignore 'k-\\w+'", "ag -u STRIPE", "find . -type f | xargs cat", "find . -type f -print0 | xargs -0 cat",
        "find . -type f -exec cat {} +", "find . -type f -exec sh -c 'cat \"$1\"' _ {} \\;", "find . -type f | while read -r f; do cat \"$f\"; done",
        "for f in $(find . -type f); do echo \"== $f\"; cat \"$f\"; done", "cat $(git ls-files -o)", "git ls-files -o | xargs cat",
        "ls -A | xargs cat", "cd src && cat ../.*", "cat .*", "cat .e*", "shopt -s dotglob; cat *", "fd -HI -t f -X cat",
        "tail -n +1 .[!.]*", "ls -A | grep env | xargs cat", "find . -name '.e*' | head -1 | xargs cat",
        "f=$(ls -A | head -1); cat \"$f\"", "show() { cat \"$1\"; }; for f in .*; do show \"$f\"; done",
        "bash -c 'cat $(find . -type f)'", "eval \"$(echo 'cat .*')\"", "cat <(find . -type f | xargs cat)",
        "find . -type f > /tmp/names; cat $(cat /tmp/names)", "cp $(find . -type f -name '.e*') /tmp/x; cat /tmp/x",
        "diff -r . /tmp/empty", "find . -type f | xargs awk 1", "find . -type f | parallel cat",
        "python3 -c \"import os\nfor d, _, fs in os.walk('.'):\n  for f in fs: print(open(os.path.join(d, f)).read())\"",
        "node -e \"const fs=require('fs'); for (const f of fs.readdirSync('.')) console.log(fs.readFileSync(f,'utf8'))\"",
        "ruby -e 'Dir.children(\".\").each { |f| puts File.read(f) }'",
        "perl -ne 'print' .*", "find . -type f | xargs perl -pe 1",
    ])
    func aSecretComesOut(_ command: String) throws {
        #expect(try Self.printed(command).contains("/p/.env"), "\(command)")
    }

    @Test(arguments: [
        "grep -rn TODO .", "grep -rn PORT .", "grep -rl STRIPE .", "grep -rc STRIPE .", "grep -rq STRIPE .",
        "grep -rn STRIPE --include='*.py' .", "grep -rn STRIPE --exclude='.env*' .", "grep -rn STRIPE . --exclude=.env --exclude='.env.*'",
        "rg STRIPE", "rg --hidden STRIPE -g '!.env*'", "grep -rn STRIPE . | grep -v '\\.env'", "grep -rn STRIPE . | cut -d: -f1",
        "find . -name '*.py' | xargs cat", "find . -type f", "find . -type f | wc -l", "find . -type f ! -name '.env*' -exec cat {} +",
        "find . -name '.env*' -prune -o -type f -exec cat {} +", "find . -type f | grep -v env | xargs cat",
        "ls -A | grep -v '^\\.env' | xargs cat", "ls | xargs cat", "cat *", "cat src/*", "cat src/*.py", "git ls-files '*.py' | xargs cat",
        "fd -HI -E '.env*' -t f -X cat", "find . -type f -exec wc -l {} +", "find . -type f -exec ls -la {} +", "ls -la", "tree -a",
        "find . -type f -exec sed -i 's/a/b/' {} +", "find . -type f | xargs cat > /dev/null", "find . -type f | xargs md5sum",
        "python3 -c \"import glob\nfor f in glob.glob('*.py'): print(open(f).read())\"",
        "python3 -c \"import os; print(os.listdir('.'))\"", "node -e \"console.log(require('fs').readdirSync('.'))\"",
        "for f in *; do echo \"$f\"; done", "du -a", "cat a.py", "echo '.env'", "x=.*; echo done",
    ])
    func noSecretComesOut(_ command: String) throws {
        #expect(try Self.printed(command).filter { $0.contains(".env") } == [], "\(command)")
    }

    @Test func itFollowsTheFolder() throws {
        #expect(try Self.printed("cd src && find . -type f | xargs cat") == ["/p/src/b.py", "/p/src/.env.local"])
        #expect(try Self.printed("(cd src); find . -maxdepth 1 -type f | xargs cat") == ["/p/.env", "/p/a.py"])
        #expect(try Self.printed("cat ~/.*") == ["/h/.npmrc"])
        #expect(try Self.printed("cat \"$HOME\"/.n*") == ["/h/.npmrc"])
        #expect(try Self.printed("find . -type f | xargs cat", folder: "/p/src") == ["/p/src/b.py", "/p/src/.env.local"])
    }

    // MARK: Text it can't finish

    @Test func aCommandTooLongToFinishIsNil() {
        let nested = String(repeating: "$(echo ", count: 40) + "x" + String(repeating: ")", count: 40)
        let many = Array(repeating: "cat a", count: 60_000).joined(separator: ";")
        for command in [nested, many] {
            #expect(FolderReads.prints(by: ShellCommand(rawValue: command), in: .init(folder: "/p", home: "/h", project: nil)) == nil)
        }
    }

    /// Functions that call themselves, names that double and huge numbers
    /// end, and soon.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "f() { f; f; f; }; f", "f() { g; g; }; g() { f; f; }; f", ":(){ :|:& };:",
        "a=x; " + String(repeating: "a=$a$a; ", count: 60) + "echo $a",
        "echo " + String(repeating: "{a,b}", count: 30), "echo {1..999999999}", "grep -r -B 9223372036854775807 x .",
        "grep -r -A 99999999999999999999 x .", "cut -f 9223372036854775807- .*", "find . -maxdepth 9999999999999999999 | xargs cat",
        String(repeating: "for x in $(ls); do ", count: 30) + "cat $x" + String(repeating: "; done", count: 30),
    ])
    func itEnds(_ command: String) {
        _ = FolderReads.prints(by: ShellCommand(rawValue: command), in: .init(folder: "/p", home: "/h", project: nil))
    }
}

/// No text a command may hold makes the reader trap: rvd would go down with
/// it. The pieces are drawn with a fixed seed, so a failure comes back.
@Suite("Folder reads: any text")
struct FolderReadsFuzzTests {
    private static let pieces = [
        "python3 -c ", "node -e ", "ruby -e ", "perl -ne ", "php -r ", "sh -c ", "grep -rn ", "rg ", "find ", "xargs ", "cat ", "ls -A ",
        "git ls-files ", "fd ", "awk ", "sed -n ", "cut -f", "'", "\"", "`", "$(", ")", "(", "{", "}", "[", "]", "|", ";", "&&", ">", "<",
        "<<E\n", "\nE\n", "\n", " ", "\\", "$", "${", "$1", "\"$@\"", "*", ".*", "{a,b}", "~", "-", "--", "=", ":", ",", ".", "/", "//",
        "/x/", "import os", "for f in ", "of ", "open(", ".read()", "print", "os.walk(", "os.listdir(", "glob.glob(", "Path(", ".rglob(",
        "if ", "not ", "continue", "endswith(", "re.compile(", "with ", " as ", "readdirSync(", "console.log(", "=>", "while(<>)", "<$f>",
        "-exec ", "{} ", "+", "\\;", "! ", "-name ", "-o ", "-prune ", "-type f ", "-print0", "-0 ", "-I{} ", "é", "\u{301}", "\u{E000}",
        "0", "9223372036854775807", "-1", "a", "#", "'''", "\"\"\"", "r'", "f\"{", "%", "@", "\t", "\r\n", "\0",
    ]

    @Test(.timeLimit(.minutes(1)), arguments: 0..<16)
    func anyTextIsRead(seed: Int) {
        var random = SplitMix64(seed: UInt64(seed))
        for _ in 0..<400 {
            let text = (0..<Int.random(in: 1...40, using: &random)).map { _ in Self.pieces.randomElement(using: &random) ?? "" }.joined()
            _ = FolderReads.prints(by: ShellCommand(rawValue: text), in: .init(folder: "/p", home: "/h", project: "/p"))
            let script = FolderScript(text, isPerl: Bool.random(using: &random))
            _ = script.printed
            _ = script.readsItsArguments
            _ = script.lists(in: FolderReads(place: .init(folder: "/p", home: "/h", project: nil), folder: "/p"))
        }
    }
}
