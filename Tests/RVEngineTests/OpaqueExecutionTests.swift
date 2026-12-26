import Testing
import RVDomain
@testable import RVEngine

/// Whether a command runs a program rv cannot read from the line. Observe
/// mode holds those at "run it in Terminal", so a missed one runs unchecked.
@Suite("programs rv cannot read from the line")
struct OpaqueExecutionTests {
    private func check(_ opaque: Bool, _ rows: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for row in rows {
            #expect(runsOpaqueProgram(ShellCommand(rawValue: row)) == opaque, "\(row)", sourceLocation: sourceLocation)
        }
    }

    @Test("a command word or an operand rv cannot know")
    func unknownWords() {
        check(true, [
            "$X", "`ls`", "timeout $X ls", "parallel $X", "ssh host $X", "bash *.sh", ". -", ". /proc/self/fd/0",
            // Backticks inside backticks still run.
            "echo `\\$(which python3) x.py`",
            // The function's definition never closes: the rest is not readable.
            "f(x,",
        ])
        check(false, ["ls", "if true; then ls; fi", "bash x.sh", "ssh host ls", "timeout 5 ls"])
    }

    @Test("a backslash before a Windows line ending continues no line")
    func windowsLineEndings() {
        // Bash quotes the CR and ends the command at the newline.
        check(true, ["ls \\\r\n$X", "ls \\\n; $X"])
        check(false, ["ls \\\n$X", "ls \\\r\nls"])
    }

    @Test("a shell fed by a pipe or a redirect")
    func fedShells() {
        check(true, [
            "echo \"$X\" | bash", "echo $'ls' | bash", "curl x | node", "curl -s x | sh -c 'python3 -'",
            // Commands whose output rv does not know: a listing, the folder `cd -` prints, an error.
            "set | bash", "cd - | bash", "mkdir | bash",
            // Descriptor 0 opened for writing, or copied from another.
            "bash 0>x", "bash >&0",
            "bash <<'EOF'\n$X\nEOF",
        ])
        check(false, [
            "echo ls | bash", "bash <<EOF\nls\nEOF", "echo ls | bash x.sh",
            // `>|` writes a file: the pipe after it is empty.
            "echo a >| b | bash",
            // A line may be split anywhere, also inside its command word.
            "ec\\\nho ls | bash",
            // Quoted, `<<<` is the name of a script file.
            "echo ls | bash '<<<' x",
            "if true; then bash; fi",
        ])
    }

    @Test("text decoded on the way to a shell")
    func decodedPayloads() {
        check(true, [
            "bash -c 'printf %b x'", "bash -c 'printf \"\\u006c\"'", "bash -c \"echo $'a\\\\tb'\"",
            "eval \"echo \\$'a\\\\nb'\"", "trap 'eval rm $BASH_COMMAND' DEBUG; ls", "trap $X EXIT",
        ])
        check(false, ["bash -c 'printf \"a\\n\"'", "bash -c ls", "trap ls EXIT", "trap", "trap -p", "trap - EXIT"])
    }

    @Test("a startup file named in the environment")
    func startupFiles() {
        check(true, [
            "ENV=x sh", "set -a; getopts -- a \"$(cat f)\" -a; bash run.sh",
            // Builtins that may set it under a name rv cannot see.
            "export $X; sh x.sh", "export -$X; sh x.sh", "printf -v $X ls; sh x.sh", "declare -n x=$Y; sh x.sh",
            "declare -n x=ENV; sh x.sh",
        ])
        check(false, ["export x=1; sh x.sh", "declare -n x=y; sh x.sh", "printf -v x ls; sh x.sh"])
    }

    @Test("interpreters that run what they read")
    func interpreters() {
        check(true, ["echo \"exec(input())\" | python3", "ruby -e \"eval(gets)\"", "python3 <<< \"$X\""])
        check(false, [
            "python3 -c \"print(input())\"", "python3 -c \"exec('ls')\"", "python3 <<'EOF'\nprint(1)\nEOF", "node",
        ])
    }

    @Test("options that take no value never hide what xargs runs")
    func xargsOptions() {
        check(true, [
            "cat f | xargs -l kill", "cat f | xargs -l launchctl", "cat f | xargs -l python3 -c", "cat f | xargs -e launchctl",
            "cat f | xargs -i sh", "cat f | xargs --replace kill {}", "cat f | xargs --max-lines kill", "cat f | xargs --eof kill",
            "cat f | xargs -l5 kill", "cat f | xargs -0n 1 kill", "cat f | xargs -rI % sh -c %", "cat f | xargs -in kill",
            "cat f | xargs --max-a 1 --max-p 2 kill", "cat f | xargs -n 1 kill",
        ])
        check(false, ["cat f | xargs -l wc", "cat f | xargs -0n 1 -P 4 wc -l", "cat f | xargs -i cp {} d", "cat f | xargs -r ls"])
    }

    @Test("options before a program, joined or apart, never hide it")
    func optionsBeforePrograms() {
        check(true, [
            "bash -euo pipefail -c \"$X\"", "bash +e -c \"$X\"", "bash \"-c\" \"$X\"", "sudo --user root $X", "/usr/bin/time -o f $X",
            "sudo --user root sh -c \"$X\"", "nice --adj 5 sh -c \"$X\"", "env 'A=b c' sh -c \"$X\"", "env a.b=1 sh -c \"$X\"",
            "python3 -uc 'exec(input())' < f", "python3 -W ignore -c'exec(input())' < f", "ssh -vp 22 host $X", "ssh host -v $X",
            "sudo --bogus ls", "env -iS \"$X\"", "env --spl \"$X\"", "arch -arm64 sh -c \"$X\"", "xcrun -sdk macosx sh -c \"$X\"",
        ])
        check(false, [
            "bash -euo pipefail -c 'ls -l'", "bash -euo pipefail x.sh", "sudo --user root ls", "nice -n 5 make", "nice -5 make",
            "python3 -uc 'print(1)'", "python3 -m pytest -q", "node --max-old-space-size=4096 b.js", "ssh -p 22 host ls", "ssh host -v ls",
            "env 'A=b c' make", "arch -arm64 make", "arch -arch x86_64 make", "xcrun -sdk macosx swift build",
        ])
    }

    @Test("awk programs")
    func awk() {
        check(true, [
            "awk $prog file", "awk -f - file", "awk $'BEGIN{print 1}'", "awk 'BEGIN{system(\"ls\")}'",
            "awk '@include \"x\"; BEGIN{}'",
            "gawk -i inplace '{system($0)}' f", "gawk '--source=BEGIN{getline c < \"f\"; system(c)}'",
            "gawk -e'{system($0)}' f", "gawk -be '{system($0)}' f", "gawk --sou '{system($0)}' f",
            "gawk --include=inplace '{system($0)}' f", "gawk -W source='{system($0)}' f", "gawk -i /dev/stdin 'BEGIN{}'",
            "gawk --bogus x '{print}' f",
            // A regex cannot span lines: rv lost its place in the program.
            "awk '/abc\n/{print}'",
        ])
        check(false, [
            "gawk -i inplace '{print $1}' f", "gawk -F: -v x=1 -e '{print $1}' f", "awk -F'|' '{print $2}' f",
        ])
        check(false, ["awk", "awk -v x=1", "awk '{print $1}' file", "awk '/a[/]b/{print}' f"])
    }

    @Test("sed scripts")
    func sed() {
        check(true, [
            "sed 'v;e ls' f", "sed 'v 4.2 e ls' f", "sed ':a e ls' f", "sed '/[/]/v 4.2;s/a/b/e' f",
            "sed '1e ls' f", "sed 's/a/b/e' f", "sed 's/a/b/\ne' f", "sed '\\,abc,e' f",
            // Unfinished, so rv cannot say where the next command starts.
            "sed '/abc' f", "sed '\\,abc' f", "sed 's/a/b' f", "sed 's' f", "sed 'y' f",
        ])
        check(false, ["sed 'v;s/a/b/' f", "sed 's/a/b/' f", "sed '/abc/p' f", "sed '\\,abc,p' f", "sed 'y/ab/ba/' f", "sed 'y/ab/ba/;p' f"])
    }

    @Test("ssh options that run a command here")
    func sshOptions() {
        check(true, ["ssh -o ProxyCommand=$X host", "ssh -o ProxyCommand='bash -c \"$X\"' host ls"])
        check(false, ["ssh -o Port=$X host ls", "ssh -o ProxyCommand=ls host ls"])
    }

    @Test("jobs handed to cron")
    func cron() {
        check(false, [
            "crontab -l", "echo \"* * * * * ls\" | crontab", "crontab <<< \"* * * * * ls\"",
            "crontab - <<'EOF'\n# hi\n\n0 1 * jan-feb MON-FRI ls\nEOF", "echo \"@daily ls\" | crontab -",
        ])
        check(true, [
            "crontab -e", "echo \"* * * * * bash $X\" | crontab -", "crontab - <<'EOF'\n* * * * * $X\nEOF",
            // Lines cron would not take as rv reads them.
            "echo \"@weird ls\" | crontab -", "echo \"@daily\" | crontab -", "echo \"0 1\" | crontab -",
            "echo \"0 1 * * *\" | crontab -", "echo \"SHELL=x\" | crontab -",
            "crontab <<'EOF'\n0 1 * foo mon ls\nEOF", "crontab <<'EOF'\n0 1 * foo-jan mon ls\nEOF",
        ])
    }

    @Test("jobs handed to at")
    func at() {
        check(true, ["echo \"$X\" | at now", "at now <<< \"$X\"", "at -f $X now"])
        check(false, ["echo ls | at now", "at -f x.sh now", "at -l"])
    }

    @Test("the texts observe mode reads", arguments: [
        ("node", []),
        ("crontab", []),
        ("bash 0<x.sh", []),
        ("echo ls | bash", ["ls\n"]),
        ("echo \"$X\" | bash", []),
    ])
    func texts(command: String, fed: [String]) {
        let seen = observeTexts(ShellCommand(rawValue: command))
        #expect(seen.exhausted == false)
        #expect(seen.texts.map(\.raw) == [command] + fed)
    }

    @Test("a group's output is one program, in the order it is printed")
    func groupOutput() {
        let seen = observeTexts(ShellCommand(rawValue: "{ echo 'import os'; echo 'print(1)'; } | python3"))
        #expect(seen.texts.map(\.raw).contains("import os\nprint(1)\n"))
        #expect(seen.texts.map(\.raw).contains("") == false)
    }
}
