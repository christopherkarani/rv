//! Whether a script of the project runs the text that it is given.
//!
//! `python3 judge.py 'rm -rf ~'` mostly looks at the text: it is a test, or a
//! tool that is being built. But `judge.py` may also hand it to a shell, and
//! then it is a command like any other. rv looks into the file for the words
//! with which a script does that.

use std::fs::File;
use std::io::Read as _;
use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Reading;

use crate::{Around, places};

const MOST_BYTES: u64 = 256 * 1024;

/// Whether one of the project's scripts is given a text and may run it.
pub(crate) fn run_texts(reading: &Reading, text: &str, call: &ToolCall, around: &Around) -> bool {
    reading.runs.iter().any(|run| {
        let Some(file) = run.own_file() else { return false };
        let place = places::of_word(file, run, call, around);
        match place.as_deref().and_then(content) {
            Some(script) => hands_on(&script, file),
            // The same command may write it first.
            None => hands_on(text, file),
        }
    })
}

/// The text of a script. None for a program that was compiled, and for a file
/// that is not there.
fn content(place: &Path) -> Option<String> {
    // Asked before it is opened: opening a pipe would wait for its writer.
    if !place.metadata().is_ok_and(|it| it.is_file()) {
        return None;
    }
    let mut bytes = Vec::new();
    File::open(place).ok()?.take(MOST_BYTES).read_to_end(&mut bytes).ok()?;
    let is_text = !bytes.contains(&0);
    Some(if is_text { String::from_utf8_lossy(&bytes).into_owned() } else { String::new() })
}

/// Whether a script has words in it with which it runs a text.
fn hands_on(script: &str, file: &str) -> bool {
    const RUNS: [&str; 23] = [
        "popen(",
        "shell=True",
        "shell = True",
        "shell: true",
        "shell:true",
        "execSync",
        "exec_module",
        "'-c'",
        "\"-c\"",
        "'-lc'",
        "\"-lc\"",
        "shell_exec",
        "passthru",
        "create_subprocess_shell",
        "getoutput",
        "getstatusoutput",
        "execa",
        "Bun.$",
        "{$}",
        "{ $ }",
        "%x",
        "`#{",
        "Open3",
    ];
    // `subprocess.run(shlex.split(text))` runs it as well. Only what cuts at
    // spaces makes a command of a text: `size.split("x")` does not.
    let splits = || {
        [
            "shlex.split(",
            ".split()",
            ".split(None",
            ".split(' ')",
            ".split(\" \")",
            ".split(/ ",
            ".split(/\\s",
        ]
        .iter()
        .any(|word| script.contains(word))
            && ["subprocess", "os.exec", "spawn"].iter().any(|word| script.contains(word))
    };
    let first = script.lines().next().unwrap_or("");
    let is_ruby = file.ends_with(".rb") || first.contains("ruby") || first.contains("perl");
    let is_shell = [".sh", ".bash", ".zsh"].iter().any(|end| file.ends_with(end))
        || first.starts_with("#!") && first.contains("sh");
    RUNS.iter().any(|word| script.contains(word))
        || calls(script, "system", is_ruby)
        || calls(script, "eval", is_ruby)
        || calls(script, "exec", is_ruby)
        || splits()
        || is_shell && shell_hands_on(script)
}

/// Whether a function of this name is called by itself or on a module that
/// starts programs: `exec(text)`, `os.system(text)`, and not `regex.exec(text)`.
fn calls(script: &str, name: &str, is_ruby: bool) -> bool {
    script.match_indices(name).any(|(at, _)| {
        let before = script.get(..at).unwrap_or("");
        let after = script.get(at + name.len()..).unwrap_or("");
        let is_word = !before.ends_with(|c: char| c.is_alphanumeric() || c == '_');
        let is_call = after.starts_with('(') || is_ruby && after.starts_with([' ', '"', '\'']);
        let of_other = before.ends_with('.')
            && !["os.", "Kernel.", "child_process.", "cp."].iter().any(|of| before.ends_with(of));
        is_word && is_call && !of_other
    })
}

/// `"$@"`, `eval "$1"` and `sh -c "$1"` in a shell script.
fn shell_hands_on(script: &str) -> bool {
    let takes = ["$@", "$*", "$1", "${1", "${@", "$cmd", "$CMD", "$command"];
    script.lines().any(|line| {
        let line = line.trim_start();
        let line = line.split(['&', '|', ';', '(', '{']).map(str::trim_start);
        line.into_iter().any(|part| {
            let mut words = part.split_whitespace().skip_while(|word| {
                matches!(*word, "exec" | "time" | "sudo" | "then" | "do" | "!" | "command" | "env")
            });
            let first = words.next().unwrap_or("").trim_start_matches('"');
            let given = takes.iter().any(|name| first.starts_with(name));
            let runs = matches!(first, "eval" | "sh" | "bash" | "zsh" | "ssh" | "xargs");
            given || runs && takes.iter().any(|name| part.contains(name))
        })
    })
}
