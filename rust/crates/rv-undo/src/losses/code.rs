//! Files that a short program in another language writes over or deletes, when
//! it says their names: `open('a.txt', 'w')`, `fs.rmSync("dist")`.
//!
//! Agents edit files this way all day. rv reads only what is written out: a
//! string, or a name that was given a string before. Everything else is left
//! alone.

use std::collections::HashMap;
use std::path::PathBuf;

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
    /// Puts it in the place of the second one.
    Moves,
    Copies,
}

/// The last part of a call's name, and whether the part before it matters.
const CALLS: [(&str, Does); 30] = [
    ("open", Does::Opens),
    ("os.remove", Does::Deletes),
    ("os.unlink", Does::Deletes),
    ("shutil.rmtree", Does::Deletes),
    ("rmtree", Does::Deletes),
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
    ("rmSync", Does::Deletes),
    ("rmdirSync", Does::Deletes),
    ("fs.rm", Does::Deletes),
    ("fs.unlink", Does::Deletes),
    ("promises.rm", Does::Deletes),
    ("promises.unlink", Does::Deletes),
    ("renameSync", Does::Moves),
    ("copyFileSync", Does::Copies),
    ("Bun.write", Does::Writes),
    ("Deno.writeTextFile", Does::Writes),
    ("Deno.writeTextFileSync", Does::Writes),
    ("Deno.remove", Does::Deletes),
    ("file_put_contents", Does::Writes),
    ("unlink", Does::Deletes),
];

/// The losses in a program's text. `place` turns a name into a full path.
pub(super) fn losses(text: &str, place: &dyn Fn(&str) -> Option<PathBuf>) -> Vec<Loss> {
    let tokens = tokens(text);
    let mut known: HashMap<&str, &str> = HashMap::new();
    let mut found = Vec::new();
    for at in 0..tokens.len() {
        let after = tokens.get(at..).unwrap_or(&[]);
        // `name = "text"` and `name = Path("text")`.
        match after {
            [Token::Name(name), Token::Sign('='), Token::Text(value), ..] => {
                known.insert(name, value);
            }
            [
                Token::Name(name),
                Token::Sign('='),
                Token::Name(path),
                Token::Sign('('),
                Token::Text(value),
                Token::Sign(')'),
                ..,
            ] if is_path(path) => {
                known.insert(name, value);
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
                method(call, value, place, &mut found);
            }
            [Token::Name(call), Token::Sign('('), arguments @ ..] => {
                let value = |argument: Option<&Token>| match argument {
                    Some(Token::Text(text)) => Some(text.clone()),
                    Some(Token::Name(name)) => known.get(name.as_str()).map(|v| (*v).to_owned()),
                    _ => None,
                };
                if let Some((name, method_name)) = call.rsplit_once('.')
                    && let Some(path) = known.get(name)
                {
                    method(method_name, path, place, &mut found);
                    continue;
                }
                let does =
                    CALLS.iter().find(|(name, _)| ends_with(call, name)).map(|(_, does)| *does);
                let Some(does) = does else { continue };
                let first = value(arguments.first()).and_then(|name| place(&name));
                let second = matches!(arguments.get(1), Some(Token::Sign(',')))
                    .then(|| value(arguments.get(2)))
                    .flatten();
                add(does, first, second, place, &mut found);
            }
            _ => {}
        }
    }
    found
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
        Does::Deletes => found.extend(first.map(|path| Loss::Paths(vec![path]))),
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
    ends_with(name, "Path")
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
