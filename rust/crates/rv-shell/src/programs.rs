//! Programs by their names, and commands that stand among the arguments of a
//! program that nobody knows.

use crate::{Run, Word};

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

/// Whether this is a command that a rule may be about, and no sentence:
/// `deletes the rm -rf row` starts with a program that nobody has.
pub(crate) fn makes_sense(run: &Run, known: fn(&str) -> bool) -> bool {
    is_looked_for(run.program()) || known(run.program())
}
