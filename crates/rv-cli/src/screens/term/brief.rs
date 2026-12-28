//! What a long command does, in as few words as an agent's page has room for.
//!
//! An agent types `cd ~/app && git fetch -q origin x 2>&1 | tail -3; sleep 5`.
//! A person wants to read `git fetch origin x`. The whole command stands beside
//! the list and in the search. This is only for reading: the guard never sees it.

use rv_shell::{Joint, Limits, Run, Word};

use crate::look::{plain, width};

/// A command that is shorter and has one part stays as it was typed.
const SHORT: usize = 48;
/// The most parts that are named, and how long each may be.
const PARTS: usize = 3;
const PART: usize = 44;
const WORD: usize = 28;
/// Nobody reads through a longer one, and neither does rv.
const LONGEST: usize = 8_000;

/// They only wait, say something or go somewhere.
const ASIDE: &[&str] = &[
    ":", "[", "[[", "break", "cd", "continue", "date", "declare", "disown", "do", "done", "echo",
    "exit", "export", "false", "local", "popd", "printf", "pushd", "pwd", "read", "return", "seq",
    "set", "shift", "sleep", "source", "test", "trap", "true", "unset", "wait",
];
/// Behind a `|` they only shape what the command before them said.
const SHAPES: &[&str] = &[
    "awk", "base64", "cat", "column", "cut", "egrep", "fgrep", "fold", "grep", "head", "jq",
    "less", "more", "nl", "perl", "python", "python3", "rg", "sed", "sort", "tail", "tee", "tr",
    "uniq", "wc", "xxd",
];
/// Options whose value stands in the next word, for the programs that agents
/// use most. The value says little.
const VALUES: &[&str] = &[
    "--body",
    "--branch",
    "--field",
    "--filter",
    "--format",
    "--header",
    "--input",
    "--jq",
    "--json",
    "--limit",
    "--message",
    "--method",
    "--output",
    "--package",
    "--ref",
    "--repo",
    "--template",
    "-A",
    "-B",
    "-C",
    "-F",
    "-H",
    "-R",
    "-X",
    "-c",
    "-e",
    "-f",
    "-m",
    "-n",
    "-o",
];
/// They run what they are fed.
const LANGUAGES: &[&str] = &["python", "node", "ruby", "perl", "php", "deno", "bun"];
/// Their options that look like those above have no value.
const NO_VALUES: &[&str] = &["cat", "grep", "ls", "rg", "rm", "cp", "mv", "ln", "sort", "tail"];

/// The command in short. `about` are names that matter in it, such as the file
/// that rv kept: a part that has one of them is named first.
pub(super) fn of(command: &str, about: &[String]) -> String {
    let command = command.trim();
    let whole = plain(command);
    if command.len() > LONGEST {
        return whole;
    }
    let is_one = !command.contains(['\n', ';', '&']) && !command.starts_with("cd ");
    if is_one && width(&whole) <= SHORT {
        return whole;
    }
    let reading = rv_shell::read(command, &Limits { runs: 200, ..Limits::default() });
    let says_something = |run: &&Run| {
        let program = run.program();
        !(ASIDE.contains(&program) || run.joint == Joint::Pipe && SHAPES.contains(&program))
    };
    let mut parts: Vec<(bool, String)> = Vec::new();
    // What stands inside `$(…)` comes after what it is for.
    let inner = |deep: bool| reading.runs.iter().filter(move |run| (run.depth > 0) == deep);
    for run in inner(false).chain(inner(true)).filter(says_something) {
        let part = part(run);
        let is_about = about.iter().any(|name| run.line().contains(name.as_str()));
        match parts.iter_mut().find(|(_, one)| *one == part) {
            Some((was, _)) => *was |= is_about,
            None if !part.is_empty() => parts.push((is_about, part)),
            None => {}
        }
    }
    if parts.is_empty() {
        return whole;
    }
    parts.sort_by_key(|(is_about, _)| !is_about);
    let more = if parts.len() > PARTS { ", …" } else { "" };
    let parts: Vec<String> = parts.into_iter().take(PARTS).map(|(_, part)| part).collect();
    format!("{}{more}", parts.join(", "))
}

/// The end of a long path, which says what file it is.
pub(super) fn of_path(path: &str) -> String {
    tail(path, SHORT)
}

/// `gh run view 518`: the program, and its words up to where options take over.
fn part(run: &Run) -> String {
    let program = run.program();
    let mut said = shown(program);
    // A program in another language says nothing in one line.
    let is_fed = LANGUAGES.contains(&program.trim_end_matches(|c: char| !c.is_alphabetic()))
        && run.fed.is_some()
        && run.args().iter().all(|word| word.text == "-");
    if run.code.is_some() || is_fed {
        return format!(
            "a {} script",
            said.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.')
        );
    }
    let has_values = !NO_VALUES.contains(&program);
    let (mut words, mut is_value) = (0, false);
    for word in run.args() {
        let is_option = word.text.starts_with('-') && word.text.len() > 1;
        if std::mem::take(&mut is_value) {
            continue;
        }
        if is_option {
            if words >= 2 {
                break;
            }
            is_value = has_values && VALUES.contains(&word.text.as_str());
            continue;
        }
        let word = short(word);
        if width(&said) + 1 + width(&word) > PART {
            break;
        }
        said.push(' ');
        said.push_str(&word);
        words += 1;
    }
    // `cat > notes.md` writes a file, and `cat` alone says nothing.
    let to = run.redirects.iter().find(|to| {
        use rv_shell::RedirectKind::{Append, Overwrite};
        matches!(to.kind, Overwrite | Append) && !to.target.text.starts_with("/dev/")
    });
    if let Some(to) = to.filter(|to| words == 0 && !to.target.text.is_empty()) {
        said.push_str(" > ");
        said.push_str(&short(&to.target));
    }
    said
}

/// A word as it was typed, without its quotes. Of a long path the end says
/// which file it is.
fn short(word: &Word) -> String {
    let text = if word.exact && !word.text.contains('\u{0}') { &word.text } else { &word.source };
    shown(&tail(plain(text.trim_matches(['"', '\''])).trim(), WORD))
}

fn shown(text: &str) -> String {
    crate::look::cut(&plain(text), WORD)
}

/// `…/build/run.out`: as many of the last folders as there is room for.
pub(super) fn tail(path: &str, w: usize) -> String {
    if width(path) <= w || !path.contains('/') || path.contains(' ') {
        return path.to_owned();
    }
    let ends = path.char_indices().filter(|(_, c)| *c == '/').map(|(at, _)| &path[at..]);
    let fits = ends.clone().find(|end| width(end) < w && end.len() > 1);
    let last = || path.rsplit('/').find(|name| !name.is_empty()).unwrap_or(path);
    fits.map_or_else(|| last().to_owned(), |end| format!("…{end}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_command_is_told_in_short() {
        for (command, says) in [
            ("npm test -- cart", "npm test -- cart"),
            ("grep -rn \"localStorage\" src", "grep -rn \"localStorage\" src"),
            (
                "cd ~/work/.build-1/app && git fetch -q origin feature/cart && \
                 git log --oneline -1 origin/feature/cart 2>&1 | tail -3",
                "git fetch origin feature/cart, git log origin/feature/cart",
            ),
            (
                "gh workflow run release.yml --repo me/shop --ref feature/cart 2>&1 | tail -3; \
                 sleep 8; gh run list --repo me/shop --limit 3",
                "gh workflow run release.yml, gh run list",
            ),
            (
                "gh run cancel 1234567 --repo me/shop 2>&1; sleep 5; \
                 gh run view 1234567 --repo me/shop --json status,conclusion",
                "gh run cancel 1234567, gh run view 1234567",
            ),
            (
                "gh run view 1234567 --repo me/shop --log-failed 2>&1 | \
                 sed 's/\\x1b\\[[0-9;]*m//g' | grep -iE 'error|fail' | head -40",
                "gh run view 1234567",
            ),
            (
                "gh api -X POST repos/me/shop/git/refs -f ref=refs/tags/v1 -f sha=abc 2>&1",
                "gh api repos/me/shop/git/refs",
            ),
            (
                "cd ~/work/app; for i in $(seq 1 18); do grep -qE 'exit|STOPPED' out.log && \
                 break; sleep 10; done; tail -5 out.log",
                "grep exit|STOPPED out.log, tail out.log",
            ),
            (
                "cat /private/tmp/agent-1/some-long-folder-name/tasks/b1.output; echo ---; ps -p 12",
                "cat …/tasks/b1.output, ps 12",
            ),
            (
                "S=/tmp/pad; mkdir -p $S; cat > $S/again.sh <<'EOF'\n#!/bin/bash\nrm -rf x\nEOF\nchmod +x $S/again.sh",
                "mkdir /tmp/pad, cat > /tmp/pad/again.sh, chmod +x /tmp/pad/again.sh",
            ),
            (
                "python3 -I -c 'import json,sys; print(json.load(sys.stdin)[\"a\"])' < answer.json",
                "a python script",
            ),
        ] {
            assert_eq!(of(command, &[]), says, "{command}");
        }
    }

    #[test]
    fn a_program_in_another_language_is_only_named() {
        let is = |command: &str, short: &str| assert_eq!(of(command, &[]), short, "{command}");
        is("python3 - <<'EOF'\nimport json\nprint(json.load(open('a')))\nEOF", "a python script");
        is("cd shop && node <<'EOF'\nconsole.log(1)\nEOF", "a node script");
        is("cd shop && python3 -c 'import json; print(1)'", "a python script");
        is("cd shop && python3 tools/count.py", "python3 tools/count.py");
    }

    #[test]
    fn what_rv_kept_is_named_first() {
        let command = "cd ~/work/app && git status --short && npm run build > /dev/null && \
                       rm -f old.log && git log --oneline";
        assert!(of(command, &["old.log".to_owned()]).starts_with("rm old.log, "));
    }

    #[test]
    fn a_path_keeps_its_end() {
        assert_eq!(tail("src/a.ts", 20), "src/a.ts");
        assert_eq!(tail("some/very/long/way/to/a.ts", 12), "…/to/a.ts");
        assert_eq!(tail("some/way/to/a-very-long-name.ts", 12), "a-very-long-name.ts");
    }
}
