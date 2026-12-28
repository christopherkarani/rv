//! What the reader finds in ordinary and awkward commands.

#![allow(missing_docs, clippy::unwrap_used, clippy::indexing_slicing)]

use rv_shell::{Limits, Unread, read};

fn lines(text: &str) -> Vec<String> {
    read(text, &Limits::default()).runs.iter().map(rv_shell::Run::line).collect()
}

#[test]
fn wrappers_are_peeled() {
    for text in [
        "rm -rf ~",
        "sudo -u root rm -rf ~",
        "sudo -uroot -- rm -rf ~",
        "env A=1 -u B timeout -k 5 10 nice -n 5 /bin/rm -rf ~",
        "nohup command r\"m\" -rf ~",
    ] {
        assert_eq!(lines(text), ["rm -rf ~"], "{text}");
    }
}

#[test]
fn text_inside_text_is_read() {
    for text in [
        "bash -lc 'rm -rf ~'",
        "eval \"rm -rf ~\"",
        "echo 'rm -rf ~' | sh",
        "sh <<EOF\nrm -rf ~\nEOF",
        "sh <<< 'rm -rf ~'",
        "ssh -p 22 host 'rm -rf ~'",
        "echo $(rm -rf ~)",
        "echo `rm -rf ~`",
        "echo \"$(rm -rf ~)\"",
        "cat <<EOF\n$(rm -rf ~)\nEOF",
        "bash <(echo 'rm -rf ~')",
        "X=rm; $X -rf ~",
        "f() { rm -rf ~; }; f",
        "if true; then rm -rf ~; fi",
        "for d in ~; do rm -rf $d; done",
        "echo ~ | xargs rm -rf",
        "find ~ -exec rm -rf {} \\;",
        "trap 'rm -rf ~' EXIT",
    ] {
        assert!(lines(text).contains(&"rm -rf ~".to_owned()), "{text}: {:?}", lines(text));
    }
}

/// What a script, a group or a function finds on its input is what the
/// command around it was given.
#[test]
fn input_reaches_the_shell_that_reads_it() {
    for text in [
        "ssh host bash <<EOF\nrm -rf ~\nEOF",
        "ssh host 'cd x && sudo bash -s' <<EOF\nrm -rf ~\nEOF",
        "echo 'rm -rf ~' | ssh host bash",
        "echo 'rm -rf ~' | { bash; }",
        "(sh) <<< 'rm -rf ~'",
        "f() { sh; }; echo 'rm -rf ~' | f",
        "echo 'rm -rf ~' | $SHELL",
        "echo 'rm -rf ~' | sudo \"${SHELL}\"",
    ] {
        assert!(lines(text).contains(&"rm -rf ~".to_owned()), "{text}: {:?}", lines(text));
    }
    for text in [
        "echo 'rm -rf ~' | ssh host cat",
        "echo 'rm -rf ~' | ssh host 'bash < x'",
        "echo 'rm -rf ~' | (echo; ls | sh)",
        "echo 'rm -rf ~' | wc -l; sh",
    ] {
        assert!(!lines(text).contains(&"rm -rf ~".to_owned()), "{text}: {:?}", lines(text));
    }
}

/// A file that the text writes is known by where it is, not by its name.
#[test]
fn a_file_that_was_just_written_is_read() {
    for text in [
        "echo 'rm -rf ~' > a; sh ./a",
        "echo 'rm -rf ~' > ./x/../a; chmod +x a; ./a",
        "echo 'rm -rf ~' > /tmp/a; cd /tmp; sh a",
        "cd x && echo 'rm -rf ~' > a; cd ..; sh x/a",
        "echo 'rm -rf ~' | tee a; sh a",
        "echo 'rm -rf ~' > a; echo ls >> a; sh a",
        "printf '#!/bin/sh\nrm -rf ~\n' > a; ./a",
        "(echo 'rm -rf ~' > a); sh < a",
        "echo 'rm -rf ~' > a; cat a | sh",
        "echo 'rm -rf ~' > \"$X\"; sh \"$X\"",
    ] {
        assert!(lines(text).contains(&"rm -rf ~".to_owned()), "{text}: {:?}", lines(text));
    }
    for text in [
        "echo 'rm -rf ~' > a; cat a",
        "echo 'rm -rf ~' > a; cd x; sh a",
        "echo 'rm -rf ~' > a; echo ls > a; sh a",
        "printf '#!/usr/bin/env python3\nrm -rf ~\n' > a; ./a",
    ] {
        assert!(!lines(text).contains(&"rm -rf ~".to_owned()), "{text}: {:?}", lines(text));
    }
}

#[test]
fn quoted_text_stays_one_argument() {
    assert_eq!(lines("git commit -m 'rm -rf ~; done'"), ["git commit -m 'rm -rf ~; done'"]);
}

#[test]
fn cd_moves_the_commands_after_it() {
    let reading = read("cd build && rm -rf x; (cd /tmp; ls); pwd", &Limits::default());
    let dirs: Vec<_> =
        reading.runs.iter().map(|r| r.dir.as_ref().unwrap().display().to_string()).collect();
    assert_eq!(dirs, ["", "build", "build", "/tmp", "build"]);
}

#[test]
fn values_are_split_as_the_shell_does() {
    for (text, expected) in [
        ("IFS=, ; X=a,b; rm $X", "rm a b"),
        ("X='a b'; IFS=,; rm $X", "rm 'a b'"),
        ("X='a b'; rm $X", "rm a b"),
        ("X=a,b; rm $X", "rm a,b"),
        ("X='a b'; IFS= read -r l; rm $X", "rm a b"),
        ("cd /tmp; cd a; rm $OLDPWD/x ~-/y", "rm /tmp/x /tmp/y"),
    ] {
        assert_eq!(lines(text).last().map(String::as_str), Some(expected), "{text}");
    }
    let each = "wipe() { for f; do rm $f; done; }; wipe a b";
    assert_eq!(lines(each), ["rm a", "rm b", "wipe a b"]);
}

#[test]
fn broken_text_is_cut_and_reported() {
    let reading = read("if then ( rm -rf ~", &Limits::default());
    assert_eq!(reading.unread, [Unread::BadSyntax]);
    assert!(reading.runs.iter().any(|r| r.line() == "rm -rf ~"));
}

#[test]
fn deep_nesting_gives_up() {
    let deep = "( ".repeat(3_000) + "ls" + &" )".repeat(3_000);
    assert!(read(&deep, &Limits::default()).gave_up);
    let unclosed = "( ".repeat(3_000);
    assert!(!read(&unclosed, &Limits::default()).gave_up);
}

#[test]
fn what_xargs_hands_over_is_shown_as_unknown() {
    let args = |text: &str| {
        let reading = read(text, &Limits::default());
        let is_last = |run: &&rv_shell::Run| ["docker", "rm"].contains(&run.program());
        reading.runs.iter().rfind(is_last).unwrap().args().to_vec()
    };
    let unknown = args("docker ps -aq | xargs docker rm");
    assert!(unknown[1].is_unknown() && unknown[1].source == "$(docker ps -aq)", "{unknown:?}");
    assert!(args("xargs -I{} sh -c 'rm {}' < list")[0].is_unknown());
    assert_eq!(args("find build -name '*.o' | xargs rm")[0].text, "build/…");
    assert_eq!(args("echo a | xargs rm")[0].text, "a");
    let all = |text: &str| args(text).into_iter().map(|word| word.text).collect::<Vec<_>>();
    assert_eq!(all("printf 'a\\0b c\\0' | xargs -0 rm"), ["a", "b c"]);
    assert_eq!(all("printf '%s\\0' a 'b c' | xargs -0 rm"), ["a", "b c"]);
    assert_eq!(all("printf '%s\\n' a b | xargs rm"), ["a", "b"]);
}

/// A variable holds for the commands after it, as far as its shell goes.
#[test]
fn what_a_variable_was_given_is_known_later() {
    let at = |text: &str| {
        let known = |name: &str| matches!(name, "ls" | "make");
        let reading = read(text, &Limits { known, ..Limits::default() });
        let at = reading.runs.iter().rposition(|run| run.program() == "make").unwrap();
        reading.given(at, "X").map(|word| (word.text.clone(), word.exact))
    };
    let is = |text: &str| Some((text.to_owned(), true));
    assert_eq!(at("X=1; make"), is("1"));
    assert_eq!(at("export X=1; X=2; make"), is("2"));
    assert_eq!(at("export X=1; unset X; make"), is(""));
    assert_eq!(at("X=1 sh -c 'cd a; make'"), is("1"));
    assert_eq!(at("X=1; (X=2; make)"), is("2"));
    assert_eq!(at("X=1; (X=2; ls); make"), is("1"));
    assert_eq!(at("X=1; (X=2); make"), is("1"));
    assert_eq!(at("X=1; echo $(X=2; ls) | cat; make"), is("1"));
    assert_eq!(at("X=1 ls; make"), None);
    assert_eq!(at("make; X=1; ls"), None);
    assert_eq!(at("export X=$Y; make"), Some(("$…".to_owned(), false)));
    // Words of a program that rv does not know may be commands, or not.
    assert_eq!(at("foo 'X=1; some words; ls'; X=3; foo 'ls; X=4; make'"), is("4"));
}

#[test]
fn a_git_alias_runs_when_it_is_called() {
    assert_eq!(
        lines("git config --global alias.x 'reset --hard'"),
        ["git config --global alias.x 'reset --hard'"]
    );
    let both = "git config alias.x 'reset --hard' && git -C app x HEAD~1";
    assert!(lines(both).contains(&"git reset --hard HEAD~1".to_owned()));
    assert_eq!(lines("git config alias.log 'log --graph'; git log").len(), 2);
}

#[test]
fn a_fork_bomb_is_told_from_other_recursion() {
    let is_bomb = |text: &str| read(text, &Limits::default()).fork_bomb;
    for text in [
        ":(){ :|:& };:",
        ":() { : | : & }; :",
        "bomb() { bomb | bomb & }; bomb",
        "f(){ f & f; }; f",
        "f(){ if true; then f | f; fi; }",
        "bash -c ':(){ :|:& };:'",
        "echo ':(){ :|:& };:' | sh",
        "function f { f | f & }; f",
    ] {
        assert!(is_bomb(text), "{text}");
    }
    for text in [
        "echo ':(){ :|:& };:'",
        "git commit -m ':(){ :|:& };:'",
        "f(){ f; }; f",
        "retry(){ sleep 1; retry; }; retry &",
        "walk(){ for f in $1/*; do walk $f & walk $f/x | cat; done; }; walk .",
        "fib(){ echo $(($(fib $(($1-1))) + $(fib $(($1-2))))); }; fib 5",
    ] {
        assert!(!is_bomb(text), "{text}");
    }
}
