//! Programs in another language on the command line or in a here-document:
//! `python3 -c '…'`, `awk '…'`, `sed '…'`, `psql <<EOF`.
//!
//! rv does not understand these languages. It looks for the few ways each one
//! starts a command or writes a file, and turns what is written out in full
//! into the shell command that does the same. The rest of the guard then
//! needs to know nothing about other languages.

mod awk;
mod calls;
mod sed;
mod sql;
mod tokens;

pub use tokens::{Piece, pieces};

use tokens::Language;

use crate::{Redirect, RedirectKind, Word};

/// What a program does, said as shell commands.
#[derive(Default)]
pub(crate) struct Effects {
    /// Shell text it runs.
    pub(crate) scripts: Vec<String>,
    /// Commands it runs as a list of words, and the commands that do to a
    /// file what it does: `rm -r build` for `shutil.rmtree("build")`.
    pub(crate) commands: Vec<Vec<Word>>,
    /// Files it opens.
    pub(crate) files: Vec<Redirect>,
}

impl Effects {
    fn command(&mut self, words: Vec<String>) {
        if !words.is_empty() {
            self.commands.push(words.iter().map(|word| Word::plain(word)).collect());
        }
    }

    /// `like` with these files; one that is not known is said to be so.
    fn like(&mut self, like: &[&str], files: Vec<Option<String>>) {
        if files.iter().any(Option::is_some) {
            let file = |file: Option<String>| {
                file.map_or(Word { exact: false, ..Word::plain("$…") }, |file| Word::plain(&file))
            };
            let words = like.iter().map(|word| Word::plain(word));
            self.commands.push(words.chain(files.into_iter().map(file)).collect());
        }
    }

    /// The program's own output (`/dev/stderr`) is no file.
    fn open(&mut self, file: Option<String>, kind: RedirectKind) {
        let file = file.filter(|file| !file.starts_with("/dev/std"));
        self.files.extend(file.map(|file| Redirect { kind, target: Word::plain(&file) }));
    }
}

/// How a language takes its program from the command line.
struct Interpreter {
    name: &'static str,
    language: Language,
    /// The short option the program follows, and the long ones.
    short: &'static str,
    long: &'static [&'static str],
    /// Short options that take the rest of their word, or the next one.
    valued: &'static str,
}

const INTERPRETERS: [Interpreter; 8] = [
    Interpreter {
        name: "python",
        language: Language::Python,
        short: "c",
        long: &[],
        valued: "WXm",
    },
    Interpreter {
        name: "node",
        language: Language::Node,
        short: "ep",
        long: &["--eval", "--print"],
        valued: "rC",
    },
    Interpreter {
        name: "bun",
        language: Language::Node,
        short: "ep",
        long: &["--eval", "--print", "eval"],
        valued: "r",
    },
    Interpreter { name: "deno", language: Language::Node, short: "", long: &["eval"], valued: "" },
    Interpreter {
        name: "ruby",
        language: Language::Ruby,
        short: "e",
        long: &[],
        valued: "rIiCxEKFTW",
    },
    Interpreter {
        name: "perl",
        language: Language::Perl,
        short: "eE",
        long: &[],
        valued: "MmIiFxC",
    },
    Interpreter {
        name: "php",
        language: Language::Php,
        short: "r",
        long: &["--run"],
        valued: "dcBRFEz",
    },
    Interpreter { name: "lua", language: Language::Lua, short: "e", long: &[], valued: "l" },
];

/// The language that a program reads, by the program's name.
fn language(program: &str) -> Option<Language> {
    let plain = base(program).trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    INTERPRETERS.iter().find(|i| i.name == plain).map(|i| i.language)
}

pub(crate) fn is_shell(name: &str) -> bool {
    matches!(base(name), "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish" | "ash")
}

fn base(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// Where the program's text is.
enum Source {
    /// On the command line: these words, each a part of it.
    Words(Vec<usize>),
    /// On standard input.
    Input,
    /// In this file, or nowhere: the empty name.
    File(String),
}

/// Reads the program a command carries. Also says which word holds it, so
/// that shell rules do not mistake its strings for commands. `files` holds
/// the ones that this same text wrote.
pub(crate) fn effects(
    words: &[Word],
    fed: Option<&str>,
    files: &dyn Fn(&str) -> Option<String>,
) -> (Option<usize>, Effects) {
    let mut out = Effects::default();
    let Some(program) = words.first().map(|word| base(&word.text)) else { return (None, out) };
    let plain = program.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    if let Some(client) = sql::Client::named(program) {
        for text in words.iter().skip(1).map(|word| word.text.as_str()).chain(fed) {
            sql::effects(text, client, &mut out);
        }
        return (None, out);
    }
    let (source, read): (Source, fn(&str, &mut Effects)) = match (program, plain) {
        ("awk" | "gawk" | "mawk" | "nawk", _) => {
            (script(words, "F v", &["-e", "--source"]), awk::effects)
        }
        ("sed" | "gsed", _) => (script(words, "l", &["-e", "--expression"]), sed::effects),
        ("osascript", _) => (script(words, "l", &["-e"]), apple),
        (_, plain) => {
            let Some(found) = INTERPRETERS.iter().find(|i| i.name == plain) else {
                return (None, out);
            };
            let language = found.language;
            let text: String = match code(words, found) {
                Source::Words(at) => {
                    let parts = at.iter().filter_map(|at| words.get(*at));
                    let text =
                        parts.map(|word| after_option(found, &word.text)).collect::<Vec<_>>();
                    calls::effects(&text.join("\n"), language, &mut out);
                    return (at.first().copied(), out);
                }
                Source::Input => fed.unwrap_or("").to_owned(),
                Source::File(name) => files(&name).unwrap_or_default(),
            };
            calls::effects(&text, language, &mut out);
            return (None, out);
        }
    };
    match source {
        Source::Words(at) => {
            let parts: Vec<&str> =
                at.iter().filter_map(|at| words.get(*at)).map(|word| value(&word.text)).collect();
            read(&parts.join("\n"), &mut out);
            (at.first().copied(), out)
        }
        Source::Input => {
            read(fed.unwrap_or(""), &mut out);
            (None, out)
        }
        Source::File(name) => {
            read(&files(&name).unwrap_or_default(), &mut out);
            (None, out)
        }
    }
}

/// `CODE` in `-cCODE`, `--eval=CODE` and in a word of its own.
fn after_option<'w>(interpreter: &Interpreter, word: &'w str) -> &'w str {
    let short = word
        .strip_prefix('-')
        .and_then(|_| word.get(2..))
        .filter(|_| word.get(1..2).is_some_and(|letter| interpreter.short.contains(letter)));
    short.unwrap_or_else(|| value(word))
}

/// `CODE` in `--expression=CODE`.
fn value(word: &str) -> &str {
    word.strip_prefix("--").and_then(|w| w.split_once('=')).map_or(word, |(_, value)| value)
}

/// Where Python, Node and the like find their program.
fn code(words: &[Word], interpreter: &Interpreter) -> Source {
    let mut found = Vec::new();
    let mut at = 1;
    while let Some(word) = words.get(at) {
        let text = word.text.as_str();
        if interpreter.long.contains(&text) {
            found.push(at + 1);
            at += 2;
            continue;
        }
        if text.starts_with("--") {
            let name = text.split('=').next().unwrap_or(text);
            if interpreter.long.contains(&name) {
                found.push(at);
            }
            at += 1;
            continue;
        }
        let Some(letters) = text.strip_prefix('-').filter(|letters| !letters.is_empty()) else {
            break;
        };
        let stop = letters
            .char_indices()
            .find(|(_, c)| interpreter.short.contains(*c) || interpreter.valued.contains(*c));
        at += match stop {
            Some((i, c)) => {
                let last = i + c.len_utf8() == letters.len();
                if interpreter.short.contains(c) {
                    // `-pe CODE` in Node, `-lne CODE` in Perl.
                    let all_short = letters.chars().all(|c| interpreter.short.contains(c));
                    let next = last || all_short;
                    found.push(if next { at + 1 } else { at });
                    if next { 2 } else { 1 }
                } else {
                    // `python3 -m module` has its program elsewhere.
                    if c == 'm' && interpreter.language == Language::Python {
                        return Source::File(String::new());
                    }
                    // Perl's and Ruby's `-i`, `-C` and `-x` take no next word.
                    if last && !"iCxFW".contains(c) { 2 } else { 1 }
                }
            }
            None => 1,
        };
        // Python reads nothing after its `-c`.
        if !found.is_empty() && interpreter.language == Language::Python {
            break;
        }
    }
    if !found.is_empty() {
        return Source::Words(found);
    }
    match words.get(at) {
        Some(file) if !is_input(&file.text) => Source::File(file.text.clone()),
        _ => Source::Input,
    }
}

/// Where awk, sed and osascript find theirs: after the options that say so,
/// or else as the first plain word.
fn script(words: &[Word], valued: &str, named: &[&str]) -> Source {
    let mut found = Vec::new();
    let mut plain = None;
    let mut from_file = None;
    let mut at = 1;
    while let Some(word) = words.get(at) {
        let text = word.text.as_str();
        let long = text.split('=').next().unwrap_or(text);
        if text.starts_with("--") && text.contains('=') {
            // Any start of a long option will do: `--e=…`, `--expr=…`.
            if named.iter().any(|name| name.starts_with(long)) {
                found.push(at);
            } else if "--file".starts_with(long) {
                from_file = Some(value(text));
            }
        } else if named.contains(&text) {
            at += 1;
            found.push(at);
        } else if matches!(text, "-f" | "--file") {
            at += 1;
            from_file = words.get(at).map(|word| word.text.as_str());
        } else if let Some(letters) = text.strip_prefix('-').filter(|l| !l.is_empty()) {
            // `-ne CODE`; `-i inplace`; `-F :`.
            if letters.ends_with('e') && named.contains(&"-e") && !letters.starts_with('i') {
                at += 1;
                found.push(at);
            } else if letters.len() == 1 && (valued.contains(letters) || takes_word(words, at)) {
                at += 1;
            }
        } else if plain.is_none() {
            plain = Some(at);
        }
        at += 1;
    }
    match (found.is_empty(), from_file, plain) {
        (false, ..) => Source::Words(found),
        (_, Some(file), _) if is_input(file) => Source::Input,
        (_, Some(file), _) => Source::File(file.to_owned()),
        (_, None, Some(at)) => Source::Words(vec![at]),
        (_, None, None) => Source::Input,
    }
}

/// `gawk -i inplace`, and macOS's `sed -i ''` and `sed -I .bak`.
fn takes_word(words: &[Word], at: usize) -> bool {
    let next = words.get(at + 1).map_or("", |word| word.text.as_str());
    let awk = words.first().is_some_and(|word| word.text.ends_with("awk"));
    match words.get(at).map(|word| word.text.as_str()) {
        Some("-i") if awk => true,
        Some("-i" | "-I") => next.is_empty() || next.starts_with('.') && !next.contains('/'),
        _ => false,
    }
}

fn is_input(file: &str) -> bool {
    matches!(file, "-" | "/dev/stdin" | "/dev/fd/0" | "<(…)")
}

/// `do shell script "…"` in AppleScript.
fn apple(text: &str, out: &mut Effects) {
    for after in text.split("do shell script").skip(1) {
        let mut chars = after.trim_start().strip_prefix('"').unwrap_or("").chars();
        let mut script = String::new();
        while let Some(c) = chars.next().filter(|c| *c != '"') {
            script.push(if c == '\\' { chars.next().unwrap_or(c) } else { c });
        }
        out.scripts.push(script);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seen(words: &[&str], fed: Option<&str>) -> Vec<String> {
        let words: Vec<Word> = words.iter().map(|word| Word::plain(word)).collect();
        let (_, out) = effects(&words, fed, &|_| None);
        let line =
            |words: &Vec<Word>| words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ");
        let files = out.files.iter().map(|file| format!("{:?} {}", file.kind, file.target.text));
        out.scripts.iter().cloned().chain(out.commands.iter().map(line)).chain(files).collect()
    }

    fn python(code: &str) -> Vec<String> {
        seen(&["python3", "-c", code], None)
    }

    #[test]
    fn python_calls() {
        assert_eq!(python("print('rm -rf /')"), Vec::<String>::new());
        assert_eq!(python("import os; os.system('rm -rf ~')"), ["rm -rf ~"]);
        assert_eq!(python("import subprocess as sp\nsp.run(['rm', '-r', '/x'])"), ["rm -r /x"]);
        assert_eq!(python("import subprocess as s\ns.run('ls', shell=True)"), ["ls"]);
        assert_eq!(python("from subprocess import run\nrun('ls', shell=True)"), ["ls"]);
        assert_eq!(python("os.execvp('rm',['rm','-r','x'])"), ["rm -r x"]);
        assert_eq!(python("os.system('rm ' + name)"), Vec::<String>::new());
        assert_eq!(python("os.system(f'rm {name}')"), Vec::<String>::new());
        assert_eq!(python("subprocess.run(['rm', name])"), Vec::<String>::new());
        assert_eq!(python("names.remove('x'); text.replace('a', 'b')"), Vec::<String>::new());
    }

    #[test]
    fn python_files() {
        assert_eq!(python("open('a')"), ["Read a"]);
        assert_eq!(python("open('a', encoding='utf-8')"), ["Read a"]);
        assert_eq!(python("open('a', 'w').write('b')"), ["Overwrite a"]);
        assert_eq!(python("open(os.path.expanduser('~/.x'), 'a')"), ["Append ~/.x"]);
        assert_eq!(python("(Path.home() / '.x').write_text('b')"), ["Overwrite ~/.x"]);
        assert_eq!(python("Path('~/.x').expanduser().open('w')"), ["Overwrite ~/.x"]);
        assert_eq!(python("os.path.join(os.environ['HOME'], '.x')"), Vec::<String>::new());
        assert_eq!(python("shutil.copy(a, '/etc/x')"), ["cp $… /etc/x"]);
        assert_eq!(python("shutil.rmtree('build')"), ["rm -r build"]);
    }

    #[test]
    fn other_languages() {
        let node = |code| seen(&["node", "-e", code], None);
        assert_eq!(
            node("require('child_process').spawnSync('rm',['-r','/x'],{stdio:'inherit'})"),
            ["rm -r /x"]
        );
        assert_eq!(node("require('fs')['write'+'FileSync']('/x','y')"), ["Overwrite /x"]);
        assert_eq!(node("fs.writeFileSync.call(null,'/x','y')"), ["Overwrite /x"]);
        assert_eq!(node("fs.openSync('/x',577)"), ["Overwrite /x"]);
        assert_eq!(node("s.replace(/'/g, x); fs.rmSync(os.homedir())"), ["rm -r ~"]);
        assert_eq!(node("/x/.exec('rm')"), Vec::<String>::new());
        let ruby = |code| seen(&["ruby", "-e", code], None);
        assert_eq!(ruby("File.open '/x', 'w' do |f| f.puts 1 end"), ["Overwrite /x"]);
        assert_eq!(ruby("system(*%w[rm -r x]); `ls`; open('|id')"), ["ls", "id", "rm -r x"]);
        let perl = |code| seen(&["perl", "-we", code], None);
        assert_eq!(perl("open(F, '>>', \"/x\"); open G, '>/y'"), ["Append /x", "Overwrite /y"]);
        assert_eq!(perl("system \"rm $x\"; unlink 'a'; print qx(ls)"), ["ls", "rm -r a"]);
        assert_eq!(seen(&["lua", "-e", "os.execute('ls')"], None), ["ls"]);
        assert_eq!(seen(&["osascript", "-e", "do shell script \"ls\""], None), ["ls"]);
    }

    #[test]
    fn awk_and_sed() {
        let awk = |code| seen(&["awk", code, "f"], None);
        assert_eq!(awk("{print $1 | \"sh\"}"), Vec::<String>::new());
        assert_eq!(awk("BEGIN{print \"rm x\" | \"sh\"; system(\"ls\")}"), ["rm x", "ls"]);
        assert_eq!(awk("{print > \"a\"; print >> \"b\"}"), ["Overwrite a", "Append b"]);
        assert_eq!(awk("$1 > \"a\" {n++}"), Vec::<String>::new());
        let sed = |code| seen(&["sed", "-n", code, "f"], None);
        assert_eq!(sed("s/w x/e y/; /[/]/w a"), ["Overwrite a"]);
        assert_eq!(sed("s/.*/rm x/e"), ["rm x"]);
        assert_eq!(sed("p;k;s,a,b,gw b"), ["Overwrite b"]);
        assert_eq!(seen(&["sed", "-i", "", "s/a/b/w c", "f"], None), ["Overwrite c"]);
        assert_eq!(seen(&["sed", "--e=w c", "f"], None), ["Overwrite c"]);
        assert_eq!(seen(&["sed", "-f", "-", "f"], Some("w c")), ["Overwrite c"]);
    }

    #[test]
    fn database_clients() {
        let run = |client, text| seen(&[client], Some(text));
        assert_eq!(run("sqlite3", ".sh rm x\nSELECT '\n.sh y';"), ["rm x"]);
        assert_eq!(run("sqlite3", ".shell echo 'a;rm' x\n.once a"), ["echo a;rm x", "Overwrite a"]);
        assert_eq!(run("psql", "SELECT 'a\nb'; \\! rm x\n\\g (a=')') | ls"), [" rm x", " ls"]);
        assert_eq!(run("psql", "SELECT $a$ don't $a$; \\echo `ls`"), ["ls"]);
        assert_eq!(run("mysql", "SELECT 1 /* don't */;\nSYSTEM ls\n\\! id"), ["ls", " id"]);
        assert_eq!(run("mysql", "SELECT 'system ls'"), Vec::<String>::new());
        assert_eq!(run("sqlcmd", "!! ls\nGO"), [" ls"]);
    }

    #[test]
    fn finds_the_program_text() {
        let at = |text: &str| {
            let words: Vec<Word> = text.split(' ').map(Word::plain).collect();
            effects(&words, None, &|_| None).0
        };
        assert_eq!(at("python3.12 -c CODE x"), Some(2));
        assert_eq!(at("python3 -Ic CODE"), Some(2));
        assert_eq!(at("perl -pi -e CODE file"), Some(3));
        assert_eq!(at("perl -MData::Dumper -0777ne CODE file"), Some(3));
        assert_eq!(at("awk -F : CODE file"), Some(3));
        assert_eq!(at("python3 script.py -c x"), None);
        assert_eq!(at("python3 -m json.tool"), None);
    }
}
