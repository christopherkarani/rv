//! Wrappers: programs whose job is to run another program.
//!
//! `sudo -u bob env A=1 timeout 5 rm -rf x` is `rm -rf x`. Each entry says
//! which options take a value, so the real program's name is found and not an
//! option's value.

use crate::Word;

/// A command with its wrappers taken off.
#[derive(Default)]
pub(crate) struct Peeled {
    /// The real program and its arguments.
    pub(crate) words: Vec<Word>,
    /// Shell text the command runs: `sh -c TEXT`, `eval TEXT`.
    pub(crate) scripts: Vec<String>,
    /// More commands it runs besides itself: `find … -exec rm {} \;`.
    pub(crate) also: Vec<Vec<Word>>,
    /// Variables set by `env` or `sudo`.
    pub(crate) assigns: Vec<(String, Word)>,
    /// The wrappers, outermost first.
    pub(crate) under: Vec<String>,
    /// A shell with nothing to run but its input: `… | sh`.
    pub(crate) reads_script_from_stdin: bool,
}

struct Wrapper {
    name: &'static str,
    /// Short options that take the next word, as single letters.
    short: &'static str,
    /// Long options that take the next word when not written with `=`.
    long: &'static [&'static str],
    /// Words between the options and the program: `timeout 5 cmd`.
    skip: usize,
}

const fn wrapper(
    name: &'static str,
    short: &'static str,
    long: &'static [&'static str],
    skip: usize,
) -> Wrapper {
    Wrapper { name, short, long, skip }
}

const WRAPPERS: &[Wrapper] = &[
    wrapper(
        "sudo",
        "ughpCcrtTUDR",
        &["--user", "--group", "--host", "--prompt", "--role", "--type", "--chdir", "--chroot"],
        0,
    ),
    wrapper("doas", "uC", &[], 0),
    wrapper("env", "uCP", &["--unset", "--chdir"], 0),
    wrapper("nohup", "", &[], 0),
    wrapper("time", "fo", &["--format", "--output"], 0),
    wrapper("gtime", "fo", &["--format", "--output"], 0),
    wrapper("timeout", "ks", &["--kill-after", "--signal"], 1),
    wrapper("gtimeout", "ks", &["--kill-after", "--signal"], 1),
    wrapper("nice", "n", &["--adjustment"], 0),
    wrapper("ionice", "cnpPu", &["--class", "--classdata"], 0),
    wrapper("stdbuf", "ioe", &["--input", "--output", "--error"], 0),
    wrapper("setsid", "", &[], 0),
    wrapper("command", "", &[], 0),
    wrapper("builtin", "", &[], 0),
    wrapper("exec", "a", &[], 0),
    wrapper("caffeinate", "tw", &[], 0),
    wrapper("chroot", "", &[], 1),
    wrapper("flock", "wE", &["--timeout", "--conflict-exit-code"], 1),
    wrapper("watch", "n", &["--interval"], 0),
    wrapper("strace", "eopsuE", &[], 0),
    wrapper("busybox", "", &[], 0),
    wrapper("toybox", "", &[], 0),
    wrapper("noglob", "", &[], 0),
    wrapper("nocorrect", "", &[], 0),
    wrapper("arch", "", &[], 0),
    wrapper("unbuffer", "", &[], 0),
    wrapper(
        "xargs",
        "adEeIiLlnPsJRS",
        &["--arg-file", "--delimiter", "--replace", "--max-lines", "--max-args", "--max-procs"],
        0,
    ),
];

const SHELLS: [&str; 7] = ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash"];

/// Takes wrappers off until a program is left that does its own work.
pub(crate) fn peel(words: Vec<Word>, fed: Option<&str>) -> Peeled {
    let mut peeled = Peeled { words, ..Peeled::default() };
    // Every step takes at least one word off, so this ends.
    while step(&mut peeled, fed) {}
    peeled
}

fn step(peeled: &mut Peeled, fed: Option<&str>) -> bool {
    let Some(program) = peeled.words.first().map(|w| base(&w.text).to_owned()) else {
        return false;
    };
    match program.as_str() {
        shell if SHELLS.contains(&shell) => return shell_script(peeled),
        "eval" => {
            let text = join(peeled.words.get(1..).unwrap_or(&[]));
            peeled.scripts.push(text);
            return false;
        }
        "ssh" => return ssh(peeled),
        "find" | "fd" | "fdfind" => {
            peeled.also.extend(find_commands(&peeled.words));
            return false;
        }
        "su" | "runuser" | "script" | "nix-shell" => {
            if let Some(text) = value_of(&peeled.words, &["-c", "--command", "--run"]) {
                peeled.scripts.push(text);
            }
            return false;
        }
        "trap" => {
            if let Some(text) = peeled.words.get(1).filter(|w| !w.text.starts_with('-')) {
                peeled.scripts.push(text.text.clone());
            }
            return false;
        }
        "command" if peeled.words.get(1).is_some_and(|w| matches!(&*w.text, "-v" | "-V")) => {
            return false;
        }
        "mise" | "direnv" => {
            let after = peeled.words.iter().position(|w| w.text == "--");
            let is_exec = peeled.words.get(1).is_some_and(|w| matches!(&*w.text, "exec" | "x"));
            let Some(at) = after.filter(|_| is_exec) else { return false };
            peeled.words.drain(..=at);
            peeled.under.push(program);
            return true;
        }
        _ => {}
    }
    let Some(wrapper) = WRAPPERS.iter().find(|w| w.name == program) else { return false };
    let Some(start) = program_at(wrapper, peeled) else { return false };
    if start >= peeled.words.len() {
        return false;
    }
    peeled.words.drain(..start);
    if wrapper.name == "xargs"
        && let Some(text) = fed
    {
        peeled.words.extend(text.split_whitespace().take(64).map(Word::plain));
    }
    peeled.under.push(program);
    true
}

/// Where the wrapped program starts, after options, `NAME=value` and the
/// words the wrapper keeps for itself.
fn program_at(wrapper: &Wrapper, peeled: &mut Peeled) -> Option<usize> {
    let mut at = 1;
    let mut skip = wrapper.skip;
    loop {
        let word = peeled.words.get(at)?;
        let text = word.text.as_str();
        if text == "--" {
            at += 1;
            if skip == 0 {
                return Some(at);
            }
            continue;
        }
        if text.len() > 1 && text.starts_with('-') {
            if wrapper.name == "env"
                && let Some(attached) = split_string(text)
            {
                // The text and the words after it make one command:
                // `env -S'rm -rf' x`.
                let from = if attached.is_empty() { at + 1 } else { at };
                let rest = join(peeled.words.get(from + 1..).unwrap_or(&[]));
                let text = if attached.is_empty() {
                    peeled.words.get(from).map_or("", |w| w.text.as_str())
                } else {
                    attached
                };
                // To `env -S`, `\_` is a space.
                let script = format!("{} {rest}", text.replace("\\_", " "));
                peeled.scripts.push(script);
                return None;
            }
            at += if takes_value(wrapper, text) { 2 } else { 1 };
            continue;
        }
        if matches!(wrapper.name, "env" | "sudo" | "doas")
            && let Some((name, value)) = text.split_once('=')
            && !name.is_empty()
            && !name.contains('/')
        {
            let value = Word { exact: word.exact, ..Word::plain(value) };
            peeled.assigns.push((name.to_owned(), value));
            at += 1;
            continue;
        }
        if skip > 0 {
            skip -= 1;
            at += 1;
            continue;
        }
        return Some(at);
    }
}

/// What is attached to `env`'s `-S`, in any of its spellings: `-S`, `-iS`,
/// `-S'text'`, `--split-string=text`, `--sp=text`. `None` for other options.
fn split_string(option: &str) -> Option<&str> {
    if let Some(long) = option.strip_prefix("--") {
        let (name, value) = long.split_once('=').unwrap_or((long, ""));
        return (!name.is_empty() && "split-string".starts_with(name)).then_some(value);
    }
    let letters = option.strip_prefix('-')?;
    let at = letters.find('S')?;
    // In `-uS` and `-CS`, the S is the value of the letter before it.
    let before = letters.get(..at)?;
    (!before.contains(['u', 'C', 'P'])).then(|| letters.get(at + 1..).unwrap_or(""))
}

/// Whether an option uses up the next word. `-uroot` and `--user=root` carry
/// their value; `-u root` does not.
fn takes_value(wrapper: &Wrapper, option: &str) -> bool {
    if option.starts_with("--") {
        return wrapper.long.contains(&option);
    }
    let letters = option.get(1..).unwrap_or("");
    letters
        .char_indices()
        .find(|(_, c)| wrapper.short.contains(*c))
        .is_some_and(|(i, c)| i + c.len_utf8() == letters.len())
}

fn shell_script(peeled: &mut Peeled) -> bool {
    let mut takes_text = false;
    let mut at = 1;
    while let Some(word) = peeled.words.get(at) {
        let text = word.text.as_str();
        if text == "--" {
            at += 1;
            break;
        }
        if !text.starts_with(['-', '+']) || text == "-" {
            break;
        }
        if text == "--command" || (!text.starts_with("--") && text.contains('c')) {
            takes_text = true;
        }
        at += if matches!(text, "-o" | "+o" | "-O" | "+O" | "--rcfile" | "--init-file") {
            2
        } else {
            1
        };
    }
    match peeled.words.get(at) {
        Some(text) if takes_text => peeled.scripts.push(text.text.clone()),
        Some(file) if matches!(&*file.text, "/dev/stdin" | "-" | "<(…)") => {
            peeled.reads_script_from_stdin = true;
        }
        Some(_) => {}
        None => peeled.reads_script_from_stdin = !takes_text,
    }
    false
}

/// `ssh host rm -rf /` runs `rm -rf /` over there.
fn ssh(peeled: &mut Peeled) -> bool {
    let mut at = 1;
    while let Some(word) = peeled.words.get(at) {
        if !word.text.starts_with('-') {
            break;
        }
        let last = word.text.chars().last().unwrap_or('-');
        at += if word.text.len() == 2 && "bcDEeFIiJLlmOopQRSWw".contains(last) { 2 } else { 1 };
    }
    let rest = peeled.words.get(at + 1..).unwrap_or(&[]);
    if !rest.is_empty() {
        peeled.scripts.push(join(rest));
    }
    false
}

/// The commands `find` runs for each match, without `find`'s own words.
fn find_commands(words: &[Word]) -> Vec<Vec<Word>> {
    let mut found = Vec::new();
    let mut rest = words;
    while let Some(at) = rest.iter().position(|w| {
        matches!(&*w.text, "-exec" | "-execdir" | "-ok" | "-okdir" | "-x" | "--exec" | "-X")
    }) {
        let command = rest.get(at + 1..).unwrap_or(&[]);
        let end =
            command.iter().position(|w| matches!(&*w.text, ";" | "+")).unwrap_or(command.len());
        let start_folder = words.get(1).filter(|w| !w.text.starts_with('-')).cloned();
        let one: Vec<Word> = command
            .iter()
            .take(end)
            .map(|w| match (&*w.text, &start_folder) {
                ("{}", Some(folder)) => folder.clone(),
                _ => w.clone(),
            })
            .collect();
        if !one.is_empty() {
            found.push(one);
        }
        rest = command.get(end..).unwrap_or(&[]);
    }
    found
}

fn value_of(words: &[Word], options: &[&str]) -> Option<String> {
    let at = words.iter().position(|w| options.contains(&w.text.as_str()))?;
    words.get(at + 1).map(|w| w.text.clone())
}

fn join(words: &[Word]) -> String {
    words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ")
}

fn base(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn env_split_string_is_read_in_every_spelling() {
        for (words, script) in [
            (&["env", "-S", "rm -r x"][..], "rm -r x "),
            (&["env", "-iS", "rm -r x"], "rm -r x "),
            (&["env", "-Srm", "-r", "x"], "rm -r x"),
            (&["env", "--split-string=rm -r", "x"], "rm -r x"),
            (&["env", "--sp", "rm\\_-r", "x"], "rm -r x"),
            (&["env", "-P", "/bin", "-S", "rm x"], "rm x "),
        ] {
            let words = words.iter().map(|w| Word::plain(w)).collect();
            assert_eq!(peel(words, None).scripts, [script]);
        }
        let words = ["env", "-u", "S", "ls"].map(Word::plain).to_vec();
        assert_eq!(peel(words, None).words, [Word::plain("ls")]);
    }
}
