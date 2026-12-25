import Testing
@testable import RVDomain
@testable import RVEngine

/// Words other readers lose their place in, and separators a mask takes with
/// it, as the second view spells them.
@Suite("Plain quotes")
struct PlainQuotesTests {
    @Test(arguments: [
        (#"echo "${x#'"'}"; rm -r a; echo '"'"#, #"echo "${x#'_'}"; rm -r a; echo '"'"#),
        (#"echo "${x#\"}"; rm -r a; echo '"'"#, #"echo "${x#_}" ; rm -r a ; echo '"'"#),
        (#"y="${x#'"'}"; rm -r a; z='"'"#, #"y="${x#'_'}"; rm -r a; z='"'"#),
        (#"echo "${x:-"it's"}"; rm -r a; echo "that's""#, #"echo "${x:-it_s}"; rm -r a; echo "that's""#),
        (#"echo "$(echo "it's")"; rm -r a"#, #"echo "$(echo 'it_s')"; rm -r a"#),
        (#"echo "`echo "it's"`"; rm -r a"#, #"echo "`echo 'it_s'`"; rm -r a"#),
        ("echo \"$(cat <<'E'\n5\" x\nE\n)\"; rm -r a", "echo \"$(cat <<'E'\n5_ x\nE\n)\" ; rm -r a"),
        (#"echo "$x\""; rm -r a"#, #"echo "$x"'"'"" ; rm -r a"#),
        (#"echo $(echo ")"); rm -r a"#, #"echo $(:) ; rm -r a"#),
        (#"y=\"; rm -r a; z=\""#, #"y='"'; rm -r a; z='"'"#),
        (#"y=$'it\'s'; rm -r a"#, #"y='it'"'"'s'; rm -r a"#),
        (#"echo it\'s; rm -r a"#, #"echo 'it'"'"'s' ; rm -r a"#),
        // The mask of the program takes the separator with it.
        ("python3 -c 'print(1)'; rm -r a", "python3 -c 'print(1)' ; rm -r a"),
        ("python3 -c 'print(1)'&&rm -r a", "python3 -c 'print(1)' && rm -r a"),
        ("python3 -c 'print(1)'>>a", "python3 -c 'print(1)' >>a"),
        ("git log --grep=x; rm -r a", "git log --grep=x ; rm -r a"),
        (#"echo "x">a; rm -r b"#, #"echo "x" >a ; rm -r b"#),
        ("echo hi & rm -r 'a'", "echo hi &\n rm -r 'a'"),
    ])
    func spelledForEveryReader(command: String, plain: String) {
        let spelled = ShellPipeline.spellingResolution(of: command)
        #expect(spelled == .text(plain), "\(command.debugDescription): \(spelled)")
    }

    /// Everyday commands every reader places cost no second scan.
    @Test(arguments: [
        #"echo "$(basename "$(pwd)")"; ls"#,
        #"echo "${f##*/}" "${f%.*}"; ls"#,
        #"echo "it's done"; ls"#,
        #"echo "done"; ls "src""#,
        "awk -F'\"' '{print $2}' a; ls",
        "python3 -c 'print(\"a;b\")' | sort",
        #"grep -E 'a|b' "$f" | wc -l"#,
        "make & wait",
    ])
    func placedByEveryReader(command: String) {
        #expect(ShellPipeline.spellingResolution(of: command) == .none)
    }

    /// Deep and long nesting stays cheap: no pass is quadratic.
    @Test(.timeLimit(.minutes(1)), arguments: [
        #""${x#'"'}" "#, #""$(echo "it's")" "#, "'a';", "{a,\"b\\\"", "a& ", "$(echo ')') ", #"\" "#,
    ])
    func longCommandsAreRead(piece: String) {
        _ = ShellPipeline.spellingResolution(of: "echo " + String(repeating: piece, count: 60_000 / piece.utf8.count))
    }
}
