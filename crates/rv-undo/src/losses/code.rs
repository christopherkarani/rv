//! Files that a short program in another language writes over or deletes, when
//! it says their names: `open('a.txt', 'w')`, `fs.rmSync("dist")`.
//!
//! Agents edit files this way all day. rv reads only what is written out: a
//! string, or a name that was given a string before. A delete of anything else
//! is in doubt. Everything else is left alone.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use rv_shell::Word;

use super::{Doubt, Here};
use crate::Loss;

#[derive(Debug, Clone, PartialEq)]
enum Token {
    /// `fs.writeFileSync`, with its dots.
    Name(String),
    Text(String),
    Sign(char),
}

/// What a call does with its first argument.
#[derive(Clone, Copy)]
enum Does {
    /// Writes over it.
    Writes,
    /// Writes over it when another argument is a mode such as `'w'`.
    Opens,
    Deletes,
    /// The same with a folder and all it holds.
    DeletesAll,
    /// Puts it in the place of the second one.
    Moves,
    Copies,
}

/// The last part of a call's name, and whether the part before it matters.
const CALLS: [(&str, Does); 38] = [
    ("open", Does::Opens),
    ("os.remove", Does::Deletes),
    ("os.unlink", Does::Deletes),
    ("shutil.rmtree", Does::DeletesAll),
    ("rmtree", Does::DeletesAll),
    ("shutil.move", Does::Moves),
    ("os.rename", Does::Moves),
    ("os.replace", Does::Moves),
    ("shutil.copy", Does::Copies),
    ("shutil.copy2", Does::Copies),
    ("shutil.copyfile", Does::Copies),
    ("writeFileSync", Does::Writes),
    ("writeFile", Does::Writes),
    ("createWriteStream", Does::Writes),
    ("truncateSync", Does::Writes),
    ("unlinkSync", Does::Deletes),
    ("rmSync", Does::DeletesAll),
    ("rmdirSync", Does::Deletes),
    ("fs.rm", Does::DeletesAll),
    ("fs.unlink", Does::Deletes),
    ("promises.rm", Does::DeletesAll),
    ("promises.unlink", Does::Deletes),
    ("renameSync", Does::Moves),
    ("copyFileSync", Does::Copies),
    ("Bun.write", Does::Writes),
    ("Deno.writeTextFile", Does::Writes),
    ("Deno.writeTextFileSync", Does::Writes),
    ("Deno.remove", Does::DeletesAll),
    ("file_put_contents", Does::Writes),
    ("unlink", Does::Deletes),
    ("remove_tree", Does::DeletesAll),
    ("File.delete", Does::Deletes),
    ("FileUtils.rm", Does::Deletes),
    ("FileUtils.rm_f", Does::Deletes),
    ("FileUtils.rm_r", Does::DeletesAll),
    ("FileUtils.rm_rf", Does::DeletesAll),
    ("rimrafSync", Does::DeletesAll),
    ("rimraf", Does::DeletesAll),
];

/// What gives the names in a folder.
const LISTS: [&str; 12] = [
    "iterdir",
    "glob",
    "rglob",
    "listdir",
    "scandir",
    "walk",
    "readdir",
    "readdirSync",
    "globSync",
    "Dir.children",
    "Dir.each_child",
    "File.find",
];

/// What a name was given.
enum Known<'t> {
    Text(&'t str),
    /// A new folder or file among the temporary ones.
    Temporary,
}

/// What a program takes away.
#[derive(Default)]
pub(super) struct Taken {
    pub(super) named: Vec<Loss>,
    pub(super) doubt: Doubt,
    /// Places it names that may be what it deletes.
    pub(super) near: Vec<PathBuf>,
}

/// What a program's text takes away when it runs `here`.
pub(super) fn losses(text: &str, here: &Here<'_>) -> Taken {
    let place: &dyn Fn(&str) -> Option<PathBuf> = &|name| here.place(&Word::plain(name));
    // Perl and Ruby write a home folder into a string.
    let text = ["$ENV{HOME}", "#{ENV['HOME']}", "#{Dir.home}"]
        .iter()
        .fold(text.to_owned(), |text, home| text.replace(home, "~"));
    let tokens = tokens(&text);
    let mut known: HashMap<&str, Known<'_>> = HashMap::new();
    let mut taken = Taken::default();
    // `for p in Path("data").iterdir(): p.unlink()`
    let goes_through = tokens.iter().any(|token| match token {
        Token::Name(name) => LISTS.iter().any(|list| ends_with(name, list)),
        _ => false,
    });
    for at in 0..tokens.len() {
        let after = tokens.get(at..).unwrap_or(&[]);
        match after {
            // `name = "text"` and `name = Path("text")`.
            [Token::Name(name), Token::Sign('='), rest @ ..] => {
                if let Some(value) = written(rest) {
                    known.insert(name, Known::Text(value));
                } else if matches!(rest, [Token::Name(made), ..] if is_temporary(made)) {
                    known.insert(name, Known::Temporary);
                }
            }
            [
                Token::Name(path),
                Token::Sign('('),
                Token::Text(value),
                Token::Sign(')'),
                Token::Name(call),
                Token::Sign('('),
                ..,
            ] if is_path(path) => {
                method(call, value, place, &mut taken.named);
            }
            // Perl and Ruby need no brackets: `unlink "a.txt"`.
            [Token::Name(call), Token::Text(name), ..] => {
                if let Some(does @ (Does::Deletes | Does::DeletesAll)) = does(call) {
                    add(does, place(name), None, place, &mut taken.named);
                }
            }
            [Token::Name(call), Token::Sign('('), arguments @ ..] => {
                let value = |arguments: &[Token]| match arguments.first() {
                    Some(Token::Name(name)) => match known.get(name.as_str()) {
                        Some(Known::Text(text)) => Some((*text).to_owned()),
                        _ => written(arguments).map(ToOwned::to_owned),
                    },
                    _ => written(arguments).map(ToOwned::to_owned),
                };
                if let Some((name, method_name)) = call.rsplit_once('.')
                    && let Some(Known::Text(path)) = known.get(name)
                {
                    method(method_name, path, place, &mut taken.named);
                    continue;
                }
                let Some(does) = does(call) else { continue };
                let first = value(arguments).and_then(|name| place(&name));
                if first.is_none() && !is_known_temporary(call, arguments, &known) {
                    taken.doubt = taken.doubt.max(match does {
                        Does::Deletes if !goes_through => Doubt::Files,
                        Does::Deletes => Doubt::Folders,
                        Does::DeletesAll => Doubt::Folders,
                        _ => Doubt::None,
                    });
                }
                let second = matches!(arguments.get(1), Some(Token::Sign(',')))
                    .then(|| value(arguments.get(2..).unwrap_or(&[])))
                    .flatten();
                // `shutil.move("src", "/tmp/x")`
                let is_gone = matches!(does, Does::Moves)
                    && second.as_deref().is_some_and(|to| here.is_thrown_away(&Word::plain(to)));
                let does = if is_gone { Does::DeletesAll } else { does };
                add(does, first, second, place, &mut taken.named);
            }
            // `unlink glob("src/*.txt")`, `unlink <src/*.txt>`
            [Token::Name(call), Token::Sign('<' | '$' | '@') | Token::Name(_), ..]
                if matches!(call.as_str(), "unlink" | "rmtree" | "remove_tree") =>
            {
                match written(after.get(1..).unwrap_or(&[])) {
                    Some(name) => add(Does::Deletes, place(name), None, place, &mut taken.named),
                    None => taken.doubt = taken.doubt.max(Doubt::Files),
                }
            }
            _ => {}
        }
    }
    if taken.doubt > Doubt::None {
        taken.near = near(&tokens, place);
    }
    taken
}

/// Text at the start of these, also in the brackets of something that keeps it
/// a path: `Path("a")`, `glob("a/*")`.
fn written(tokens: &[Token]) -> Option<&str> {
    match tokens {
        [Token::Text(text), after @ ..] if !goes_on(after) => Some(text),
        [Token::Name(path), Token::Sign('('), Token::Text(text), Token::Sign(')'), after @ ..]
            if is_path(path) && !goes_on(after) =>
        {
            Some(text)
        }
        _ => None,
    }
}

/// `"a" + b`, `"a".b`, `Path("a") / b`: the text is only a part of the name.
fn goes_on(after: &[Token]) -> bool {
    match after.first() {
        Some(Token::Sign(sign)) => matches!(sign, '+' | '/' | '%'),
        Some(Token::Name(name)) => name.starts_with('.') && name.len() > 1,
        _ => false,
    }
}

fn does(call: &str) -> Option<Does> {
    CALLS.iter().find(|(name, _)| ends_with(call, name)).map(|(_, does)| *does)
}

fn is_temporary(call: &str) -> bool {
    ["mkdtemp", "mkstemp", "mkdtempSync", "gettempdir", "tmpdir", "TemporaryDirectory"]
        .iter()
        .any(|name| ends_with(call, name))
}

/// Whether what goes is a temporary folder that the program made itself.
fn is_known_temporary(call: &str, arguments: &[Token], known: &HashMap<&str, Known<'_>>) -> bool {
    let own = call.rsplit_once('.').map(|(name, _)| name);
    let first = match arguments {
        // `path.join(os.tmpdir(), "x")`
        [Token::Name(join), Token::Sign('('), Token::Name(name), ..] if ends_with(join, "join") => {
            Some(name.as_str())
        }
        [Token::Name(name), ..] => Some(name.as_str()),
        _ => None,
    };
    let is = |name: &str| matches!(known.get(name), Some(Known::Temporary)) || is_temporary(name);
    own.into_iter().chain(first).any(is)
}

/// The places a program writes down: `/data/x`, `~/x`, and in the home folder
/// when it asks for that one, whatever it puts behind it.
fn near(tokens: &[Token], place: &dyn Fn(&str) -> Option<PathBuf>) -> Vec<PathBuf> {
    const MOST: usize = 8;
    let asks_home = tokens.iter().any(|token| match token {
        Token::Name(name) => {
            ["home", "homedir", "expanduser", "HOME"].iter().any(|home| ends_with(name, home))
        }
        Token::Text(text) => text == "HOME" || text == "~",
        Token::Sign(_) => false,
    });
    let texts = tokens.iter().filter_map(|token| match token {
        Token::Text(text) if !text.is_empty() && text.len() < 256 => Some(text.as_str()),
        _ => None,
    });
    let mut seen = HashSet::new();
    let named = texts.flat_map(|text| {
        let own = text.starts_with(['/', '~']).then(|| place(text)).flatten();
        let below = text.trim_start_matches('/');
        let is_below = asks_home && !text.starts_with('~') && !below.is_empty();
        [own, is_below.then(|| place(&format!("~/{below}"))).flatten()]
    });
    named.flatten().filter(|path| seen.insert(path.clone())).take(MOST).collect()
}

fn add(
    does: Does,
    first: Option<PathBuf>,
    second: Option<String>,
    place: &dyn Fn(&str) -> Option<PathBuf>,
    found: &mut Vec<Loss>,
) {
    let written = |at: PathBuf| Loss::Onto { at, from: Vec::new(), moves: false };
    match does {
        Does::Writes => found.extend(first.map(written)),
        Does::Opens if second.as_ref().is_some_and(|mode| mode.len() < 5 && mode.contains('w')) => {
            found.extend(first.map(written));
        }
        Does::Opens => {}
        Does::Deletes | Does::DeletesAll => found.extend(first.map(|path| Loss::Paths(vec![path]))),
        Does::Moves | Does::Copies => {
            if let (Some(from), Some(at)) = (first, second.and_then(|name| place(&name))) {
                let moves = matches!(does, Does::Moves);
                found.push(Loss::Onto { at, from: vec![from], moves });
            }
        }
    }
}

/// `Path("a").write_text(…)`.
fn method(name: &str, path: &str, place: &dyn Fn(&str) -> Option<PathBuf>, found: &mut Vec<Loss>) {
    let does = match name.trim_start_matches('.') {
        "write_text" | "write_bytes" => Does::Writes,
        "unlink" => Does::Deletes,
        _ => return,
    };
    add(does, place(path), None, place, found);
}

fn is_path(name: &str) -> bool {
    ["Path", "expanduser", "glob"].iter().any(|path| ends_with(name, path))
}

/// Whether a dotted name is this one, or ends in it: `require.fs.rm`.
fn ends_with(name: &str, end: &str) -> bool {
    name.strip_suffix(end).is_some_and(|start| start.is_empty() || start.ends_with('.'))
}

fn tokens(text: &str) -> Vec<Token> {
    let mut found = Vec::new();
    let mut rest = text;
    while let Some(first) = rest.chars().next() {
        let long = [r#"""""#, "'''"].into_iter().find(|quote| rest.starts_with(quote));
        if let Some(quote) = long {
            let inside = rest.get(quote.len()..).unwrap_or("");
            let end = inside.find(quote).unwrap_or(inside.len());
            found.push(Token::Text(inside.get(..end).unwrap_or("").to_owned()));
            rest = inside.get(end + quote.len()..).unwrap_or("");
        } else if matches!(first, '\'' | '"' | '`') {
            let (text, after) = string(rest, first);
            // `f"{x}"` and `${x}` hold something rv does not know.
            let filled =
                matches!(found.last(), Some(Token::Name(name)) if name.eq_ignore_ascii_case("f"));
            let raw = matches!(found.last(), Some(Token::Name(n)) if matches!(n.as_str(), "r" | "b" | "u" | "rb"));
            let unknown = (filled && text.contains('{')) || (first == '`' && text.contains("${"));
            if filled || raw {
                found.pop();
            }
            found.push(if unknown { Token::Sign('…') } else { Token::Text(text) });
            rest = after;
        } else if first.is_alphanumeric() || matches!(first, '_' | '.') {
            let part = |c: char| !(c.is_alphanumeric() || matches!(c, '_' | '.'));
            let end = rest.find(part).unwrap_or(rest.len());
            let (name, after) = rest.split_at(end);
            found.push(Token::Name(name.to_owned()));
            rest = after;
        } else {
            let after = rest.get(first.len_utf8()..).unwrap_or("");
            if first == '#' || after.starts_with('/') && first == '/' {
                rest = after.split_once('\n').map_or("", |(_, next)| next);
                continue;
            }
            if !first.is_whitespace() {
                found.push(Token::Sign(first));
            }
            rest = after;
        }
    }
    found
}

/// A string and what follows it.
fn string(text: &str, quote: char) -> (String, &str) {
    let mut value = String::new();
    let mut chars = text.char_indices().skip(1);
    while let Some((at, c)) = chars.next() {
        if c == quote {
            return (value, text.get(at + c.len_utf8()..).unwrap_or(""));
        }
        if c == '\\' {
            value.extend(chars.next().map(|(_, c)| c));
        } else {
            value.push(c);
        }
    }
    (value, "")
}
