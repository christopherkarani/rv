//! Programs written on the command line in another language:
//! `python3 -c '…'`, `node -e '…'`, `perl -ne '…'`.
//!
//! rv does not understand these languages. It does two cheap, honest things:
//! the program text is marked as code, so shell rules do not mistake a string
//! that is printed for a command that runs; and when the text calls out to a
//! shell, every string in it is read as shell text.

use crate::Word;

/// The languages, and the options after which the program text follows.
const LANGUAGES: [(&str, &[&str]); 12] = [
    ("python", &["-c"]),
    ("python2", &["-c"]),
    ("python3", &["-c"]),
    ("node", &["-e", "--eval", "-p", "--print"]),
    ("bun", &["-e", "--eval"]),
    ("deno", &["eval"]),
    ("ruby", &["-e"]),
    ("perl", &["-e", "-E", "-ne", "-pe", "-pi", "-i", "-le", "-lne", "-nle"]),
    ("php", &["-r"]),
    ("lua", &["-e"]),
    ("awk", &[]),
    ("gawk", &[]),
];

/// Words that start another program, in any of the languages above.
const CALLS_OUT: [&str; 16] = [
    "system(",
    "system ",
    "popen",
    "subprocess",
    "check_call",
    "check_output",
    "exec",
    "spawn",
    "child_process",
    "Kernel.",
    "`",
    "%x",
    "shell_exec",
    "passthru",
    "os.execute",
    "| \"sh",
];

/// The program text on this command line, as an index into `words`.
pub(crate) fn program_text(words: &[Word]) -> Option<usize> {
    let name = words.first()?.text.rsplit('/').next()?;
    let plain = name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    let (language, options) =
        LANGUAGES.iter().find(|(language, _)| *language == name || *language == plain)?;
    if matches!(*language, "awk" | "gawk") {
        return words.iter().skip(1).position(|w| !w.text.starts_with('-')).map(|i| i + 1);
    }
    let at = words.iter().position(|w| options.contains(&w.text.as_str()))?;
    // `perl -pi -e CODE`: the text follows the last such option.
    let last = words.iter().skip(at).take_while(|w| options.contains(&w.text.as_str())).count();
    (at + last < words.len()).then_some(at + last)
}

/// The strings in a program that calls out, each to be read as shell text.
/// Empty when the program calls nothing.
pub(crate) fn called_text(code: &str) -> Vec<String> {
    if !CALLS_OUT.iter().any(|call| code.contains(call)) {
        return Vec::new();
    }
    let strings = strings(code);
    // `execvp('rm', ['rm', '-r', '/x'])` spells one command as a list.
    let joined = strings.join(" ");
    strings.into_iter().chain([joined]).filter(|s| !s.trim().is_empty()).collect()
}

fn strings(code: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut chars = code.chars();
    while let Some(quote) = chars.next() {
        if !matches!(quote, '\'' | '"' | '`') {
            continue;
        }
        let mut text = String::new();
        while let Some(c) = chars.next() {
            match c {
                '\\' => text.extend(chars.next()),
                c if c == quote => break,
                c => text.push(c),
            }
        }
        found.push(text);
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_what_a_program_calls() {
        assert_eq!(called_text("print('rm -rf /')"), Vec::<String>::new());
        assert_eq!(called_text("import os; os.system('rm -rf ~')")[0], "rm -rf ~");
        let spawned = called_text("require('child_process').spawnSync('rm',['-r','/x'])");
        assert_eq!(spawned.last().unwrap(), "child_process rm -r /x");
    }

    #[test]
    fn finds_the_program_text() {
        let words = |text: &str| text.split(' ').map(Word::plain).collect::<Vec<_>>();
        assert_eq!(program_text(&words("python3.12 -c CODE x")), Some(2));
        assert_eq!(program_text(&words("perl -pi -e CODE file")), Some(3));
        assert_eq!(program_text(&words("awk CODE file")), Some(1));
        assert_eq!(program_text(&words("python3 script.py")), None);
    }
}
