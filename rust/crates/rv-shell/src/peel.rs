//! Wrappers: programs whose job is to run another program.
//!
//! `sudo -u bob env A=1 timeout 5 rm -rf x` is `rm -rf x`. Each entry says
//! which options take a value, so the real program's name is found and not an
//! option's value.

use crate::{Run, Word, find, inline, words};

/// A command with its wrappers taken off.
#[derive(Default)]
pub(crate) struct Peeled {
    /// The real program and its arguments.
    pub(crate) words: Vec<Word>,
    /// Shell text the command runs: `sh -c TEXT`.
    pub(crate) scripts: Vec<String>,
    /// The file a shell reads its commands from: `sh x.sh`, `source x.sh`.
    pub(crate) script_file: Option<Word>,
    /// `xargs` adds words to the command that nobody knows here.
    adds_words: bool,
    /// What a script is given as `$1` and on, when that is known.
    pub(crate) given: Option<Vec<Word>>,
    /// Shell text that runs in this very shell: `eval TEXT`.
    pub(crate) evals: Vec<String>,
    /// More commands it runs besides itself: `find … -exec rm {} \;`.
    pub(crate) also: Vec<Vec<Word>>,
    /// Variables set by `env` or `sudo`.
    pub(crate) assigns: Vec<(String, Word)>,
    /// The wrappers, outermost first.
    pub(crate) under: Vec<String>,
    /// The folder a wrapper runs it in: `env -C DIR`.
    pub(crate) dir: Option<Word>,
    /// A shell with nothing to run but its input: `… | sh`.
    pub(crate) reads_script_from_stdin: bool,
}

struct Wrapper {
    /// The program, and the word after it when only that makes it a wrapper.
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

const DOCKER_RUN: &[&str] = &[
    "--add-host",
    "--cpus",
    "--entrypoint",
    "--env",
    "--env-file",
    "--gpus",
    "--hostname",
    "--label",
    "--memory",
    "--mount",
    "--name",
    "--network",
    "--platform",
    "--publish",
    "--pull",
    "--restart",
    "--shm-size",
    "--tmpfs",
    "--user",
    "--volume",
    "--workdir",
];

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
    wrapper("chroot", "", &["--userspec", "--groups"], 1),
    wrapper("flock", "wE", &["--timeout", "--conflict-exit-code"], 1),
    wrapper("watch", "n", &["--interval"], 0),
    wrapper("strace", "eopsuE", &[], 0),
    wrapper("busybox", "", &[], 0),
    wrapper("toybox", "", &[], 0),
    wrapper("noglob", "", &[], 0),
    wrapper("nocorrect", "", &[], 0),
    wrapper("arch", "", &[], 0),
    wrapper("unbuffer", "", &[], 0),
    // What `expect` starts programs with.
    wrapper("spawn", "", &[], 0),
    wrapper("entr", "", &[], 0),
    wrapper("script", "", &[], 1),
    wrapper("screen", "SchpstT", &[], 0),
    wrapper(
        "xargs",
        "adEIJLnPRsS",
        &["--arg-file", "--delimiter", "--max-args", "--max-procs", "--max-chars"],
        0,
    ),
    wrapper("tmux new-session", "sncxytFe", &[], 0),
    wrapper("tmux new", "sncxytFe", &[], 0),
    wrapper("tmux new-window", "nctFe", &[], 0),
    wrapper("tmux neww", "nctFe", &[], 0),
    wrapper("tmux split-window", "lctFe", &[], 0),
    wrapper("tmux send-keys", "tN", &[], 0),
    wrapper("tmux send", "tN", &[], 0),
    wrapper("docker exec", "euw", &["--env", "--user", "--workdir", "--env-file"], 1),
    wrapper("podman exec", "euw", &["--env", "--user", "--workdir", "--env-file"], 1),
    wrapper("docker run", "aehlmpuvw", DOCKER_RUN, 1),
    wrapper("podman run", "aehlmpuvw", DOCKER_RUN, 1),
    wrapper("docker-compose exec", "euw", &["--env", "--user", "--workdir"], 1),
    wrapper("docker-compose run", "euwvp", DOCKER_RUN, 1),
    wrapper("kubectl exec", "nc", &["--namespace", "--container"], 1),
    // Programs that set something up first: keys, a tool version, a venv.
    wrapper("rv run", "", &["--key", "--env"], 0),
    wrapper("rv2 run", "", &["--key", "--env"], 0),
    wrapper("op run", "", &["--env-file", "--account"], 0),
    wrapper("varlock run", "", &[], 0),
    wrapper("doppler run", "pc", &["--project", "--config"], 0),
    wrapper("infisical run", "", &["--env", "--path"], 0),
    wrapper("uv run", "p", &["--with", "--python", "--extra", "--group", "--env-file"], 0),
    wrapper("poetry run", "", &[], 0),
    wrapper("pipenv run", "", &[], 0),
    wrapper("bundle exec", "", &[], 0),
    wrapper("pnpm exec", "", &[], 0),
    wrapper("npm exec", "", &[], 0),
    wrapper("yarn exec", "", &[], 0),
    wrapper("npx", "p", &["--package"], 0),
    wrapper("bunx", "", &[], 0),
    wrapper("direnv exec", "", &[], 1),
    wrapper("mise exec", "", &[], 0),
    wrapper("mise x", "", &[], 0),
    wrapper("asdf exec", "", &[], 0),
    wrapper("aws-vault exec", "d", &["--duration"], 1),
];

/// Wrappers whose command runs in another place than this computer.
pub(crate) const ELSEWHERE: [&str; 5] = ["ssh", "docker", "docker-compose", "podman", "kubectl"];

/// The most input lines that `xargs` and `parallel` are followed through.
const FOLLOWED_LINES: usize = 64;

/// What a command reads.
pub(crate) enum Fed<'t> {
    /// This text.
    Text(&'t str),
    /// Something unknown, that `xargs` hands over as these words.
    Words(&'t [Word]),
}

/// Takes wrappers off until a program is left that does its own work.
pub(crate) fn peel(words: Vec<Word>, sets: &[(String, Word)], fed: &Fed<'_>) -> Peeled {
    let mut peeled = Peeled { words, ..Peeled::default() };
    // Every step takes at least one word off, so this ends.
    while step(&mut peeled, sets, fed) {}
    // `watch 'rm x | y'` hands its words to a shell.
    let one_text = peeled.words.first().is_some_and(|w| w.text.contains(char::is_whitespace));
    if one_text && !peeled.under.is_empty() {
        peeled.scripts.push(join(&peeled.words));
        peeled.words.clear();
    }
    peeled
}

fn step(peeled: &mut Peeled, sets: &[(String, Word)], fed: &Fed<'_>) -> bool {
    let Some(program) = peeled.words.first().map(|w| w.text.clone()) else { return false };
    let args = peeled.words.get(1..).unwrap_or(&[]);
    let first = args.first().map_or("", |w| w.text.as_str());
    let program = program.rsplit('/').next().unwrap_or("").to_owned();
    match program.as_str() {
        shell if inline::is_shell(shell) => {
            shell_script(peeled);
            return false;
        }
        "eval" => {
            peeled.evals.push(join(args));
            return false;
        }
        "source" | "." if matches!(first, "/dev/stdin" | "<(…)") => {
            peeled.reads_script_from_stdin = true;
            return false;
        }
        "source" | "." => {
            peeled.script_file = args.first().cloned();
            return false;
        }
        "at" | "batch" => {
            peeled.reads_script_from_stdin = true;
            return false;
        }
        "ssh" => return ssh(peeled),
        "find" | "gfind" | "fd" | "fdfind" => {
            let also = find::commands(&peeled.words);
            peeled.also.extend(also);
            return false;
        }
        "su" | "runuser" | "script" | "nix-shell" | "flock" | "entr" => {
            let short = if program == "entr" { "s" } else { "c" };
            if let Some(text) = value_of(&peeled.words, short, &["--command", "--run"]) {
                peeled.scripts.push(text);
                return false;
            }
            if program == "su" {
                peeled.reads_script_from_stdin = true;
                return false;
            }
        }
        "trap" => {
            let text = args.first().filter(|w| !w.text.starts_with('-'));
            peeled.scripts.extend(text.map(|w| w.text.clone()));
            return false;
        }
        "parallel" => {
            parallel(peeled, fed);
            return false;
        }
        "git" => {
            let also = git_scripts(&peeled.words, sets);
            peeled.scripts.extend(also);
            return false;
        }
        "command" if matches!(first, "-v" | "-V") => return false,
        _ => {}
    }
    let named = |wrapper: &&Wrapper| match wrapper.name.strip_prefix(program.as_str()) {
        Some("") => true,
        Some(rest) => {
            rest.strip_prefix(' ').is_some_and(|second| args.iter().any(|w| w.text == second))
        }
        None => false,
    };
    let Some(wrapper) = WRAPPERS.iter().find(named) else { return false };
    let start = program_at(wrapper, peeled);
    if start >= peeled.words.len() {
        // `sudo -s <<EOF` and a bare `sudo -i` are shells.
        peeled.reads_script_from_stdin = matches!(wrapper.name, "sudo" | "doas");
        return false;
    }
    let options: Vec<Word> = peeled.words.drain(..start).collect();
    // `tmux send-keys 'rm -rf x' Enter`
    if peeled.words.last().is_some_and(|w| program == "tmux" && matches!(&*w.text, "Enter" | "C-m"))
    {
        peeled.words.pop();
    }
    if wrapper.name == "xargs" {
        hand_over(&mut peeled.words, &options, fed);
        peeled.adds_words = matches!(fed, Fed::Words(_));
    }
    peeled.under.push(program);
    true
}

/// Where the wrapped program starts, after options, `NAME=value` and the
/// words the wrapper keeps for itself.
fn program_at(wrapper: &Wrapper, peeled: &mut Peeled) -> usize {
    let mut at = 1;
    let mut skip = wrapper.skip;
    if let Some((_, second)) = wrapper.name.split_once(' ') {
        at += peeled.words.iter().skip(1).position(|w| w.text == second).unwrap_or(0) + 1;
    }
    let sets_variables = matches!(wrapper.name, "env" | "sudo" | "doas");
    while let Some(word) = peeled.words.get(at) {
        let text = word.text.as_str();
        if text == "--" {
            at += 1;
            if skip == 0 {
                return at;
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
                let rest = spelled(peeled.words.get(from + 1..).unwrap_or(&[]));
                let first = if attached.is_empty() {
                    peeled.words.get(from).map_or("", |w| w.text.as_str())
                } else {
                    attached
                };
                // To `env -S`, `\_` is a space.
                let script = format!("{} {rest}", first.replace("\\_", " "));
                peeled.scripts.push(script);
                peeled.words.truncate(1);
                return 0;
            }
            let next = takes_value(wrapper, text);
            let value = if next {
                peeled.words.get(at + 1).cloned()
            } else {
                Some(Word { text: glued(text).to_owned(), ..word.clone() })
            };
            let is = |short: &str, long: &str| {
                text.starts_with(long) || !text.starts_with("--") && text.contains(short)
            };
            if wrapper.name == "env" && is("C", "--chdir")
                || wrapper.name == "sudo" && is("D", "--chdir")
            {
                peeled.dir = value;
            }
            at += if next { 2 } else { 1 };
            continue;
        }
        if sets_variables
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
        return at;
    }
    at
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

/// `root` in `--user=root` and `-uroot`.
fn glued(option: &str) -> &str {
    option.split_once('=').map(|(_, value)| value).or_else(|| option.get(2..)).unwrap_or("")
}

/// The arguments `xargs` gives its command: `echo a b | xargs rm` is
/// `rm a b`.
fn hand_over(words: &mut Vec<Word>, options: &[Word], fed: &Fed<'_>) {
    let replaces = |(at, option): (usize, &Word)| match option.text.as_str() {
        "-I" | "-J" => options.get(at + 1).map(|word| word.text.clone()),
        "-i" | "--replace" => Some("{}".to_owned()),
        text if text.starts_with("-I") => Some(glued(text).to_owned()),
        text if text.starts_with("--replace=") => Some(glued(text).to_owned()),
        _ => None,
    };
    let mark = options.iter().enumerate().find_map(replaces).filter(|mark| !mark.is_empty());
    let given: Vec<Word> = match (fed, &mark) {
        (Fed::Words(words), _) => words.to_vec(),
        (Fed::Text(text), Some(_)) => handed(text.lines()),
        (Fed::Text(text), None) => handed(text.split_whitespace()),
    };
    match mark {
        Some(mark) => *words = find::filled_in(words, &mark, &given),
        None => words.extend(given),
    }
}

fn handed<'t>(items: impl Iterator<Item = &'t str>) -> Vec<Word> {
    items.take(FOLLOWED_LINES).map(|item| Word::plain(&unquoted(item))).collect()
}

/// `xargs` takes quotes off its input itself.
fn unquoted(item: &str) -> String {
    item.replace(['"', '\'', '\\'], "")
}

/// `parallel rm ::: a b`, `parallel ::: 'rm a'`, `… | parallel rm`.
fn parallel(peeled: &mut Peeled, fed: &Fed<'_>) {
    let args = peeled.words.get(1..).unwrap_or(&[]);
    let start = args.iter().position(|w| !w.text.starts_with('-')).unwrap_or(args.len());
    let args = args.get(start..).unwrap_or(&[]);
    let split = args.iter().position(|w| w.text.starts_with(":::")).unwrap_or(args.len());
    let command = join(args.get(..split).unwrap_or(&[]));
    let given = args.iter().skip(split + 1).map(|w| w.text.as_str());
    let fed = if let Fed::Text(text) = fed { *text } else { "" };
    let items: Vec<&str> = given.chain(fed.lines()).take(FOLLOWED_LINES).collect();
    if items.is_empty() {
        peeled.scripts.push(command);
        return;
    }
    for item in items {
        peeled.scripts.push(if command.contains("{}") {
            command.replace("{}", item)
        } else {
            format!("{command} {item}")
        });
    }
}

/// Programs that rules look for by name.
const LOOKED_FOR: [&str; 36] = [
    "rm", "rmdir", "unlink", "mv", "cp", "ln", "dd", "tee", "touch", "truncate", "shred",
    "install", "find", "xargs", "env", "sudo", "sh", "bash", "zsh", "sed", "awk", "perl", "python",
    "python3", "node", "ruby", "rsync", "tar", "chmod", "chown", "curl", "wget", "diskutil", "git",
    "cd", ":",
];

fn is_looked_for(program: &str) -> bool {
    LOOKED_FOR.contains(&program)
}

/// A Mac finds `rm` under the name `RM` too. Only for the programs above,
/// because others do differ in case: `R` is no `r`.
pub(crate) fn lower_case(program: &mut Word) {
    let at = program.text.rfind('/').map_or(0, |at| at + 1);
    let name = program.text.get(at..).unwrap_or("");
    let lower = name.to_ascii_lowercase();
    if lower != name && is_looked_for(&lower) {
        program.text.replace_range(at.., &lower);
    }
}

/// Programs that never run their arguments, whatever those say.
const NEVER_RUN: [&str; 61] = [
    "echo",
    "printf",
    "print",
    "say",
    "man",
    "tldr",
    "whatis",
    "apropos",
    "grep",
    "egrep",
    "fgrep",
    "rg",
    "ag",
    "ack",
    "ugrep",
    "jq",
    "yq",
    "git",
    "gh",
    "glab",
    "hg",
    "svn",
    "jj",
    "curl",
    "wget",
    "http",
    "test",
    "[",
    "export",
    "declare",
    "typeset",
    "local",
    "readonly",
    "read",
    "set",
    "alias",
    "trap",
    "rm",
    "mv",
    "cp",
    "ln",
    "ls",
    "cat",
    "tee",
    "touch",
    "mkdir",
    "head",
    "tail",
    "diff",
    "sort",
    "sed",
    "gsed",
    "claude",
    "codex",
    "gemini",
    "opencode",
    "cursor-agent",
    "find",
    "gfind",
    "fd",
    "fdfind",
];

/// Whether a program's name means the installed rv, or one that its own
/// repository built. `./rv` and `/tmp/rv` are somebody else's until shown
/// otherwise.
#[must_use]
pub fn is_rv(name: &str) -> bool {
    const PLACES: [&str; 8] = [
        ".local/bin/rv",
        "/.rv2/bin/rv",
        ".build/debug/rv",
        ".build/release/rv",
        ".build/debug/rv-cli",
        ".build/release/rv-cli",
        "target/debug/rv",
        "target/release/rv",
    ];
    ["rv", rv_core::paths::COMMAND_NAME].contains(&name)
        || PLACES.iter().any(|place| name.ends_with(place))
}

/// Arguments of a program rv does not know that may be shell text:
/// `hyperfine 'rm -rf x'`, `foo --command "rm -rf x"`. A text of several
/// lines counts only behind such an option; elsewhere it is somebody's prose.
/// Also says whether it stands behind one.
pub(crate) fn may_run(words: &[Word]) -> impl Iterator<Item = (&str, bool)> {
    const OPTIONS: [&str; 14] = [
        "-c",
        "-lc",
        "-ic",
        "-x",
        "--command",
        "--cmd",
        "--exec",
        "--to-command",
        // `make SHELL='rm x'`, `ssh -o ProxyCommand='rm x' host`
        "SHELL",
        "ProxyCommand",
        "LocalCommand",
        "core.sshCommand",
        "core.pager",
        "core.editor",
    ];
    // What stands behind these is meant for a person.
    const PROSE: [&str; 20] = [
        "-m",
        "-t",
        "-g",
        "-b",
        "-n",
        "-d",
        "-message",
        "-title",
        "--message",
        "--msg",
        "--title",
        "--body",
        "--description",
        "--notes",
        "--note",
        "--text",
        "--prompt",
        "--comment",
        "--subject",
        "--grep",
    ];
    let name = words.first().map_or("", |w| w.text.as_str());
    let program = name.rsplit('/').next().unwrap_or("");
    let runs = !NEVER_RUN.contains(&program) && !is_rv(name);
    words.iter().zip(words.iter().skip(1)).filter_map(move |(before, word)| {
        // `tar --to-command='rm x'`
        let is_option = |name: &str| name.starts_with("--") || OPTIONS.contains(&name);
        let set = word.text.split_once('=').filter(|(name, _)| is_option(name));
        let (option, text) = set.unwrap_or((&before.text, &word.text));
        let asked = OPTIONS.contains(&option);
        let several = text.trim().contains('\n') && !asked;
        let prose = PROSE.contains(&option);
        // `vim -c '!rm x'`, `vim '+!rm x'`
        let command = text.trim().trim_start_matches(['+', ':', '!']);
        let runs = runs || option.starts_with("core.");
        (runs && !several && !prose && command.contains(char::is_whitespace))
            .then_some((command, asked))
    })
}

/// The command among the arguments of a program that rv does not know:
/// `chronic git push --force`, `taskset 1 mkfs /dev/sda1`.
pub(crate) fn may_start(words: &[Word], known: fn(&str) -> bool) -> Option<Vec<Word>> {
    const HARMFUL: [&str; 11] =
        ["rm", "mv", "find", "dd", "shred", "chmod", "chown", "git", "sh", "bash", "zsh"];
    let (name, args) = words.split_first()?;
    let program = name.text.rsplit('/').next().unwrap_or("");
    // `fix: git reset --hard …` is a line of prose.
    let never = known(program)
        || NEVER_RUN.contains(&program)
        || is_rv(&name.text)
        || program.contains(':');
    let starts = |word: &Word| HARMFUL.contains(&&*word.text) || known(&word.text);
    let at = args.iter().position(starts).filter(|_| !never)?;
    args.get(at..).filter(|command| command.len() > 1).map(<[Word]>::to_vec)
}

/// Whether `text` is a command that a rule may be about, and no sentence:
/// `deletes the rm -rf row` starts with a program that nobody has.
pub(crate) fn makes_sense(run: &Run, known: fn(&str) -> bool) -> bool {
    is_looked_for(run.program()) || known(run.program())
}

/// Reads a shell's own arguments: `sh script`, `sh -c TEXT`, or its input.
fn shell_script(peeled: &mut Peeled) {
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
        if !text.starts_with("--") && text.contains('n') {
            return; // It only checks the spelling.
        }
        if text == "--command" || (!text.starts_with("--") && text.contains('c')) {
            takes_text = true;
        }
        // `bash -s arg` reads its input and hands it `arg`.
        if !text.starts_with("--") && text.contains('s') {
            at = usize::MAX;
            break;
        }
        at += if matches!(text, "-o" | "+o" | "-O" | "+O" | "--rcfile" | "--init-file") {
            2
        } else {
            1
        };
    }
    match peeled.words.get(at) {
        Some(text) if takes_text => {
            peeled.scripts.push(text.text.clone());
            let given = peeled.words.get(at + 2..).unwrap_or(&[]);
            peeled.given = (!peeled.adds_words).then(|| given.to_vec());
        }
        Some(file) if matches!(&*file.text, "/dev/stdin" | "-" | "<(…)") => {
            peeled.reads_script_from_stdin = true;
        }
        Some(file) => peeled.script_file = Some(file.clone()),
        None => peeled.reads_script_from_stdin = !takes_text,
    }
}

/// `ssh host rm -rf /` runs `rm -rf /` over there.
fn ssh(peeled: &mut Peeled) -> bool {
    let after_options = |mut at: usize| {
        while let Some(word) = peeled.words.get(at).filter(|word| word.text.starts_with('-')) {
            let last = word.text.chars().last().unwrap_or('-');
            let valued = word.text.len() == 2 && "bcDEeFIiJLlmOopQRSWw".contains(last);
            at += if valued { 2 } else { 1 };
            if word.text == "--" {
                break;
            }
        }
        at
    };
    let host = after_options(1);
    let rest = peeled.words.get(after_options(host + 1)..).unwrap_or(&[]);
    if rest.is_empty() {
        peeled.reads_script_from_stdin = host < peeled.words.len();
    } else {
        peeled.scripts.push(join(rest));
        peeled.words.clear();
    }
    peeled.under.push("ssh".to_owned());
    false
}

/// Shell text that Git runs for you: aliases, `rebase --exec`,
/// `submodule foreach`, `bisect run`.
fn git_scripts(words: &[Word], sets: &[(String, Word)]) -> Vec<String> {
    let mut found = Vec::new();
    let Some((command, args)) = git_command(words) else { return found };
    for (_, pair) in
        words.iter().zip(words.iter().skip(1)).filter(|(option, _)| option.text == "-c")
    {
        let set =
            pair.text.split_once('=').and_then(|(key, value)| Some((alias_name(key)?, value)));
        found.extend(set.map(|(name, value)| {
            alias(value, if name.eq_ignore_ascii_case(command) { args } else { &[] })
        }));
    }
    // GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='!rm x'
    let is_value = |name: &str| name.starts_with("GIT_CONFIG_VALUE_");
    found.extend(sets.iter().filter(|(n, _)| is_value(n)).map(|(_, v)| alias(&v.text, &[])));
    match command {
        "filter-branch" => {
            let is_filter =
                |word: &Word| word.text.starts_with("--") && word.text.ends_with("-filter");
            let filters =
                args.iter().zip(args.iter().skip(1)).filter(|(option, _)| is_filter(option));
            found.extend(filters.map(|(_, script)| script.text.clone()));
        }
        "rebase" => {
            for (at, word) in args.iter().enumerate() {
                match word.text.as_str() {
                    "-x" | "--exec" => found.extend(args.get(at + 1).map(|w| w.text.clone())),
                    text if text.starts_with("--exec=") => found.push(glued(text).to_owned()),
                    _ => {}
                }
            }
        }
        "submodule" | "bisect" => {
            let mut rest = args.iter().skip_while(|w| !matches!(&*w.text, "foreach" | "run"));
            rest.next();
            let rest: Vec<Word> = rest.skip_while(|w| w.text.starts_with('-')).cloned().collect();
            // `submodule foreach` puts its words together as `ssh` does.
            found.push(if command == "bisect" { spelled(&rest) } else { join(&rest) });
        }
        _ => {}
    }
    found
}

/// Git's sub-command and what follows it: `git -C app push origin`.
pub(crate) fn git_command(words: &[Word]) -> Option<(&str, &[Word])> {
    words.first().filter(|name| name.text.rsplit('/').next() == Some("git"))?;
    let mut at = 1;
    while let Some(word) = words.get(at).filter(|w| w.text.starts_with('-')) {
        let valued =
            matches!(&*word.text, "-c" | "-C" | "--git-dir" | "--work-tree" | "--namespace");
        at += if valued { 2 } else { 1 };
    }
    Some((&words.get(at)?.text, words.get(at + 1..).unwrap_or(&[])))
}

/// What an alias runs. It is Git's own words, or shell text after a `!`.
pub(crate) fn alias(value: &str, args: &[Word]) -> String {
    match value.strip_prefix('!') {
        Some(script) => format!("{script} {}", spelled(args)),
        None => format!("git {value} {}", spelled(args)),
    }
}

/// `x` in `alias.x`.
pub(crate) fn alias_name(key: &str) -> Option<&str> {
    key.get(..6).filter(|start| start.eq_ignore_ascii_case("alias."))?;
    key.get(6..)
}

/// The value of a short option, also at the end of a group (`-qc TEXT`), or
/// of a long one.
fn value_of(words: &[Word], short: &str, long: &[&str]) -> Option<String> {
    let is_it = |w: &Word| {
        let group = w.text.strip_prefix('-').filter(|letters| !letters.starts_with('-'));
        long.contains(&w.text.as_str())
            || group.is_some_and(|letters| letters.ends_with(|c| short.contains(c)))
    };
    let at = words.iter().skip(1).position(is_it)?;
    words.get(at + 2).map(|w| w.text.clone())
}

fn join(words: &[Word]) -> String {
    words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ")
}

/// The words as somebody would type them, quotes and all.
fn spelled(args: &[Word]) -> String {
    args.iter().map(words::spell).collect::<Vec<_>>().join(" ")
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
            assert_eq!(peel(words, &[], &Fed::Words(&[])).scripts, [script]);
        }
        let words = ["env", "-u", "S", "ls"].map(Word::plain).to_vec();
        assert_eq!(peel(words, &[], &Fed::Words(&[])).words, [Word::plain("ls")]);
    }
}
