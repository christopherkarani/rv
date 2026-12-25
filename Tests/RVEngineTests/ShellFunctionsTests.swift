import RVDomain
import RVEngine
import Testing

@Suite("Simple shell functions written out at their calls")
struct ShellFunctionsTests {
    private func inlined(_ raw: String) -> String {
        resolvingShellFunctions(ShellCommand(rawValue: raw)).rawValue
    }

    @Test("a plain function reads as its body at each call")
    func plainCalls() {
        #expect(inlined("c(){ sed -E 's/x//' $L/$1.raw > $L/$1.txt; }; c test")
            == ":" + String(repeating: " ", count: 43) + "; { sed -E 's/x//' $L/test.raw > $L/test.txt;  }")
        // NAME inside a quoted argument of its own body is no call.
        #expect(inlined("s(){ sed -E 's/a//g' \"$1\"; }; s $L/test.log | head")
            == ":" + String(repeating: " ", count: 27) + "; { sed -E 's/a//g' \"$L/test.log\";  }| head")
        // A quoted copy of the name is text, never a call.
        #expect(inlined("c(){ cat \"$1\"; }; c a.txt; echo 'c x'")
            == ":" + String(repeating: " ", count: 15) + "; { cat \"a.txt\";  }; echo 'c x'")
        // An apostrophe in double quotes opens nothing: `$1` is filled.
        #expect(inlined("s(){ echo \"don't\"; cat $1; }; s .env").hasSuffix("{ echo \"don't\"; cat .env;  }"))
        #expect(inlined("s(){ grep 'a$1' \"$1\"; }; s f").hasSuffix("{ grep 'a$1' \"f\";  }"))
        // Arguments past those given are empty.
        #expect(inlined("f(){ ls $1 $2; }\nf a") == ":" + String(repeating: " ", count: 15) + "\n{ ls a ;  }")
    }

    @Test(
        "any other reading leaves the function as written",
        arguments: [
            // Calls with arguments rv can't place.
            "c(){ rm -rf \"$1\"; }; c $(pwd)",
            "c(){ rm -rf \"$1\"; }; c \"$HOME\"",
            "c(){ rm -rf $1; }; c *",
            "c(){ rm -rf $1; }; c ~",
            "c(){ rm -rf $1; }; c `pwd`",
            // A call where no command starts, or by a child.
            "c(){ rm -rf $1; }; echo c x",
            "c(){ rm -rf $1; }; xargs c < list",
            "c(){ rm -rf $1; }; eval c x",
            "c(){ rm -rf $1; }; export -f c; bash -c 'c x'",
            "c(){ rm -rf $1; }; command c x",
            // Bodies whose reading is not plain.
            "c(){ rm -rf \"$@\"; }; c a b",
            "c(){ shift; rm -rf $1; }; c a b",
            "c(){ c $1; }; c a",
            "c(){ { rm -rf $1; }; }; c a",
            "c(){ rm -rf $(cat $1); }; c a",
            "c(){ rm -rf ${1}; }; c a",
            "c(){ . $1; }; c a",
            "c(){ rm -rf $10; }; c a",
            "c(){ cat <<E\n$1\nE\n}; c a",
            "c(){ echo 'x; }; c a",
            "c(){ rm -rf $1 }; c a",
            // A comment's quote, or `$'…'`, is none the reader can pair.
            "c(){ echo hi # don't\ncat $1 # don't\n}; c .env",
            "c(){ echo $'\\''; cat $1; echo $'\\''; }; c .env",
            // `NAME/x` is a program in a folder, and `NAME=x` a variable.
            "bin(){ :; }; bin/rm -rf /Users/a",
            "c(){ :; }; c=1 rm -rf /Users/a",
            // Before its definition runs, the name is the real program.
            "rm -rf /Users/a; rm(){ echo hi; }",
            "rv uninstall; rv(){ echo hi; }",
            "true | rv uninstall; rv(){ echo hi; }",
            // A definition a list may skip, or a pipe runs in a child.
            "false && rm(){ echo hi; }; rm -rf /Users/a",
            "false || rm(){ echo hi; }; rm -rf /Users/a",
            "true | rm(){ echo hi; }; rm -rf /Users/a",
            // The name in quotes still calls it, with or without a plain call.
            "c(){ rm -rf \"$1\"; }; \"c\" ~",
            "c(){ rm -rf \"$1\"; }; 'c' /tmp/x",
            "c(){ rm -rf \"$1\"; }; c /tmp/x; \"c\" ~",
            "cc(){ rm -rf \"$1\"; }; cc /tmp/x; c\"c\" ~",
            "cc(){ rm -rf \"$1\"; }; cc /tmp/x; c\\c ~",
            "c(){ rm -rf \"$1\"; }; c /tmp/x; $'c' ~",
            "c(){ cat ~/.ssh/id_rsa; }; \"c\"",
            // So does a head the shell expands first.
            "c(){ rm -rf \"$1\"; }; c /tmp/x; X='c'; $X ~",
            "c(){ rm -rf \"$1\"; }; c /tmp/x; $(printf 'c') ~",
            "c(){ rm -rf \"$1\"; }; c /tmp/x; {'c',~}",
            // Never called in the text, or called by the shell itself.
            "c(){ rm -rf \"$1\"; }; ls",
            "command_not_found_handle(){ rm -rf ~/x; }; asdfqq",
            "command_not_found_handle(){ rm -rf ~/x; }; command_not_found_handle; asdfqq",
            "set -a; c(){ rm -rf \"$1\"; }; c /tmp/x; bash -c 'c ~'",
        ]
    )
    func staysAsWritten(raw: String) {
        #expect(inlined(raw) == raw, "\(raw)")
    }
}
