//! A line for the terminal, or only an address.

use std::collections::BTreeMap;

use super::entry::Keys;
use super::{Draft, entry, json};
use crate::How;

/// Programs that a server's own site asks a person to start.
const STARTERS: [&str; 12] = [
    "npx", "bunx", "uvx", "uv", "pnpm", "yarn", "node", "bun", "deno", "docker", "python",
    "python3",
];

/// The server that a line would add or start.
pub(super) fn read(text: &str) -> Option<Draft> {
    // Read as it is: a `&` in it is not the shell's.
    if !text.contains(char::is_whitespace) {
        let is_address = text.starts_with("https://") || text.starts_with("http://");
        return is_address.then(|| address(None, text, &BTreeMap::new(), Keys::new(None)))?;
    }
    let mut words = words(text)?;
    if words.first().is_some_and(|word| word == "$") {
        words.remove(0);
    }
    typed(words, false)
}

/// The server that some words would add or start. A person who types a
/// program's name to rv means that program, whatever it is.
pub(super) fn typed(mut words: Vec<String>, any_program: bool) -> Option<Draft> {
    // `KEY=… npx …`
    let mut set = Vec::new();
    while let Some((name, value)) = words.first().and_then(|word| assignment(word)) {
        set.push((name.to_owned(), value.to_owned()));
        words.remove(0);
    }
    let first = words.first()?.as_str();
    let adds = words.get(1).is_some_and(|word| word == "mcp")
        && words.get(2).is_some_and(|word| ["add", "add-json"].contains(&word.as_str()));
    if adds && ["claude", "codex", "gemini", "rv", "rv2"].contains(&first) {
        let is_json = words.get(2).is_some_and(|word| word == "add-json");
        words.drain(..3);
        return if is_json { added_json(&words) } else { added(words, set) };
    }
    if first == "code" && words.get(1).is_some_and(|word| word == "--add-mcp") {
        let value = json(words.get(2)?)?;
        return entry(value.get("name").and_then(serde_json::Value::as_str), &value);
    }
    if first.starts_with("https://") || first.starts_with("http://") {
        // An address and its `--header`s, as after `claude mcp add x`.
        let how = How::Address { url: first.to_owned(), headers: BTreeMap::new() };
        words.insert(0, Draft::new(None, how).called()?);
        return added(words, set).map(|draft| Draft { name: None, ..draft });
    }
    if any_program && starts_with_its_name(&words) {
        return added(words, set);
    }
    (any_program || STARTERS.contains(&first)).then(|| program(None, words, set))?
}

/// `acme https://…`, `acme -- ./server` and `acme python3 server.py`, as
/// people type it to other programs. The first word of `acme-mcp serve` is
/// the program itself.
fn starts_with_its_name(words: &[String]) -> bool {
    let [name, next, ..] = words else { return false };
    let is_name = crate::servers::tidy_name(name).as_deref() == Some(&name.to_lowercase());
    let goes_on = next == "--"
        || ["https://", "http://", "/", "./", "../"].iter().any(|start| next.starts_with(start))
        || STARTERS.contains(&next.as_str());
    is_name && goes_on && !STARTERS.contains(&name.as_str()) && !is_installed(name)
}

fn is_installed(program: &str) -> bool {
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path).any(|folder| folder.join(program).is_file())
}

fn assignment(word: &str) -> Option<(&str, &str)> {
    let (name, value) = word.split_once('=')?;
    let fits = !name.is_empty()
        && !name.starts_with(|c: char| c.is_ascii_digit())
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
    fits.then_some((name, value))
}

fn address(
    name: Option<&str>,
    url: &str,
    headers: &BTreeMap<String, String>,
    mut keys: Keys,
) -> Option<Draft> {
    let named = Draft::new(name, How::Address { url: url.to_owned(), headers: BTreeMap::new() });
    crate::servers::site(url)?;
    if name.is_none() {
        keys = Keys::new(named.called().as_deref());
    }
    let kept = headers.iter().map(|(name, value)| (name.clone(), keys.header(name, value)));
    let headers = kept.collect();
    let how = How::Address { url: keys.address(url), headers };
    Some(keys.draft(name, how))
}

fn program(name: Option<&str>, words: Vec<String>, set: Vec<(String, String)>) -> Option<Draft> {
    let plain = Keys::new(None).program(words.clone(), BTreeMap::new(), None)?;
    let called = name.map(str::to_owned).or_else(|| Draft::new(None, plain).called());
    let mut keys = Keys::new(called.as_deref());
    let mut variables = BTreeMap::new();
    for (name, value) in set {
        if let Some(value) = keys.variable(&name, &value) {
            variables.insert(name, value);
        }
    }
    let how = keys.program(words, variables, None)?;
    Some(keys.draft(name, how))
}

/// `claude mcp add-json linear '{…}'`
fn added_json(words: &[String]) -> Option<Draft> {
    let mut plain = words.iter().filter(|word| !word.starts_with('-'));
    let text = plain.clone().find(|word| word.trim_start().starts_with('{'))?;
    let name = plain.find(|word| *word != text && !SCOPES.contains(&word.as_str()))?;
    entry(Some(name), &json(text)?)
}

const SCOPES: [&str; 3] = ["user", "local", "project"];

/// `claude mcp add --transport http linear https://…`, and the same with a
/// program after the name.
fn added(words: Vec<String>, mut set: Vec<(String, String)>) -> Option<Draft> {
    let mut headers = BTreeMap::new();
    let mut plain: Vec<String> = Vec::new();
    let (mut url, mut bearer) = (None, None);
    let mut words = words.into_iter();
    while let Some(word) = words.next() {
        if word == "--" {
            plain.extend(words.by_ref());
            break;
        }
        // After a program's name, the words are the program's.
        let is_programs = plain.get(1).is_some_and(|first| !first.contains("://"));
        if is_programs || !word.starts_with('-') {
            plain.push(word);
            continue;
        }
        let (flag, value) = match word.split_once('=') {
            Some((flag, value)) => (flag.to_owned(), Some(value.to_owned())),
            None => (word, None),
        };
        let mut value = || value.clone().or_else(|| words.next());
        match flag.as_str() {
            "-e" | "--env" => {
                let value = value()?;
                let (name, value) = assignment(&value)?;
                set.push((name.to_owned(), value.to_owned()));
            }
            "-H" | "--header" => {
                let value = value()?;
                let (name, value) = value.split_once(':')?;
                headers.insert(name.trim().to_owned(), value.trim().to_owned());
            }
            "--url" => url = Some(value()?),
            "--bearer-token-env-var" => bearer = Some(value()?),
            "-s" | "--scope" | "-t" | "--transport" => _ = value()?,
            // Something this rv does not know could change what is meant.
            _ => return None,
        }
    }
    let mut plain = plain.into_iter();
    let name = plain.next()?;
    let words: Vec<String> = plain.collect();
    if let Some(variable) = bearer {
        headers.insert("Authorization".to_owned(), format!("Bearer ${{{variable}}}"));
    }
    let given = words.first().filter(|word| word.contains("://")).cloned();
    match url.or(given) {
        Some(url) => address(Some(&name), &url, &headers, Keys::new(Some(&name))),
        None => program(Some(&name), words, set),
    }
}

/// The words of a line as a shell reads them. `None` for a line that does
/// more than one thing.
fn words(text: &str) -> Option<Vec<String>> {
    let mut words = Vec::new();
    let mut word: Option<String> = None;
    let mut letters = text.chars();
    while let Some(c) = letters.next() {
        match c {
            '\\' => match letters.next()? {
                '\n' => {}
                c => word.get_or_insert_default().push(c),
            },
            '\'' => {
                let word = word.get_or_insert_default();
                loop {
                    match letters.next()? {
                        '\'' => break,
                        c => word.push(c),
                    }
                }
            }
            '"' => {
                let word = word.get_or_insert_default();
                loop {
                    match letters.next()? {
                        '"' => break,
                        '\\' => match letters.next()? {
                            c @ ('"' | '\\' | '$' | '`') => word.push(c),
                            '\n' => {}
                            c => word.extend(['\\', c]),
                        },
                        '`' => return None,
                        c => word.push(c),
                    }
                }
            }
            '\n' | ';' | '|' | '&' | '`' | '(' | ')' => return None,
            // `<your key>` is an example. A redirect has nothing in it.
            '<' | '>' if word.is_none() && c == '>' => return None,
            c if c.is_whitespace() => words.extend(word.take()),
            c => word.get_or_insert_default().push(c),
        }
    }
    words.extend(word);
    Some(words)
}
