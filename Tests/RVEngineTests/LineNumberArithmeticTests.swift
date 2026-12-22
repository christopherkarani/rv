import RVDomain
import RVEngine
import Testing

@Suite("sed line ranges over a grep -n line number")
struct LineNumberArithmeticTests {
    private func numbered(_ raw: String) -> String {
        resolvingLineNumberArithmetic(ShellCommand(rawValue: raw)).rawValue
    }

    @Test("a range read from grep -n prints lines")
    func ranges() {
        #expect(numbered(#"n=$(grep -n 'func x' a.swift | cut -d: -f1); sed -n "$((n-8)),$((n+190))p" a.swift"#)
            == #"n=$(grep -n 'func x' a.swift | cut -d: -f1); sed -n "1,1p" a.swift"#)
        #expect(numbered(#"n=$(git show HEAD:a.swift | grep -n "notify: \[" | head -1 | cut -d: -f1); git show HEAD:a.swift | sed -n "$((n-3)),$((n+14))p""#)
            == #"n=$(git show HEAD:a.swift | grep -n "notify: \[" | head -1 | cut -d: -f1); git show HEAD:a.swift | sed -n "1,1p""#)
        #expect(numbered("L=$(grep -nE 'a|b' f | tail -n 1 | cut -d : -f 1)\necho \"$L\"; sed -n \"$((L)),$(($L+5))p\" f")
            == "L=$(grep -nE 'a|b' f | tail -n 1 | cut -d : -f 1)\necho \"$L\"; sed -n \"1,1p\" f")
    }

    @Test(
        "anything else stays as written",
        arguments: [
            // Only a sed print range is rewritten.
            #"n=$(grep -n 'x' f | cut -d: -f1); kill -9 $((n-2))"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); rm -rf /$((n-2))"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); sed -i "$((n-2))d" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((n-2))w out" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((n-2)),$((n+2))p;e date" f"#,
            // The value may be a file name or a whole line.
            #"n=$(grep -rn 'x' . | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' a b | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' $F | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' *.swift | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -nH 'x' f | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' -r | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep 'x' f | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n "$P" f | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f2); sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1 | sed s/x/y/); sed -n "$((n-2))p" f"#,
            // Another assignment, or a use that may run without this one.
            #"n=$(grep -n 'x' f | cut -d: -f1); n=$M; sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); read n; sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); for n in $M; do sed -n "$((n-2))p" f; done"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); (( n += 1 )); sed -n "$((n-2))p" f"#,
            #"sed -n "$((n-2))p" f; n=$(grep -n 'x' f | cut -d: -f1)"#,
            #"false && n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"x | n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((n-2))p" f"#,
            #"if false; then n=$(grep -n 'x' f | cut -d: -f1); fi; sed -n "$((n-2))p" f"#,
            #"for i in 1; do n=$(grep -n 'x' f | cut -d: -f1); done; sed -n "$((n-2))p" f"#,
            #"f(){ n=$(grep -n 'x' f | cut -d: -f1); }; sed -n "$((n-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1) sed -n "$((n-2))p" f"#,
            // Arithmetic over another name.
            #"n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((m-2))p" f"#,
            #"n=$(grep -n 'x' f | cut -d: -f1); sed -n "$((n+m))p" f"#,
        ]
    )
    func staysAsWritten(raw: String) {
        #expect(numbered(raw) == raw, "\(raw)")
    }
}
