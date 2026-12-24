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
