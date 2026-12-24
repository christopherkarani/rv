//! The calls in a program that start a command or touch a file, as far as
//! their arguments are written out in full.
//!
//! This is a list of function names, not a reading of the language: a
//! function under another name, or a path held in a variable, is not seen,
//! and such a command runs (LANES.md, lane A, point 4).

use super::Effects;
use super::tokens::{Language, Token, tokens};
use crate::RedirectKind;

/// Tokens looked at to understand one path or one name. A longer expression
/// is not written out in any useful sense, and the bound keeps a program of
/// nothing but brackets cheap.
const MOST_IN_A_VALUE: usize = 200;
/// Tokens looked at for the arguments of one call.
const MOST_IN_A_CALL: usize = 4_000;

/// What a function does with its arguments.
#[derive(Clone, Copy)]
enum Does {
    /// Starts a command: one text, a list, or the program and its arguments.
    Runs,
    /// The same, with the program's name given twice, as `execvp` wants it.
    RunsNamed,
    /// Opens a file; the second argument says for what.
    Opens,
    /// Writes the file its first argument names.
    Writes,
    /// Writes the file its second argument names.
    WritesSecond,
    Reads,
    Deletes,
    Moves,
    Copies,
}

/// Functions by name, and the objects they may belong to when the name alone
/// says too little: `os.remove(p)` deletes a file, `list.remove(p)` does not.
const FUNCTIONS: &[(&[&str], &[&str], Does)] = &[
    (
        &[
            "system",
            "popen",
            "popen2",
            "popen2e",
            "popen3",
            "capture2",
            "capture2e",
            "capture3",
            "getoutput",
            "getstatusoutput",
            "check_call",
            "check_output",
            "execSync",
            "spawnSync",
            "execFileSync",
            "execFile",
            "spawn",
            "shell_exec",
            "passthru",
            "proc_open",
            "Popen",
            "create_subprocess_shell",
            "create_subprocess_exec",
            "pty.spawn",
            "execa",
        ],
        &[],
        Does::Runs,
    ),
    (&["run", "call"], &["subprocess", "sp"], Does::Runs),
    (&["exec"], &["child_process", "cp", "Kernel", "Process", ")", ""], Does::Runs),
    (&["execv", "execve", "execvp", "execvpe", "execl", "execlp", "execle"], &[], Does::RunsNamed),
    (&["spawnv", "spawnvp", "spawnl", "spawnlp"], &["os"], Does::RunsNamed),
    (&["open", "openSync", "fopen", "FileIO", "sysopen"], &[], Does::Opens),
    (&["new"], &["File"], Does::Opens),
    (
        &[
            "writeFile",
            "writeFileSync",
            "appendFile",
            "appendFileSync",
            "createWriteStream",
            "truncateSync",
            "write_text",
            "write_bytes",
            "file_put_contents",
            "outputFileSync",
        ],
        &[],
        Does::Writes,
    ),
    (&["write", "binwrite"], &["File", "IO", "Bun", "Pathname"], Does::Writes),
    (&["truncate"], &["os", "fs", "File"], Does::Writes),
    (&["symlink", "symlinkSync", "link", "linkSync", "ln_s", "ln_sf"], &[], Does::WritesSecond),
    (
        &["readFile", "readFileSync", "read_text", "read_bytes", "file_get_contents", "readlines"],
        &[],
        Does::Reads,
    ),
    (&["read", "binread", "foreach"], &["File", "IO"], Does::Reads),
    (
        &[
            "rmtree",
            "remove_tree",
            "rmSync",
            "unlink",
            "unlinkSync",
            "rmdir",
            "rmdirSync",
            "removedirs",
            "rm_r",
            "rm_rf",
            "rm_f",
            "remove_dir",
            "remove_entry",
            "removeSync",
        ],
        &[],
        Does::Deletes,
    ),
    (&["remove", "delete"], &["os", "File", "Dir", "fs"], Does::Deletes),
    (&["rm"], &["fs", "fsp", "promises", "FileUtils", ")"], Does::Deletes),
    (&["rename", "renameSync", "moveSync"], &[], Does::Moves),
    (&["replace"], &["os"], Does::Moves),
    (&["move", "mv"], &["shutil", "FileUtils", "fs"], Does::Moves),
    (
        &["copyfile", "copytree", "copyFile", "copyFileSync", "cpSync", "copySync", "cp_r"],
        &[],
        Does::Copies,
    ),
    (&["copy", "copy2", "cp"], &["shutil", "FileUtils", "fs", "promises", ""], Does::Copies),
];

/// Functions that hand back their argument, as a path.
const SAME: [&str; 14] = [
    "expanduser",
    "expandvars",
    "expand_path",
    "Path",
    "PurePath",
    "PosixPath",
    "Pathname",
    "String",
    "str",
    "realpath",
    "abspath",
    "normpath",
    "resolve",
    "absolute",
];

/// Everything the program does that its text says in full.
pub(super) fn effects(code: &str, language: Language, out: &mut Effects) {
    let takes = |line: &&str| line.contains("import") || line.contains("require");
    let code = Code {
        language,
        imports: code
            .split(['\n', ';'])
            .filter(takes)
            .filter(|l| l.len() < 500)
            .take(100)
            .collect(),
        tokens: &tokens(code, language),
    };
    for (at, token) in code.tokens.iter().enumerate() {
        match token {
            Token::Shell(Some(text)) => out.scripts.push(text.clone()),
            // Tagged templates: zx's and Bun's $`rm -r x`.
            Token::Name("$") if language == Language::Node => {
                if let Some(Token::Text(Some(text))) = code.tokens.get(at + 1) {
                    out.scripts.push(text.clone());
                }
            }
            Token::Name(name) => code.call(name, at, at + 1, out),
            // `fs['writeFileSync'](…)`
            Token::Mark('[') if at > 0 => {
                let near = code.tokens.get(..code.tokens.len().min(at + 10)).unwrap_or(&[]);
                let end = close(near, at);
                let name = code.tokens.get(at + 1..end).and_then(|inner| code.value(inner));
                if let Some(name) = name {
                    code.call(&name, at + 1, end + 1, out);
                }
            }
            _ => {}
        }
    }
}

struct Code<'c> {
    language: Language,
    tokens: &'c [Token<'c>],
    /// The lines that bring in a module.
    imports: Vec<&'c str>,
}

/// One argument: its name when it has one (`mode="w"`), and its tokens.
struct Arg<'c> {
    name: Option<&'c str>,
    tokens: &'c [Token<'c>],
}

impl<'c> Code<'c> {
    /// Handles the function whose name is at `at`; its arguments start at
    /// `from`.
    fn call(&self, name: &str, at: usize, from: usize, out: &mut Effects) {
        let owner = self.owner(at);
        let owned_by = owner.and_then(|owner| match owner.last() {
            Some(Token::Name(name)) => Some(*name),
            Some(Token::Mark(')')) => Some(")"),
            Some(_) => Some("?"),
            None => None,
        });
        let lua = self.language == Language::Lua && name == "execute";
        let does = FUNCTIONS.iter().find(|(names, owners, _)| {
            names.contains(&name)
                && (owners.is_empty()
                    || owners.contains(&owned_by.unwrap_or(""))
                    // `from subprocess import run`
                    || owned_by.is_none() && owners.iter().any(|o| self.imports(o, name))
                    || owned_by.is_some_and(|by| owners.iter().any(|o| self.renames(o, by))))
        });
        let Some(does) = does.map(|(.., does)| *does).or(lua.then_some(Does::Runs)) else {
            return;
        };
        if name == "exec" && self.language == Language::Python {
            return; // Python code, not a command.
        }
        let Some(mut args) = self.args(from) else { return };
        // `writeFileSync.call(null, …)`
        if matches!(self.tokens.get(from..from + 2), Some([Token::Mark('.'), Token::Name("call")]))
        {
            args.remove(0);
        }
        // `Path("x").write_text("y")`: the file is what the function is on.
        let on = owner.and_then(|owner| self.value(owner));
        let texts: Vec<Option<String>> = on
            .clone()
            .into_iter()
            .map(Some)
            .chain(args.iter().filter(|a| a.name.is_none()).map(|a| self.value(a.tokens)))
            .collect();
        let text = |at: usize| texts.get(at).cloned().flatten();
        match does {
            Does::Runs => self.runs(&args, false, out),
            Does::RunsNamed => self.runs(&args, true, out),
            Does::Opens => {
                let args = args.get(usize::from(on.is_none())..).unwrap_or(&[]);
                self.opens(on.or_else(|| text(0)), args, out);
            }
            Does::Writes => out.open(text(0), RedirectKind::Overwrite),
            Does::WritesSecond => out.open(text(1), RedirectKind::Overwrite),
            Does::Reads => out.open(text(0), RedirectKind::Read),
            Does::Deletes => {
                let lists = args.iter().filter_map(|arg| self.list(arg.tokens)).flatten().flatten();
                let gone: Vec<_> = lists.map(Some).chain(texts).filter(Option::is_some).collect();
                out.like(&["rm", "-r"], gone);
            }
            Does::Moves => out.like(&["mv"], vec![text(0), text(1)]),
            Does::Copies => out.like(&["cp"], vec![text(0), text(1)]),
        }
    }

    fn runs(&self, args: &[Arg<'_>], named: bool, out: &mut Effects) {
        let Some((first, rest)) = args.split_first() else { return };
        if let Some(words) = self.list(first.tokens) {
            return words.into_iter().for_each(|words| out.command(words));
        }
        let Some(program) = self.value(first.tokens) else { return };
        let mut words = if named { Vec::new() } else { vec![program.clone()] };
        for arg in rest.iter().filter(|arg| arg.name.is_none()) {
            match (self.list(arg.tokens), self.value(arg.tokens)) {
                (Some(Some(list)), _) => words.extend(list),
                (_, Some(word)) => words.push(word),
                // The options of `spawnSync`, or something rv cannot tell.
                (None, None) if self.is_object(arg.tokens) => {}
                _ => return,
            }
        }
        if words.len() == 1 {
            out.scripts.push(program);
        } else {
            out.command(words);
        }
    }

    fn opens(&self, path: Option<String>, more: &[Arg<'_>], out: &mut Effects) {
        let mut path = path;
        let mut mode = more
            .iter()
            .find(|arg| arg.name.is_none_or(|name| name == "mode"))
            .map(|arg| (self.value(arg.tokens), arg.tokens));
        if self.language == Language::Perl {
            // open(F, ">", "file"), open F, ">file", open(F, "rm -r x |")
            let given = more.first().and_then(|arg| self.value(arg.tokens)).unwrap_or_default();
            let how = given.trim_start_matches(|c| "+<>|- ".contains(c));
            let sign = given.get(..given.len() - how.len()).unwrap_or("").trim().to_owned();
            let named = more.get(1).and_then(|arg| self.value(arg.tokens));
            if sign.contains('|') || given.ends_with('|') {
                let command = named.unwrap_or_else(|| how.trim_end_matches('|').to_owned());
                return out.scripts.push(command);
            }
            path = named.or_else(|| Some(how.to_owned()).filter(|how| !how.is_empty()));
            mode = Some((Some(sign.replace(">>", "a").replace('>', "w")), &[]));
        }
        if let Some(command) = path.as_ref().and_then(|p| p.strip_prefix('|')) {
            return out.scripts.push(command.to_owned());
        }
        let how = match mode {
            None => RedirectKind::Read,
            Some((Some(mode), _)) if mode.contains('a') => RedirectKind::Append,
            Some((Some(mode), _)) if mode.contains(['w', 'x', '+']) => RedirectKind::Overwrite,
            Some((Some(_), _)) => RedirectKind::Read,
            Some((None, tokens)) if self.is_object(tokens) || only_reads(tokens) => {
                RedirectKind::Read
            }
            Some((None, _)) => RedirectKind::Overwrite,
        };
        out.open(path, how);
    }

    /// The object a function is called on: `os.path` in `os.path.join(…)`.
    fn owner(&self, at: usize) -> Option<&'c [Token<'c>]> {
        let dots = |at: usize| match self.tokens.get(at) {
            Some(Token::Mark('.')) => Some(at),
            // Ruby's and PHP's `::`, Perl's and PHP's `->`, `?.` in JavaScript.
            Some(Token::Mark(':' | '>')) => at.checked_sub(1),
            Some(Token::Mark('[')) => Some(at),
            _ => None,
        };
        let mut start = dots(at.checked_sub(1)?)?;
        let end = start;
        let first = at.saturating_sub(MOST_IN_A_VALUE);
        loop {
            if start < first {
                return None;
            }
            start = start.checked_sub(1)?;
            match self.tokens.get(start)? {
                Token::Mark(')' | ']') => {
                    start = open(self.tokens, start, first)?;
                    // `Path("x")` is a name and its brackets.
                    if matches!(
                        start.checked_sub(1).and_then(|at| self.tokens.get(at)),
                        Some(Token::Name(_))
                    ) {
                        start -= 1;
                    }
                }
                Token::Name(_) | Token::Text(_) => {}
                _ => return self.tokens.get(start..end),
            }
            match start.checked_sub(1).and_then(dots) {
                Some(dot) => start = dot,
                None => return self.tokens.get(start..end),
            }
        }
    }

    /// The arguments that start at `from`: in brackets, or up to the end of
    /// the line where the language lets them stand alone.
    fn args(&self, from: usize) -> Option<Vec<Arg<'c>>> {
        let mut from = from;
        if matches!(self.tokens.get(from..from + 2), Some([Token::Mark('.'), Token::Name("call")]))
        {
            from += 2;
        }
        let inner = match self.tokens.get(from)? {
            Token::Mark('(') => {
                let near = self.tokens.get(..self.tokens.len().min(from + MOST_IN_A_CALL))?;
                near.get(from + 1..close(near, from))?
            }
            Token::Text(_) | Token::Name(_)
                if matches!(self.language, Language::Ruby | Language::Perl | Language::Lua) =>
            {
                let rest = self.tokens.get(from..self.tokens.len().min(from + MOST_IN_A_CALL))?;
                let end = rest.iter().position(|token| {
                    matches!(
                        token,
                        Token::Mark(';' | '\n' | '}' | ')')
                            | Token::Name("do" | "or" | "and" | "if" | "unless")
                    )
                });
                rest.get(..end.unwrap_or(rest.len()))?
            }
            _ => return None,
        };
        let args = split(inner, |token| *token == Token::Mark(','));
        Some(args.into_iter().map(arg).collect())
    }

    /// `["rm", "-r", "x"]`. `Some(None)` for a list with something in it that
    /// is not written out.
    fn list(&self, tokens: &'c [Token<'c>]) -> Option<Option<Vec<String>>> {
        let tokens = trim(tokens);
        let tokens = match tokens {
            [Token::Mark('*'), rest @ ..] => rest,
            _ => tokens,
        };
        let inner = match tokens {
            [Token::Mark('['), inner @ .., Token::Mark(']')] => inner,
            [Token::Mark('('), inner @ .., Token::Mark(')')]
                if inner.contains(&Token::Mark(',')) =>
            {
                inner
            }
            _ => return None,
        };
        let items = split(inner, |token| *token == Token::Mark(','));
        Some(items.into_iter().filter(|i| !trim(i).is_empty()).map(|i| self.value(i)).collect())
    }

    /// The text an expression stands for, when it is written out. The home
    /// folder counts: `Path.home() / ".zshrc"` is `~/.zshrc`.
    fn value(&self, tokens: &[Token<'_>]) -> Option<String> {
        let tokens = trim(tokens);
        if tokens.len() > MOST_IN_A_VALUE {
            return None;
        }
        let joins = |mark: char| {
            mark == '+'
                || mark == '/' && self.language == Language::Python
                || mark == '.' && matches!(self.language, Language::Perl | Language::Php)
                || mark == '.' && self.language == Language::Lua
        };
        // Parts joined by an operator, or just next to each other.
        let parts = split(tokens, |token| matches!(token, Token::Mark(mark) if joins(*mark)));
        if parts.len() > 1 {
            let slash = tokens.contains(&Token::Mark('/'));
            let parts: Vec<String> = parts
                .into_iter()
                .filter(|part| !part.is_empty())
                .map(|part| self.value(part))
                .collect::<Option<_>>()?;
            return Some(parts.join(if slash { "/" } else { "" }));
        }
        match tokens {
            [Token::Text(text)] => text.clone(),
            [Token::Text(_), ..] if tokens.iter().all(|t| matches!(t, Token::Text(_))) => tokens
                .iter()
                .map(|t| if let Token::Text(t) = t { t.clone() } else { None })
                .collect(),
            [Token::Mark('('), inner @ .., Token::Mark(')')] => self.value(inner),
            [Token::Name("$ENV"), .., Token::Name("HOME"), Token::Mark('}')] => {
                Some("~".to_owned())
            }
            [.., Token::Name("env"), Token::Mark('.'), Token::Name("HOME")] => Some("~".to_owned()),
            [
                ..,
                Token::Name("environ" | "ENV" | "env"),
                Token::Mark('['),
                Token::Text(Some(name)),
                Token::Mark(']'),
            ] if name == "HOME" => Some("~".to_owned()),
            [.., Token::Name("Dir"), Token::Mark('.'), Token::Name("home")] => Some("~".to_owned()),
            [.., Token::Mark(')')] => self.returned(tokens),
            _ => None,
        }
    }

    /// The text a call hands back, for the few that build a path.
    fn returned(&self, tokens: &[Token<'_>]) -> Option<String> {
        let from = open(tokens, tokens.len() - 1, 0)?;
        let Some(Token::Name(name)) = from.checked_sub(1).and_then(|at| tokens.get(at)) else {
            return None;
        };
        let inner = trim(tokens.get(from + 1..tokens.len() - 1)?);
        let owner = from.checked_sub(3).and_then(|end| tokens.get(..=end)).unwrap_or(&[]);
        match *name {
            "home" | "homedir" => Some("~".to_owned()),
            "getenv" | "get" | "fetch" => (self.value(inner)? == "HOME").then(|| "~".to_owned()),
            "join" if !inner.is_empty() && !matches!(owner, [Token::Text(_)]) => {
                let parts = split(inner, |token| *token == Token::Mark(','));
                let parts: Vec<String> =
                    parts.into_iter().map(|part| self.value(part)).collect::<Option<_>>()?;
                Some(parts.join("/"))
            }
            name if SAME.contains(&name) => {
                if inner.is_empty() {
                    self.value(owner)
                } else {
                    self.value(inner)
                }
            }
            _ => None,
        }
    }

    /// Whether the program takes `name` out of `owner`, so that it stands
    /// alone: `from subprocess import run`, `const {rm} = require("fs")`.
    fn imports(&self, owner: &str, name: &str) -> bool {
        !owner.is_empty()
            && owner != ")"
            && self.imports.iter().any(|line| line.contains(owner) && line.contains(name))
    }

    /// `import subprocess as s`, `const c = require("child_process")`.
    fn renames(&self, owner: &str, alias: &str) -> bool {
        let spelled = [format!("{owner} as {alias}"), format!("{alias} ="), format!("{alias}=")];
        !owner.is_empty()
            && self.imports.iter().any(|line| {
                line.contains(owner) && spelled.iter().any(|s| line.contains(s.as_str()))
            })
    }

    fn is_object(&self, tokens: &[Token<'_>]) -> bool {
        matches!(trim(tokens), [Token::Mark('{'), ..])
    }
}

/// Flags as a number or by name: `577`, `fs.constants.O_RDONLY`.
fn only_reads(tokens: &[Token<'_>]) -> bool {
    match trim(tokens) {
        [Token::Name(number)] if number.bytes().all(|b| b.is_ascii_digit()) => {
            number.parse::<u32>().is_ok_and(|flags| flags & 3 == 0)
        }
        tokens => matches!(tokens.last(), Some(Token::Name("O_RDONLY"))),
    }
}

fn arg<'c>(tokens: &'c [Token<'c>]) -> Arg<'c> {
    match trim(tokens) {
        [Token::Name(name), Token::Mark('=' | ':'), rest @ ..]
            if !matches!(rest.first(), Some(Token::Mark('=' | ':'))) =>
        {
            Arg { name: Some(name), tokens: rest }
        }
        tokens => Arg { name: None, tokens },
    }
}

fn trim<'t, 'c>(tokens: &'t [Token<'c>]) -> &'t [Token<'c>] {
    let mut tokens = tokens;
    while let [Token::Mark('\n'), rest @ ..] | [rest @ .., Token::Mark('\n')] = tokens {
        tokens = rest;
    }
    tokens
}

/// Cuts at the tokens `cuts` picks, outside brackets.
fn split<'t, 'c>(
    tokens: &'t [Token<'c>],
    cuts: impl Fn(&Token<'c>) -> bool,
) -> Vec<&'t [Token<'c>]> {
    let mut parts = Vec::new();
    let (mut depth, mut start) = (0_usize, 0);
    for (at, token) in tokens.iter().enumerate() {
        match token {
            Token::Mark('(' | '[' | '{') => depth += 1,
            Token::Mark(')' | ']' | '}') => depth = depth.saturating_sub(1),
            token if depth == 0 && cuts(token) => {
                parts.push(tokens.get(start..at).unwrap_or(&[]));
                start = at + 1;
            }
            _ => {}
        }
    }
    parts.push(tokens.get(start..).unwrap_or(&[]));
    parts
}

/// The bracket that closes the one at `at`, or the end.
fn close(tokens: &[Token<'_>], at: usize) -> usize {
    let mut depth = 0_usize;
    for (i, token) in tokens.iter().enumerate().skip(at) {
        match token {
            Token::Mark('(' | '[' | '{') => depth += 1,
            Token::Mark(')' | ']' | '}') => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return i;
                }
            }
            _ => {}
        }
    }
    tokens.len()
}

/// The bracket that opens the one at `at`, no further back than `first`.
fn open(tokens: &[Token<'_>], at: usize, first: usize) -> Option<usize> {
    let mut depth = 0_usize;
    for i in (first..=at).rev() {
        match tokens.get(i)? {
            Token::Mark(')' | ']' | '}') => depth += 1,
            Token::Mark('(' | '[' | '{') => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return Some(i);
                }
            }
            _ => {}
        }
    }
    None
}
