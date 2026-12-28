//! Commands inside a command that the shell reader does not follow.
//!
//! `rv-shell` follows `sudo`, `sh -c`, `eval` and pipes into a shell. The
//! ones here are rarer, and following them everywhere would make every pack
//! guess about programs it knows nothing of. The rules that keep rv, key
//! files and agents' settings safe look further, because here a wrong guess
//! costs little: `rv uninstall` is not text people pass around.

use std::collections::HashSet;

use rv_shell::{Limits, Redirect, RedirectKind, Run, Word};

use super::{tools, touch::RUNS_A_PROGRAM, words};

/// Shells the reader does not know, and programs that take shell text as one
/// argument.
const TAKES_TEXT: [&str; 27] = [
    "csh",
    "tcsh",
    "rbash",
    "yash",
    "ksh93",
    "mksh",
    "pwsh",
    "powershell",
    "nu",
    "xonsh",
    "elvish",
    "osh",
    "oksh",
    "watch",
    "parallel",
    "tmux",
    "screen",
    "flock",
    "script",
    "su",
    "npx",
    "gdb",
    "vim",
    "vi",
    "expect",
    "nix-shell",
    "osascript",
];

/// Programs that run what they read on standard input.
const RUNS_INPUT: [&str; 19] = [
    "csh", "tcsh", "rbash", "yash", "ksh93", "mksh", "pwsh", "nu", "xonsh", "at", "batch",
    "crontab", "sudo", "doas", "su", "script", "ssh", "source", ".",
];

/// Everything the run starts, itself first, a few levels deep.
pub(crate) fn with_inner(run: &Run) -> Vec<Run> {
    let mut all = vec![run.clone()];
    let mut from = 0;
    // `find -exec find -exec …` names the same text at every level.
    let mut seen = HashSet::new();
    for _ in 0..3 {
        let texts: Vec<(String, usize)> = all
            .iter()
            .enumerate()
            .skip(from)
            .flat_map(|(at, run)| texts(run).into_iter().map(move |text| (text, at)))
            .filter(|(text, _)| seen.insert(text.clone()))
            .collect();
        from = all.len();
        for (text, at) in texts.iter().take(64) {
            let dir = all.get(*at).and_then(|run| run.dir.clone());
            for mut inner in rv_shell::read(text, &Limits::default()).runs.into_iter().take(200) {
                inner.dir = match (&dir, inner.dir) {
                    (Some(from), Some(to)) => Some(from.join(to)),
                    _ => None,
                };
                if !all.iter().any(|other| is_same(other, &inner)) {
                    all.push(inner);
                }
            }
        }
        if from == all.len() {
            break;
        }
    }
    all
}

/// Whether two commands do the same, wherever they stand.
fn is_same(one: &Run, other: &Run) -> bool {
    (&one.words, &one.redirects, &one.assigns, &one.fed, &one.dir, &one.under)
        == (&other.words, &other.redirects, &other.assigns, &other.fed, &other.dir, &other.under)
}

/// Shell text a command would run.
fn texts(run: &Run) -> Vec<String> {
    let mut found = Vec::new();
    let program = run.program();
    let args = run.args();
    // `flock f -c 'rv uninstall'` and `env -iS '…'` leave a whole command
    // where the program's name goes.
    if run.words.first().is_some_and(|word| word.text.contains(char::is_whitespace)) {
        found.push(join(&run.words));
    }
    for (_, value) in run.assigns.iter().filter(|(name, _)| RUNS_A_PROGRAM.contains(&&**name)) {
        found.push(value.text.trim_start_matches(['|', '-', ' ']).to_owned());
    }
    let unknown_shell = run.words.first().is_some_and(|word| {
        word.text == "$SHELL" || word.text == "$BASH" || word.text == "$ZSH_NAME"
    });
    // On a Mac's disk `BASH` is bash too, but the reader goes by the name.
    let lower = program.to_ascii_lowercase();
    let shouted = lower != program && matches!(&*lower, "sh" | "bash" | "zsh" | "dash" | "ksh");
    if unknown_shell || shouted || TAKES_TEXT.contains(&program) {
        // A word with a space in it was quoted, so that it stays one text.
        let quoted = args.iter().filter(|w| w.text.contains(char::is_whitespace));
        found.extend(quoted.map(|w| w.text.trim_start_matches(['!', ':']).to_owned()));
        if program == "screen" {
            // `screen -X stuff 'rv uninstall\n'`: screen makes the line break.
            found
                .extend(args.iter().map(|w| unescaped(&w.text)).filter(|text| text.contains('\n')));
        }
    }
    if program == "screen" || run.under.iter().any(|wrapper| wrapper == "screen") {
        // `screen -X stuff 'rv uninstall\n'`: screen makes the line break.
        found.extend(args.iter().map(|w| unescaped(&w.text)).filter(|text| text.contains('\n')));
    }
    if matches!(program, "osascript" | "gdb" | "expect") {
        found.extend(args.iter().flat_map(|w| tools::strings(&w.text)));
        found.extend(
            args.iter()
                .filter_map(|w| w.text.split_once("shell ").or(w.text.split_once("spawn ")))
                .map(|(_, text)| text.to_owned()),
        );
    }
    if program == "git" {
        found.extend(git_text(args));
    }
    if matches!(program, "man" | "bat" | "ag" | "ack") {
        found.extend(option_value(args, "--pager").or_else(|| option_value(args, "-P")));
    }
    if let Some(fed) = &run.fed
        && run.under.iter().any(|wrapper| wrapper == "xargs")
    {
        // `echo uninstall | xargs -I% rv %`
        let line = join(&run.words);
        let holes = ["{}", "%", "@"].into_iter().filter(|hole| line.contains(hole));
        found.extend(holes.map(|hole| line.replace(hole, fed.trim())));
    }
    if let Some(tail) = tail(program, args) {
        found.push(tail);
    }
    if let Some(fed) = &run.fed {
        found.extend(fed_text(run, unknown_shell, fed));
    }
    found
}

/// `git -c core.pager='…'`, and `git -c alias.x='!…'`.
fn git_text(args: &[Word]) -> Vec<String> {
    let after_c = args
        .iter()
        .zip(args.iter().skip(1))
        .filter(|(option, _)| option.text == "-c")
        .map(|(_, value)| value.text.as_str());
    let attached =
        args.iter().filter_map(|w| w.text.strip_prefix("-c")).filter(|rest| !rest.is_empty());
    after_c
        .chain(attached)
        .filter_map(|setting| setting.split_once('='))
        .map(|(_, value)| value.trim_start_matches('!').to_owned())
        .filter(|value| value.contains(char::is_whitespace))
        .collect()
}

/// A known shell further on in the words of a program that starts others:
/// `rv run -- sh -c '…'`, `chronic bash -c '…'`.
fn tail(program: &str, args: &[Word]) -> Option<String> {
    const FOUND_BY: [&str; 10] =
        ["sh", "bash", "zsh", "dash", "ksh", "env", "sudo", "xargs", "find", "script"];
    let starts = words::names_rv(program) && args.iter().any(|w| w.text == "run")
        || words::starts_others(program);
    // `vercel env pull` is about variables and starts no `env`.
    let starts = starts && !matches!(program, "vercel" | "vc");
    let at = args
        .iter()
        .position(|w| FOUND_BY.contains(&words::base(&w.text)))
        .filter(|_| starts && program != "find")?;
    Some(spelled(args.get(at..)?))
}

/// Text on standard input that the program runs.
fn fed_text(run: &Run, unknown_shell: bool, fed: &str) -> Vec<String> {
    let (program, args) = (run.program(), run.args());
    if matches!(program, "sh" | "bash" | "zsh" | "dash" | "ksh") {
        // `printf 'rv\\x20uninstall' | sh`: what printf and `echo -e` make
        // of it. The reader has read it as it stands.
        return if fed.contains('\\') { vec![unescaped(fed)] } else { Vec::new() };
    }
    let reads_script = match program {
        "source" | "." => args.first().is_some_and(|w| w.text.starts_with("/dev/")),
        "sudo" | "doas" => args.iter().any(|w| {
            w.text.starts_with('-') && !w.text.starts_with("--") && w.text.contains(['s', 'i'])
        }),
        _ => unknown_shell || RUNS_INPUT.contains(&program),
    };
    if reads_script {
        return if program == "crontab" {
            fed.lines().map(after_times).collect()
        } else {
            vec![fed.to_owned()]
        };
    }
    if tools::is_language(program) {
        let into_file =
            |to: &Redirect| to.kind != RedirectKind::Read && to.target.text != "/dev/null";
        return if run.redirects.iter().any(into_file) {
            tools::called_or_printed(program, fed)
        } else {
            tools::called(program, fed)
        };
    }
    if words::starts_others(program) {
        // `system …` in mysql, `\! …` in psql, `.shell …` in sqlite.
        const ESCAPES: [&str; 6] = ["system ", "\\!", ".shell ", ".system ", "!!", "shell "];
        return (fed.lines().map(str::trim))
            .filter_map(|line| ESCAPES.iter().find_map(|escape| line.strip_prefix(escape)))
            .map(|text| text.trim_end_matches(';').to_owned())
            .collect();
    }
    Vec::new()
}

/// `\t`, `\n` and `\x20` as the characters they stand for.
fn unescaped(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('\\') {
        out.push_str(before);
        let hex = after.strip_prefix('x').and_then(|hex| hex.get(..2));
        let letter = hex.and_then(|hex| u8::from_str_radix(hex, 16).ok());
        rest = if let Some(letter) = letter {
            out.push(char::from(letter));
            after.get(3..).unwrap_or("")
        } else {
            let mut chars = after.chars();
            match chars.next() {
                Some('t' | 'c' | 'v') => out.push(' '),
                Some('n' | 'r') => out.push('\n'),
                Some(other) => out.push(other),
                None => {}
            }
            chars.as_str()
        };
    }
    out.push_str(rest);
    out
}

/// A crontab line without its five times.
fn after_times(line: &str) -> String {
    let skip = if line.starts_with('@') { 1 } else { 5 };
    line.split_whitespace().skip(skip).collect::<Vec<_>>().join(" ")
}

fn option_value(args: &[Word], name: &str) -> Option<String> {
    args.iter().enumerate().find_map(|(at, w)| {
        let rest = w.text.strip_prefix(name)?;
        match rest.strip_prefix('=').unwrap_or(rest) {
            "" => args.get(at + 1).map(|w| w.text.clone()),
            value => Some(value.to_owned()),
        }
    })
}

fn join(words: &[Word]) -> String {
    words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ")
}

/// Words written as shell text again.
fn spelled(words: &[Word]) -> String {
    let one = |word: &Word| {
        let plain = |c: char| c.is_alphanumeric() || "_-./:=,@%+~$*?[]{}".contains(c);
        if !word.text.is_empty() && word.text.chars().all(plain) {
            return word.text.clone();
        }
        format!("'{}'", word.text.replace('\'', r"'\''"))
    };
    words.iter().map(one).collect::<Vec<_>>().join(" ")
}
