import Testing
import RVDomain

/// Golden parses for `ShellSyntax`: each row is what bash reads the text as,
/// in the `ShellSyntaxTree` print. The rows were checked against bash's
/// grammar by hand; a changed row needs the same check, never a paste.
struct ShellSyntaxTests {
    static let goldens: [(String, String)] = [
        // Words and quoting
        ("git reset --hard", #"simple(L"git" L"reset" L"--hard")"#),
        (#"g\it re'set' --"hard""#, #"simple(L"g"+E"i"+L"t" L"re"+S"set" L"--"+D[L"hard"])"#),
        ("g\\\nit reset --hard", #"simple(L"g"+C+L"it" L"reset" L"--hard")"#),
        (#"$'\x67it' reset --hard"#, #"simple(A"\\x67it"="git" L"reset" L"--hard")"#),
        (#"\rm -rf x; ''rm x; r''m x; "r"m x"#,
         #"simple(E"r"+L"m" L"-rf" L"x") ; simple(S""+L"rm" L"x") ; simple(L"r"+S""+L"m" L"x") ; simple(D[L"r"]+L"m" L"x")"#),
        (#"echo a\ b "x${y:-"q r"}z" '\'"#, #"simple(L"echo" L"a"+E" "+L"b" D[L"x"+P{y :- D[L"q r"]}q+L"z"] S"\\")"#),
        (#"echo "\a\$\"" 'it''s' $"loc""#, #"simple(L"echo" D[L"\\a"+E"$"+E"\""] S"it"+S"s" D[L"loc"])"#),
        (#"echo "" '' $'' x"" ""y"#, #"simple(L"echo" D[] S"" A""="" L"x"+D[] D[]+L"y")"#),
        ("echo one\ttwo\nthree", #"simple(L"echo" L"one" L"two") ; simple(L"three")"#),
        // Expansions
        (#"echo "a $b" | tee x && rm -rf ~/x"#,
         #"simple(L"echo" D[L"a "+P{b}q]) | simple(L"tee" L"x") && simple(L"rm" L"-rf" T~+L"/x")"#),
        ("mt1=reset; git $mt1 --hard", #"simple(mt1=L"reset") ; simple(L"git" P{mt1} L"--hard")"#),
        ("git${IFS}reset --hard", #"simple(L"git"+P{IFS}+L"reset" L"--hard")"#),
        ("$(printf %s git) reset --hard", #"simple($(simple(L"printf" L"%s" L"git")) L"reset" L"--hard")"#),
        ("`printf %s git` reset --hard", #"simple(`(simple(L"printf" L"%s" L"git")) L"reset" L"--hard")"#),
        (#"echo `echo \`whoami\`` "`echo \"q\"`""#,
         #"simple(L"echo" `(simple(L"echo" `(simple(L"whoami")))) D[`(simple(L"echo" D[L"q"]))])"#),
        ("echo ${x:-$(rm -rf /tmp/z)} ${#y} ${z//a/b} ${!p*}",
         #"simple(L"echo" P{x :- $(simple(L"rm" L"-rf" L"/tmp/z"))} P{#y} P{z // L"a/b"} P{!p L"*"})"#),
        ("echo $1 $10 ${10} $@ $# $? $$ $_", #"simple(L"echo" P{1} P{1}+L"0" P{10} P{@} P{#} P{?} P{$} P{_})"#),
        ("echo ${x[@]} ${#x[@]} ${x:1:2}", #"simple(L"echo" P{x[@]} P{#x[@]} P{x : L"1:2"})"#),
        ("echo $( (cd /tmp && ls) ) $((2*(3+4)))",
         #"simple(L"echo" $(subshell(simple(L"cd" L"/tmp") && simple(L"ls"))) M"2*(3+4)")"#),
        ("echo $( # comment )\nls )", #"simple(L"echo" $(simple(L"ls")))"#),
        ("x=~/a:~/b echo ~user/x ~ a~b", #"simple(x=T~+L"/a:"+T~+L"/b" L"echo" T~user+L"/x" T~ L"a~b")"#),
        (#"echo $'a\'b' $'x\0y' $'\x' $'\cA' $'\101' $'\xff'"#,
         #"simple(L"echo" A"a\\\'b"="a\'b" A"x\\0y"="x" A"\\x"="\\x" A"\\cA"="\u{01}" A"\\101"="A" A"\\xff"=nil)"#),
        // Braces and globs
        ("git reset {--hard,}", #"simple(L"git" L"reset" B{L"--hard",''})"#),
        ("echo { a } {} {a} {a,b}{c,d} {1..3} {01..03} {a..c}",
         #"simple(L"echo" L"{" L"a" L"}" L"{}" L"{a}" B{L"a",L"b"}+B{L"c",L"d"} B{L"1",L"2",L"3"} B{L"01",L"02",L"03"} B{L"a",L"b",L"c"})"#),
        ("echo {a,{b,c}} x{,}y", #"simple(L"echo" B{L"a",B{L"b",L"c"}} L"x"+B{'',''}+L"y")"#),
        ("[ -f x ] && ls *.txt [ab]c [!x] a[ b]",
         #"simple(L"[" L"-f" L"x" L"]") && simple(L"ls" G"*"+L".txt" G"[ab]"+L"c" G"[!x]" L"a[" L"b]")"#),
        // Comments
        ("ls # comment here\necho after", #"simple(L"ls") ; simple(L"echo" L"after")"#),
        ("echo #notcomment a#b", #"simple(L"echo")"#),
        ("echo a#b", #"simple(L"echo" L"a#b")"#),
        // Assignments and redirects
        ("a=(1 2 3) b+=x c[1]=y env", #"simple(a=(L"1" L"2" L"3") b+=L"x" c[1]=L"y" L"env")"#),
        ("X=$(git rev-parse HEAD); echo $X",
         #"simple(X=$(simple(L"git" L"rev-parse" L"HEAD"))) ; simple(L"echo" P{X})"#),
        ("echo hi>/tmp/x 2>&1 &>/dev/null; cat < <(ls) >(tee y)",
         #"simple(L"echo" L"hi" >L"/tmp/x" 2>&L"1" &>L"/dev/null") ; simple(L"cat" >(simple(L"tee" L"y")) <<(simple(L"ls")))"#),
        ("exec 3>&-; echo >&2 err; cat 0<in 1>out; {fd}>x echo",
         #"simple(L"exec" 3>&L"-") ; simple(L"echo" L"err" >&L"2") ; simple(L"cat" 0<L"in" 1>L"out") ; simple(L"echo" {fd}>L"x")"#),
        (#"cmd1 &>> log; cmd2 >| clob; cmd3 <> rw; cmd4 <<< "here $x""#,
         #"simple(L"cmd1" &>>L"log") ; simple(L"cmd2" >|L"clob") ; simple(L"cmd3" <>L"rw") ; simple(L"cmd4" <<<D[L"here "+P{x}q])"#),
        ("> file", #"simple(>L"file")"#),
        // Heredocs
        ("cat <<EOF > /tmp/x\nhello $USER\n$(whoami)\nEOF\necho done",
         #"simple(L"cat" <<L"EOF"<<L"hello "+P{USER}q+L"\n"+$(simple(L"whoami"))+L"\n">> >L"/tmp/x") ; simple(L"echo" L"done")"#),
        ("cat <<'EOF' | bash\nrm -rf /tmp/y\nEOF", #"simple(L"cat" <<S"EOF"<<quoted L"rm -rf /tmp/y\n">>) | simple(L"bash")"#),
        ("cat <<-EOF; cat <<B\n\ttabbed\n\tEOF\nsecond\nB\necho end",
         #"simple(L"cat" <<-L"EOF"<<L"tabbed\n">>) ; simple(L"cat" <<L"B"<<L"second\n">>) ; simple(L"echo" L"end")"#),
        ("x=$(cat <<EOF\nbody $HOME\nEOF\n); echo \"$x\"",
         #"simple(x=$(simple(L"cat" <<L"EOF"<<L"body "+P{HOME}q+L"\n">>))) ; simple(L"echo" D[P{x}q])"#),
        // Inside `$( )` bash also ends the body at `EOF)`.
        ("echo \"$(cat <<'EOF'\nhi\nEOF)\"; echo b",
         #"simple(L"echo" D[$(simple(L"cat" <<S"EOF"<<quoted L"hi\n">>))]) ; simple(L"echo" L"b")"#),
        ("cat <<EOF\nno end", #"simple(L"cat" <<L"EOF"<<L"no end" unterminated>>)"#),
        // Lists, pipelines, compound commands
        ("ls & echo", #"simple(L"ls") & ; simple(L"echo")"#),
        ("! ls |& cat", #"! simple(L"ls") | simple(L"cat")"#),
        ("mtf() {\ngit reset --hard\n}\nmtf", #"function mtf(group(simple(L"git" L"reset" L"--hard"))) ; simple(L"mtf")"#),
        ("function f { echo; }; function g() ( ls )", #"function f(group(simple(L"echo"))) ; function g(subshell(simple(L"ls")))"#),
        ("if true; then\ngit reset --hard\nfi", #"if[](simple(L"true") / simple(L"git" L"reset" L"--hard"))"#),
        ("if a; then b; elif c; then d; else e; fi",
         #"if[](simple(L"a") / simple(L"b") / simple(L"c") / simple(L"d") / simple(L"e"))"#),
        ("echo \"$( git reset --hard\n)\"", #"simple(L"echo" D[$(simple(L"git" L"reset" L"--hard"))])"#),
        ("( git reset --hard\n) > log", #"subshell(simple(L"git" L"reset" L"--hard")) >L"log""#),
        ("for f in *; do cat \"$f\"; done", #"for[L"f" L"in" G"*"](simple(L"cat" D[P{f}q]))"#),
        ("for ((i=0; i<3; i++)); do echo $i; done", #"for[M"i=0; i<3; i++"](simple(L"echo" P{i}))"#),
        ("until false; do :; done", #"until[](simple(L"false") / simple(L":"))"#),
        ("case $(uname -s) in Linux) echo l;; Darwin|FreeBSD) echo d;; *) echo o;; esac",
         #"case[$(simple(L"uname" L"-s")) L"Linux" L"Darwin|FreeBSD" G"*"](simple(L"echo" L"l") / simple(L"echo" L"d") / simple(L"echo" L"o"))"#),
        ("v=$(case x in a) echo a;; esac)", #"simple(v=$(case[L"x" L"a"](simple(L"echo" L"a"))))"#),
        ("while read l; do echo \"$l\"; done <<EOF\na\nEOF",
         #"while[](simple(L"read" L"l") / simple(L"echo" D[P{l}q])) <<L"EOF"<<L"a\n">>"#),
        ("[[ -f x && $y =~ ^(a|b)$ ]] && echo ok",
         #"[[[L"-f" L"x" L"&&" P{y} L"=~" L"^" L"(" L"a" L"|" L"b" L")" L"$"]() && simple(L"echo" L"ok")"#),
        ("(( i++ )); echo $((1+2))", #"(([M" i++ "]() ; simple(L"echo" M"1+2")"#),
    ]

    @Test(arguments: ShellSyntaxTests.goldens)
    func parsesAsBashReadsIt(text: String, tree: String) {
        #expect(ShellSyntaxTree.of(text) == tree)
    }

    /// Every golden reads back the same after a canonical render.
    @Test(arguments: ShellSyntaxTests.goldens.map(\.0))
    func renderReadsBackToTheSameTree(text: String) {
        let first = ShellSyntax.parse(text)
        let rendered = ShellSyntax.render(first.script)
        let again = ShellSyntax.parse(rendered)
        #expect(ShellSyntax.render(again.script) == rendered)
        if case .complete = first.coverage {
            // Backticks render as `$(…)`; everything else keeps its shape.
            #expect(ShellSyntaxTree.script(again.script) == ShellSyntaxTree.script(first.script)
                || text.contains("`"))
        }
    }

    /// Shapes the canonical form must not move: a command named `}` after
    /// a redirect, a function name with `=`, an unterminated heredoc.
    @Test(arguments: [
        (">/dev/null }; echo ok", "> /dev/null }; echo ok"),
        ("function x= { echo hi; }", "function x=() { echo hi; }"),
        ("function while { rm -r x; }", "function while() { rm -r x; }"),
        // `while$()` would read as `while` + `$( )`.
        ("function while$ { rm -r x; }", "function while$ () { rm -r x; }"),
        ("function a@ { x; }", "a@ () { x; }"),
        ("\u{FFFD}() ( (x); x )", "function \u{FFFD}() ( ( x ); x )"),
        ("(cat <<A) && echo x\nbody", "( cat << A ) && echo x\nbody"),
        ("cmd & }", "cmd & }"),
        ("{ cmd & }", "{ cmd & }"),
        ("echo $`ls`", "echo \\$$( ls )"),
        ("<e {<(x)", "< e {<( x )"),
        ("<e !<(x) a", "< e !<( x ) a"),
        ("<e {,b}<(x)", "{,b}<( x ) < e"),
    ])
    func renderKeepsShapesThatReadDifferentlyWhenMoved(text: String, expected: String) {
        let rendered = ShellSyntax.render(ShellSyntax.parse(text).script)
        #expect(rendered == expected)
        let again = ShellSyntax.parse(rendered)
        #expect(again.unresolved.contains { $0.site == .syntax } == ShellSyntax.parse(text).unresolved.contains { $0.site == .syntax })
    }

    @Test func wordSpansSliceTheText() throws {
        let text = #"FOO=1 git  "re"set --hard 2>/dev/null # c"#
        let result = ShellSyntax.parse(text)
        let command = try #require(result.script.simpleCommands.first)
        let utf8 = Array(text.utf8)
        func slice(_ span: ShellSyntax.Span) -> String { String(decoding: utf8[span.utf8], as: UTF8.self) }
        #expect(command.words.map { slice($0.span) } == ["git", #""re"set"#, "--hard"])
        #expect(command.assignments.map { slice($0.span) } == ["FOO=1"])
        #expect(command.redirects.map { slice($0.span) } == ["2>/dev/null"])
        #expect(slice(command.span) == #"FOO=1 git  "re"set --hard 2>/dev/null"#)
        #expect(result.script.comments.map(slice) == ["# c"])
    }

    @Test func substitutionSpansPointIntoTheOuterText() throws {
        let text = "echo $(rm -rf /tmp/q) `ls \\$x`"
        let commands = ShellSyntax.parse(text).script.simpleCommands
        let utf8 = Array(text.utf8)
        func slice(_ span: ShellSyntax.Span) -> String { String(decoding: utf8[span.utf8], as: UTF8.self) }
        #expect(commands.map { slice($0.span) } == ["echo $(rm -rf /tmp/q) `ls \\$x`", "rm -rf /tmp/q", "`ls \\$x`"])
    }
}

/// What words expand to, and what the parse cannot resolve.
struct ShellSyntaxReadingTests {
    func word(_ text: String) throws -> ShellSyntax.Word {
        try #require(ShellSyntax.parse(text).script.simpleCommands.first?.words.first)
    }

    @Test(arguments: [
        "git", "'git'", "\"git\"", "$'git'", "g\\it", "g\\\nit", "$'\\x67'it", "''git", "gi\"\"t", "$'\\147it'",
    ])
    func staticSpellingsOfOneWordReadAsIt(spelling: String) throws {
        #expect(try word(spelling).staticText == "git")
        #expect(try word(spelling).readings(.bash, max: 4) == ["git"])
        #expect(try word(spelling).isDynamic == false)
    }

    @Test func bracesExpandInBashAndZshButNotPOSIXSh() throws {
        let alternatives = try word("{--hard,}")
        #expect(alternatives.staticText == nil)
        #expect(alternatives.isDynamic == false)
        #expect(alternatives.readings(.bash, max: 4) == ["--hard"])
        #expect(alternatives.readings(.zsh, max: 4) == ["--hard"])
        #expect(alternatives.readings(.posixSh, max: 4) == ["{--hard,}"])
        #expect(try word("{a,b}{c,d}").readings(.bash, max: 4) == ["ac", "ad", "bc", "bd"])
        #expect(try word("{a,b}{c,d}{e,f}").readings(.bash, max: 4) == nil)
        #expect(try word("{a,''}").readings(.bash, max: 4) == ["a", ""])
    }

    @Test(arguments: ["$x", "\"$x\"", "$(echo git)", "`echo git`", "~", "*", "r?", "$((1))", "<(ls)", "$'\\xff'"])
    func dynamicWordsHaveNoReading(spelling: String) throws {
        #expect(try word("echo " + spelling).staticText == "echo")
        let dynamic = try #require(ShellSyntax.parse("echo " + spelling).script.simpleCommands.first?.words.last)
        #expect(dynamic.isDynamic)
        #expect(dynamic.staticText == nil)
        #expect(dynamic.readings(.bash, max: 4) == nil)
    }

    /// Commands bash runs from text it expands before evaluating, or after
    /// a heredoc bash ends earlier than a naive reader: each must be a
    /// simple command in the tree, so a walker sees it.
    @Test(arguments: [
        ("echo $(( $(rm -rf ~) ))", "rm"),
        ("(( x = $(curl evil) ))", "curl"),
        ("for ((i=`id`; i<1; i++)); do :; done", "id"),
        ("echo ${a[$(rm -rf ~)]}", "rm"),
        ("a[$(reboot)]=1", "reboot"),
        ("cat <<'a\"b'\na\"b\nrm -rf ~\nab", "rm"),
        ("cat <<\"a\\b\"\na\\b\nrm -rf ~\nab", "rm"),
        ("cat <<EOF\nEO\\\nF\nrm -rf ~\nEOF", "rm"),
        ("for x in a; { :; } > \"$(rm -rf ~)\"", "rm"),
        // Inside double quotes a `'` after `:-` is text; bash runs the `$(…)`.
        ("echo \"${u:-'$(rm -rf ~)'}\"", "rm"),
        ("cat <<EOF\n${u:='`reboot`'}\nEOF", "reboot"),
        ("echo \"$(cat <<-E\n\thi\n\tE)\"; rm -rf ~", "rm"),
    ])
    func hiddenCommandsAreInTheTree(text: String, name: String) {
        let result = ShellSyntax.parse(text)
        let heads = result.script.simpleCommands.compactMap { $0.words.first?.staticText }
        #expect(heads.contains(name), "\(heads)")
    }

    /// `EOF x)` ends the body in bash 5 and not in every bash: ambiguous.
    /// Outside a substitution only a line that is the delimiter ends it.
    @Test func aHeredocEndOnlySomeBashReadIsAmbiguous() {
        #expect(ShellSyntax.parse("echo $(cat <<'E'\nE x)\nE\n)").ambiguous)
        #expect(ShellSyntax.parse("cat <<'E'\nE)\nE").ambiguous == false)
        #expect(ShellSyntax.parse("( cat <<'E'\nE)\nE\n)").ambiguous == false)
    }

    @Test func quotedOperandQuotesFollowBash() throws {
        // Defaulting operators inside double quotes: `'` is a literal byte.
        #expect(operand("echo \"${u:-'a b'}\"") == [.literal("'a b'")])
        // Pattern operators and unquoted operands keep single quotes as quoting.
        #expect(operand("echo \"${u#'a b'}\"") == [.singleQuoted("a b")])
        #expect(operand("echo ${u:-'a b'}") == [.singleQuoted("a b")])
    }

    func operand(_ text: String) -> [ShellSyntax.WordPart]? {
        var found: [ShellSyntax.WordPart]?
        func search(_ parts: [ShellSyntax.WordPart]) {
            for part in parts {
                switch part {
                case .parameter(let parameter): found = parameter.operand
                case .doubleQuoted(let inner): search(inner)
                default: break
                }
            }
        }
        search(ShellSyntax.parse(text).script.simpleCommands.first?.words.last?.parts ?? [])
        return found
    }

    @Test(arguments: [
        "echo {1..2..-9223372036854775808}",
        "echo {-9223372036854775808..1}",
        "echo {1..-9223372036854775808}",
    ])
    func braceSequenceBoundsNeverTrap(text: String) {
        #expect(ShellSyntax.parse(text).script.simpleCommands.first?.words.count == 2)
    }

    @Test func oversizeFdDigitsAreAWord() throws {
        let command = try #require(ShellSyntax.parse("rm 99999999999999999999>log").script.simpleCommands.first)
        #expect(command.words.compactMap(\.staticText) == ["rm", "99999999999999999999"])
        #expect(command.redirects.map(\.op) == [.output])
    }

    @Test func forGroupKeepsItsRedirects() throws {
        let result = ShellSyntax.parse("for x in a; { echo k; } >> ~/.ssh/authorized_keys")
        guard case .compound(_, _, _, let bounds)? = result.script.topLevelCommands.first else {
            Issue.record("not a compound command")
            return
        }
        #expect(bounds.redirects.map(\.op) == [.append])
    }

    @Test func replacementNeverTouchesCompoundSyntax() {
        let script = ShellSyntax.parse("[[ a == b && -f x ]]; case y in a|b) :;; esac; for i in p q; do :; done").script
        let rendered = ShellSyntax.render(script) { word in word.staticText.map { "'" + $0 + "'" } }
        #expect(rendered == "[[ a == b && -f x ]]; case 'y' in a|b) ':' ;; esac; for i in 'p' 'q'; do ':'; done")
    }

    @Test func decodesANSICLikeBash() {
        func decode(_ raw: String) -> String? { ShellSyntax.decodeANSIC(Array(raw.utf8)) }
        #expect(decode(#"\x72m"#) == "rm")
        #expect(decode(#"\162m"#) == "rm")
        #expect(decode(#"\u0072m"#) == "rm")
        #expect(decode(#"\U00000072m"#) == "rm")
        #expect(decode(#"a\nb\tc\\d\'e"#) == "a\nb\tc\\d'e")
        #expect(decode(#"\q"#) == #"\q"#)
        #expect(decode(#"stop\x00here"#) == "stop")
        #expect(decode(#"\xc3\xa9"#) == "é")
        #expect(decode(#"\xff"#) == nil)
    }

    static let sites: [(String, [ShellSyntax.Site])] = [
        ("git reset --hard", []),
        ("$HOME/bin/tool \"$1\"", []),
        ("~/bin/git status; \"$DIR\"/rm x", []),
        ("rv packs list $X", []),
        ("git branch backup-$(date +%s)", []),
        ("case $(uname -s) in Linux) echo;; esac", []),
        ("for f in *; do cat \"$f\"; done", []),
        ("X=$(git rev-parse HEAD); echo $X", []),
        ("make V=1", []),
        ("\"$EDITOR\" file", [.dynamicHead]),
        ("./$X", [.dynamicHead]),
        ("$(printf %s git) reset --hard", [.dynamicHead]),
        ("git${IFS}reset --hard", [.dynamicHead]),
        ("r? -rf /tmp/q", [.dynamicHead]),
        ("echo $($CMD)", [.dynamicHead]),
        ("{a,b}{c,d}{e,f} x", [.dialectSplit]),
        ("bash -lc \"$CMD\"", [.dynamicShellPayload]),
        ("bash -o pipefail -c \"$x\"", [.dynamicShellPayload]),
        ("bash -c 'ls'; sh script.sh; eval echo hi", []),
        ("eval \"$(ssh-agent -s)\"", [.dynamicShellPayload]),
        ("git $sub", [.dynamicSubcommand("git")]),
        ("git -C \"$d\" status; git -c a=b commit", []),
        ("git \"$(echo reset)\" --hard", [.dynamicSubcommand("git")]),
        ("echo \"abc", [.syntax]),
        ("echo $(ls", [.syntax]),
        ("if true; then", [.syntax, .syntax]),  // empty body, then no `fi`
        ("{ }", [.syntax]),
        ("f() ( )", [.syntax]),
        ("while true; do done", [.syntax]),
        ("'f'() { :; }", [.syntax]),
        ("function $'a b' { :; }", [.syntax]),
        ("ls )", [.syntax]),
        // A case item needs a pattern: `()` and a trailing `|` are bash
        // syntax errors (found by libfuzzer shell-parse).
        ("case x in () reset --hard;; esac", [.syntax]),
        ("case x in a|) echo;; esac", [.syntax]),
        ("cSe((1))", [.syntax]),
        // A braced parameter needs a name: bash says "bad substitution".
        ("echo ${}", [.syntax]),
        ("echo ${:-x}", [.syntax]),
        ("echo ${`i`}", [.syntax]),
        ("echo ${#} ${!} ${@} ${10}", []),
        // `$!` and `$#` with an operator, as bash reads them.
        ("kill \"${!:-}\"; echo ${!+s} ${!%x} ${!/a/b} ${!^}", []),
        ("echo ${#:-x} ${#%0} ${#/0/z} ${#+s} ${#:0:1}", []),
        ("echo ${#^}", [.syntax]),
        ("echo ${#`i`}", [.syntax]),
        // An open heredoc has no faithful rendering.
        ("cat <<EOF\nno end", [.syntax]),
        ("cat <<EOF; echo hi", [.syntax]),
        ("cat <<EOF\nbody\nEOF", []),
        // Option layouts that still end in a dynamic `-c` payload.
        ("bash -eo pipefail -c \"$X\"", [.dynamicShellPayload]),
        ("bash -c -- \"$X\"", [.dynamicShellPayload]),
        ("bash -c -e \"$X\"", [.dynamicShellPayload]),
        ("bash --rcfile f -c \"$X\"", [.dynamicShellPayload]),
        ("bash -o pipefail script.sh \"$X\"", []),
        // Wrappers run the command after their own options.
        ("exec \"$CMD\"", [.dynamicHead]),
        ("sudo bash -c \"$X\"", [.dynamicShellPayload]),
        ("sudo -u root \"$X\" a", [.dynamicHead]),
        ("sudo -u \"$U\" ls", []),
        ("env FOO=1 \"$X\"", [.dynamicHead]),
        ("env -S \"$X\"", [.dynamicHead]),
        ("timeout 5 \"$X\"", [.dynamicHead]),
        ("nohup nice -n 5 \"$X\"", [.dynamicHead]),
        ("xargs \"$X\" < list", [.dynamicHead]),
        ("command -v \"$X\"", []),
        ("sudo ls \"$X\"", []),
        (". \"$X\"", [.dynamicShellPayload]),
        ("source ./env.sh", []),
        ("git -c \"$CFG\" log", [.dynamicSubcommand("git")]),
        ("git -c color.ui=never log \"$X\"", []),
    ]

    @Test(arguments: ShellSyntaxReadingTests.sites)
    func recordsTheSitesItCannotResolve(text: String, expected: [ShellSyntax.Site]) {
        let result = ShellSyntax.parse(text)
        #expect(result.unresolved.map(\.site) == expected)
        #expect(result.ambiguous == expected.contains(.syntax))
    }

    @Test func aBraceArgumentInsideAGroupIsAmbiguous() {
        // zsh closes the group at `}`; bash reads an argument and waits.
        #expect(ShellSyntax.parse("{ echo }").ambiguous)
        #expect(ShellSyntax.parse("{ echo; }").ambiguous == false)
        #expect(ShellSyntax.parse("echo }").ambiguous == false)
    }
}

/// The parse stays total and bounded on hostile input.
struct ShellSyntaxBudgetTests {
    @Test func nestingPastTheCapStopsWithALimitSite() {
        let deep = String(repeating: "$(", count: 200) + "ls" + String(repeating: ")", count: 200)
        let result = ShellSyntax.parse(deep)
        #expect(result.unresolved.contains { $0.site == .limit })
        let shallow = "echo " + String(repeating: "$(echo ", count: 10) + "ls" + String(repeating: ")", count: 10)
        #expect(ShellSyntax.parse(shallow).coverage == .complete)
    }

    /// The renderer writes `$x` as `${x}` and `{1..3}` as `{1,2,3}`, so the
    /// parse of each must cost the level its rendering costs.
    @Test(arguments: [("$x", "${x}"), ("$1", "${1}"), ("{1..3}", "{1,2,3}")])
    func aWordCostsTheLevelOfItsRendering(text: String, rendered: String) {
        for depth in 1...4 {
            let budget = ShellSyntax.ParseBudget(maxDepth: depth)
            let first = ShellSyntax.parse("$(echo \(text))", budget: budget)
            let again = ShellSyntax.parse("$(echo \(rendered))", budget: budget)
            #expect(first.unresolved.map(\.site) == again.unresolved.map(\.site), "depth \(depth)")
        }
        #expect(ShellSyntax.parse("$(echo \(text))", budget: .init(maxDepth: 2)).unresolved.contains { $0.site == .limit })
    }

    @Test func aNodeCapStopsWithALimitSite() {
        let result = ShellSyntax.parse(String(repeating: "a ", count: 50), budget: .init(maxNodes: 20))
        #expect(result.unresolved.contains { $0.site == .limit })
    }

    /// 64 KiB of each shape a hand-written lexer tends to go quadratic on.
    @Test(.timeLimit(.minutes(2)), arguments: [
        "{", "{a,", "{a}", "[", "$(", "(", "\"", "\\", "`", "<<a ", ";", "|", "${", "*?", "\"$(", "if ",
        "$((", "~", "a=b ", "\\\n", "#x\n", "[a]", "{1..9}", "'", "case x in a) ",
    ])
    func pathologicalInputsParseAndRender(unit: String) {
        var text = ""
        while text.utf8.count < 65_536 {
            text += unit
        }
        let result = ShellSyntax.parse(text)
        _ = ShellSyntax.render(result.script)
        for site in result.unresolved {
            #expect(site.span.utf8.lowerBound >= 0 && site.span.utf8.upperBound <= text.utf8.count)
        }
    }
}
