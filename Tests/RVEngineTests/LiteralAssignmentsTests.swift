import Testing
import RVDomain
@testable import RVEngine

/// `resolvingLiteralAssignments`: a variable the same command set to a
/// literal reads as that literal; anything rv cannot be sure of stays as
/// written.
@Suite("Literal assignments")
struct LiteralAssignmentsTests {
    private func resolved(_ raw: String, home: String? = "/home/u") -> String {
        resolvingLiteralAssignments(ShellCommand(rawValue: raw), home: home).rawValue
    }

    @Test(
        "resolves",
        arguments: [
            ("OUT=/tmp/run1 && mkdir -p $OUT && swift test > $OUT/t.log 2>&1",
             "OUT=/tmp/run1 && mkdir -p /tmp/run1 && swift test > /tmp/run1/t.log 2>&1"),
            ("W=/usr/bin/true; $W --help", "W=/usr/bin/true; /usr/bin/true --help"),
            ("C=~/.local/x/cli; $C mcp --help 2>&1 | head -40",
             "C=~/.local/x/cli; /home/u/.local/x/cli mcp --help 2>&1 | head -40"),
            ("R=~/proj/Sources; cd $R; grep -rn x .", "R=~/proj/Sources; cd /home/u/proj/Sources; grep -rn x ."),
            ("D=$HOME/.claude; cp -r e/. $D", "D=$HOME/.claude; cp -r e/. /home/u/.claude"),
            ("D=\"${HOME}/.claude\" && cp e \"$D/\"", "D=\"${HOME}/.claude\" && cp e \"/home/u/.claude/\""),
            ("D=$HOME; ls $D/x", "D=$HOME; ls /home/u/x"),
            // The command's own HOME, never the real one.
            ("HOME=/tmp/h; X=$HOME/a; rm -rf $X", "HOME=/tmp/h; X=/tmp/h/a; rm -rf /tmp/h/a"),
            ("D=.build/x; cp a ${D}/rv", "D=.build/x; cp a .build/x/rv"),
            ("export L=/tmp/l\nswift build > \"$L/b.log\" 2>&1", "export L=/tmp/l\nswift build > \"/tmp/l/b.log\" 2>&1"),
            ("cd /x && P=/tmp/p && git show H:a.py > $P/a.py", "cd /x && P=/tmp/p && git show H:a.py > /tmp/p/a.py"),
            ("B=/tmp/b; (cd /y && make > $B/m.log; echo \"exit $?\" >> $B/m.log)",
             "B=/tmp/b; (cd /y && make > /tmp/b/m.log; echo \"exit $?\" >> /tmp/b/m.log)"),
            ("X=/tmp/a; for f in *; do cp $f $X/; done", "X=/tmp/a; for f in *; do cp $f /tmp/a/; done"),
            ("X=/tmp/a; echo \"$(cat $X/f)\"", "X=/tmp/a; echo \"$(cat /tmp/a/f)\""),
            ("cd /x && git log | tail -1 && P=/tmp/p && git show H:a > $P/a",
             "cd /x && git log | tail -1 && P=/tmp/p && git show H:a > /tmp/p/a"),
            ("for b in 1 2; do echo $b; done; L=/tmp/l; rm -f $L/x.log", "for b in 1 2; do echo $b; done; L=/tmp/l; rm -f /tmp/l/x.log"),
            ("cd /x && O=/tmp/o && for f in a b; do make > $O/$f.log; done",
             "cd /x && O=/tmp/o && for f in a b; do make > /tmp/o/$f.log; done"),
        ]
    )
    func resolves(raw: String, expected: String) {
        #expect(resolved(raw) == expected)
    }

    @Test(
        "stays as written",
        arguments: [
            "$W --help",
            "W=$(which tool); $W --help",
            "W=`which tool`; $W --help",
            "W=\"a b\"; $W --help",
            "W=*.txt; rm $W",
            "W=\"~/x\"; rm -rf $W",
            "rm -rf $X; X=/tmp/a",
            "X=/tmp/a | cat; rm -rf $X",
            "X=/tmp/a & rm -rf $X",
            "true || X=/tmp/a; rm -rf $X",
            "test -d y && X=/tmp/a; rm -rf $X",
            "true || X=/tmp/a && rm -rf $X",
            "X=/tmp/a; X=/; rm -rf $X",
            "X=/tmp/a; read X; rm -rf $X",
            "X=/tmp/a; for X in / ~; do rm -rf $X; done",
            "X=/tmp/a; eval \"$CMD\"; rm -rf $X",
            "X=/tmp/a; source ./env.sh; rm -rf $X",
            "X=/tmp/a; . ./env.sh; rm -rf $X",
            "X=/tmp/a; declare -n Y=Z; rm -rf $X",
            "X=/tmp/a; printf -v \"$N\" /; rm -rf $X",
            "X=/tmp/a; unset X; rm -rf $X",
            "(X=/tmp/a); rm -rf $X",
            "if true; then X=/tmp/a; fi; rm -rf $X",
            "while false; do\nX=/tmp/a\ndone\nrm -rf $X",
            "X=/tmp/a cmd; rm -rf $X",
            "IFS=/; X=/tmp/a; rm -rf $X",
            "X=/tmp/a; cat <<EOF\n$X\nEOF",
            "X=/tmp/a # note; rm -rf $X",
            "PWD=/tmp/a; cd ..; rm -rf $PWD",
            "HOME=/tmp/h; X=~/a; rm -rf $X",
            "X='$HOME/a'; rm -rf $X",
            "X=\\$HOME/a; rm -rf $X",
            "X=\"~/a\"; rm -rf $X",
            "X=$HOMER/a; rm -rf $X",
            "X=$'/tmp/a'; rm -rf $X",
            "f() { X=/; }; X=/tmp/a; f; rm -rf $X",
            "cd /x && X=/tmp/a; rm -rf $X",
            "git log | X=/tmp/a && rm -rf $X",
            "cd /x && X=/tmp/a && for f in a; do :; done; rm -rf $X",
            // A lone carriage return is an ordinary character to bash and zsh.
            "X=/tmp/a\r rm -rf $X",
            "HOME=/tmp/a\r rm -rf $HOME",
            // An option glued to the name assigns it.
            "X=/tmp/a; printf -vX %s ~; rm -rf $X",
            "X=/tmp/a; compgen -VX; rm -rf $X",
            "X=/tmp/a; print -vX ~; rm -rf $X",
            "X=/tmp/a; wait -pX; rm -rf $X",
            // zsh assignments, modifiers, subscripts and glob qualifiers.
            "X=/tmp/a; : ${X::=/home}; rm -rf $X",
            "X=/tmp/a; rm -rf ${X:-/}",
            "X=/tmp/a/b; rm -rf $X:h/..",
            "X=/tmp/a/b/c; rm -rf $X:h:h:h",
            "X=/tmp/a; rm -rf $X:A",
            "X=/tmp/a; rm -rf $X:a",
            "X=/tmp/a; rm -rf $X[1]",
            "X=/tmp/a; rm -rf $X(/)",
        ]
    )
    func staysAsWritten(raw: String) {
        let out = resolved(raw)
        // Only the uses before a reachable literal assignment may change;
        // none of these has one.
        #expect(out.contains("rm -rf /tmp/a") == false && out.contains("/tmp/a --help") == false, "\(raw) -> \(out)")
        #expect(out == raw, "\(raw) -> \(out)")
    }

    @Test("single quotes and escapes keep the name")
    func quotedUsesStay() {
        #expect(resolved("X=/tmp/a; echo '$X' \\$X \"$X\"") == "X=/tmp/a; echo '$X' \\$X \"/tmp/a\"")
        #expect(resolved("X=/tmp/a; echo \"$(echo '$X')\" $Xy") == "X=/tmp/a; echo \"$(echo '$X')\" $Xy")
    }

    @Test("a value of several words becomes those words where the shell splits it", arguments: [
        ("O='-a --delete'; rsync $O empty/ .", "O='-a --delete'; rsync -a --delete empty/ ."),
        ("O=\"reset --hard\" && git ${O}", "O=\"reset --hard\" && git reset --hard"),
        ("F='a b'; (rm $F)", "F='a b'; (rm a b)"),
    ])
    func wordLists(raw: String, expected: String) { #expect(resolvingWordLists(raw) == expected) }

    @Test("and stays one word elsewhere", arguments: [
        "O='a b'; rm \"$O\"", "O='a b'; X=$O; ls", "O='a b'; rm x$O", "O='a *'; rm $O", "O='a ~/b'; rm $O", "O=ab; rm $O",
        "O='a b'; read O; rm $O", "rm $O; O='a b'", "O='a b' rm $O", "M='two words'; git commit -m \"$M\"",
    ])
    func noWordLists(raw: String) { #expect(resolvingWordLists(raw) == nil) }

    /// A quoted-delimiter heredoc is data bash never expands: the names
    /// around it resolve, its body and terminator come back unchanged.
    @Test(
        "resolves around a quoted heredoc",
        arguments: [
            ("B=~/.local/bin; $B/rv log > /tmp/x.json; python3 -I - <<'EOF'\nimport json\nprint(1)\nEOF",
             "B=~/.local/bin; /home/u/.local/bin/rv log > /tmp/x.json; python3 -I - <<'EOF'\nimport json\nprint(1)\nEOF"),
            ("M=~/.claude/p/memory; cat > $M/a.md <<'E'\n# x = $M\nit's\nE\nls $M",
             "M=~/.claude/p/memory; cat > /home/u/.claude/p/memory/a.md <<'E'\n# x = $M\nit's\nE\nls /home/u/.claude/p/memory"),
            ("O=/tmp/o; python3 - <<\"PY\" > $O/r.txt\nX=1\n\nPY\nwc -l $O/r.txt",
             "O=/tmp/o; python3 - <<\"PY\" > /tmp/o/r.txt\nX=1\n\nPY\nwc -l /tmp/o/r.txt"),
            ("O=/tmp/o\ncat <<-'E' > $O/t\n\tline\n\tE\nrm -f $O/t",
             "O=/tmp/o\ncat <<-'E' > /tmp/o/t\n\tline\n\tE\nrm -f /tmp/o/t"),
        ]
    )
    func resolvesAroundQuotedHeredoc(raw: String, expected: String) {
        #expect(resolved(raw) == expected)
    }

    @Test(
        "a heredoc that can assign keeps the names",
        arguments: [
            // The shell expands an unquoted body: `${X:=v}` assigns.
            "X=/tmp/a; cat <<E\n${X:=/}\nE\nrm -rf $X",
            "X=/tmp/a; read X <<'E'\n/\nE\nrm -rf $X",
            "X=/tmp/a; mapfile -t X <<'E'\n/\nE\nrm -rf $X",
            "X=/tmp/a; source /dev/stdin <<'E'\nX=/\nE\nrm -rf $X",
            "X=/tmp/a; . /dev/stdin <<'E'\nX=/\nE\nrm -rf $X",
            "X=/tmp/a; eval \"$(cat)\" <<'E'\nX=/\nE\nrm -rf $X",
            "f() { read X; }; X=/tmp/a; f <<'E'\n/\nE\nrm -rf $X",
            "X=/tmp/a; while read X; do :; done <<'E'\n/\nE\nrm -rf $X",
            // A second heredoc stays unread.
            "X=/tmp/a; cat <<'E'\nx\nE\nread X <<'F'\n/\nF\nrm -rf $X",
            // No terminator: bash reads to the end.
            "X=/tmp/a; cat <<'E'\nrm -rf $X",
        ]
    )
    func heredocThatCanAssign(raw: String) {
        let out = resolved(raw)
        #expect(out.contains("rm -rf /tmp/a") == false, "\(raw) -> \(out)")
    }

    @Test("a tilde value needs a home")
    func tildeNeedsHome() {
        #expect(resolved("X=~/a; cat $X", home: nil) == "X=~/a; cat $X")
        #expect(resolved("X=$HOME/a; cat $X", home: nil) == "X=$HOME/a; cat $X")
    }

    /// Review of build 29: `H=$HOME; echo x >> $H/.zshrc` read `$H` as a
    /// place rv could not name, so a write to a startup file ran. `$HOME`
    /// and `${HOME}` resolve the way `~` does.
    @Test(
        "a home value resolves like a tilde",
        arguments: [
            ("H=$HOME; echo x >> $H/.zshrc", "H=$HOME; echo x >> /home/u/.zshrc"),
            ("H=${HOME}; echo x | tee -a $H/.zshrc", "H=${HOME}; echo x | tee -a /home/u/.zshrc"),
            ("H=\"$HOME\"; ln -sf /tmp/x \"$H/.ssh/rc\"", "H=\"$HOME\"; ln -sf /tmp/x \"/home/u/.ssh/rc\""),
            ("S=$HOME/.ssh; sed -i s/a/b/ $S/config", "S=$HOME/.ssh; sed -i s/a/b/ /home/u/.ssh/config"),
            ("H=~; echo x >> $H/.zshrc", "H=~; echo x >> /home/u/.zshrc"),
        ]
    )
    func homeValueResolves(raw: String, expected: String) {
        #expect(resolved(raw) == expected)
    }

    @Test(
        "a home value stays as written when home is unknown or moved",
        arguments: [
            "H=$HOME; echo x >> $H/.zshrc",
            "HOME=/tmp/h; H=$HOME; echo x >> $H/.zshrc",
            "H='$HOME'; echo x >> $H/.zshrc",
            "H=$HOMEDIR; echo x >> $H/.zshrc",
        ]
    )
    func homeValueNeedsAHome(raw: String) {
        let home: String? = raw.hasPrefix("H=$HOME;") ? nil : "/home/u"
        #expect(resolved(raw, home: home).contains("/home/u") == false, "\(raw)")
    }
}
