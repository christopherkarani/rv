//! Edits a JSON file as text: what a person wrote stays as they wrote it.
//!
//! Agents' settings may hold comments, trailing commas, single quotes and
//! names without quotes. A JSON library would lose all of that, so this
//! module only finds out where things are, and adds or cuts out one piece.

use std::ops::Range;

use serde_json::{Map, Value};

/// Deeper than any settings file.
const DEEPEST: usize = 64;

/// A value and where it stands.
#[derive(Debug)]
pub(super) struct Node {
    at: Range<usize>,
    what: What,
}

#[derive(Debug)]
enum What {
    Object(Vec<Item>),
    List(Vec<Item>),
    Plain(Value),
}

/// One item of a list, or one `"name": value` of an object.
#[derive(Debug)]
pub(super) struct Item {
    at: Range<usize>,
    /// Where the comma after it is.
    comma: Option<usize>,
    name: Option<String>,
    pub(super) value: Node,
}

/// What to add.
#[derive(Debug, Clone)]
pub(super) enum New {
    /// At the end of a list.
    Item(Value),
    /// Into an object.
    Member(&'static str, Value),
}

impl Node {
    /// The value under a name. The last one counts when there are two.
    pub(super) fn get(&self, name: &str) -> Option<&Self> {
        let What::Object(items) = &self.what else { return None };
        items.iter().rev().find(|i| i.name.as_deref() == Some(name)).map(|item| &item.value)
    }

    /// The value at the end of a row of names.
    pub(super) fn at(&self, names: &[&str]) -> Option<&Self> {
        names.iter().try_fold(self, |node, name| node.get(name))
    }

    /// What is in a list, and nothing for anything else.
    pub(super) fn list(&self) -> &[Item] {
        if let What::List(items) = &self.what { items } else { &[] }
    }

    fn items(&self) -> &[Item] {
        match &self.what {
            What::Object(items) | What::List(items) => items,
            What::Plain(_) => &[],
        }
    }

    pub(super) fn is_empty(&self) -> bool {
        self.items().is_empty()
    }

    /// The names in an object.
    pub(super) fn names(&self) -> impl Iterator<Item = &str> {
        self.items().iter().filter_map(|item| item.name.as_deref())
    }

    /// The same as an ordinary JSON value.
    pub(super) fn value(&self) -> Value {
        match &self.what {
            What::Object(items) => {
                let mut all = Map::new();
                for item in items {
                    all.insert(item.name.clone().unwrap_or_default(), item.value.value());
                }
                Value::Object(all)
            }
            What::List(items) => items.iter().map(|item| item.value.value()).collect(),
            What::Plain(value) => value.clone(),
        }
    }
}

/// Finds out where everything is.
pub(super) fn parse(text: &str) -> Result<Node, String> {
    let mut reader = Reader { text, at: 0, depth: 0 };
    if text.starts_with('\u{feff}') {
        reader.at = '\u{feff}'.len_utf8();
    }
    let root = reader.value()?;
    reader.skip()?;
    if reader.at < text.len() { Err(reader.odd()) } else { Ok(root) }
}

struct Reader<'a> {
    text: &'a str,
    at: usize,
    depth: usize,
}

impl Reader<'_> {
    fn rest(&self) -> &str {
        self.text.get(self.at..).unwrap_or("")
    }

    fn next(&self) -> Option<char> {
        self.rest().chars().next()
    }

    fn odd(&self) -> String {
        let line = self.text.get(..self.at).unwrap_or("").matches('\n').count() + 1;
        format!("line {line} is not JSON")
    }

    /// Skips space and comments.
    fn skip(&mut self) -> Result<(), String> {
        loop {
            let rest = self.rest();
            let length = if rest.starts_with("//") {
                rest.find('\n').unwrap_or(rest.len())
            } else if rest.starts_with("/*") {
                rest.find("*/").ok_or_else(|| self.odd())? + 2
            } else {
                match rest.chars().next() {
                    Some(c) if c.is_whitespace() => c.len_utf8(),
                    _ => return Ok(()),
                }
            };
            self.at += length;
        }
    }

    fn value(&mut self) -> Result<Node, String> {
        self.skip()?;
        let start = self.at;
        let what = match self.next() {
            Some(open @ ('{' | '[')) => {
                self.depth += 1;
                if self.depth > DEEPEST {
                    return Err("it is nested too deeply".to_owned());
                }
                let items = self.items(open == '{')?;
                self.depth -= 1;
                if open == '{' { What::Object(items) } else { What::List(items) }
            }
            Some('"' | '\'') => What::Plain(Value::String(self.string()?)),
            _ => {
                let word = self.word()?;
                What::Plain(serde_json::from_str(&word).unwrap_or(Value::String(word)))
            }
        };
        Ok(Node { at: start..self.at, what })
    }

    fn items(&mut self, named: bool) -> Result<Vec<Item>, String> {
        let close = if named { '}' } else { ']' };
        let mut items = Vec::new();
        self.at += 1;
        loop {
            self.skip()?;
            if self.next() == Some(close) {
                self.at += 1;
                return Ok(items);
            }
            let start = self.at;
            let name = if named { Some(self.name()?) } else { None };
            let value = self.value()?;
            let end = self.at;
            self.skip()?;
            let comma = (self.next() == Some(',')).then_some(self.at);
            match (comma, self.next()) {
                (Some(_), _) => self.at += 1,
                (None, Some(next)) if next == close => {}
                _ => return Err(self.odd()),
            }
            items.push(Item { at: start..end, comma, name, value });
        }
    }

    fn name(&mut self) -> Result<String, String> {
        let name = match self.next() {
            Some('"' | '\'') => self.string()?,
            _ => self.word()?,
        };
        self.skip()?;
        if self.next() != Some(':') {
            return Err(self.odd());
        }
        self.at += 1;
        Ok(name)
    }

    fn string(&mut self) -> Result<String, String> {
        let quote = self.next().unwrap_or('"');
        let mut escaped = false;
        let mut chars = self.rest().char_indices().skip(1);
        let end = chars.find_map(|(at, c)| {
            let ends = c == quote && !escaped;
            escaped = c == '\\' && !escaped;
            ends.then_some(at)
        });
        let Some(end) = end else { return Err(self.odd()) };
        let written = self.rest().get(1..end).unwrap_or("").to_owned();
        self.at += end + 1;
        let as_json = if quote == '"' { written.clone() } else { written.replace('"', "\\\"") };
        Ok(serde_json::from_str(&format!("\"{as_json}\"")).unwrap_or(written))
    }

    /// A number, `true`, or a name without quotes.
    fn word(&mut self) -> Result<String, String> {
        let is_part = |c: char| c.is_alphanumeric() || matches!(c, '_' | '$' | '.' | '+' | '-');
        let rest = self.rest();
        let end = rest.find(|c| !is_part(c)).unwrap_or(rest.len());
        let word = rest.get(..end).filter(|word| !word.is_empty());
        let word = word.ok_or_else(|| self.odd())?.to_owned();
        self.at += end;
        Ok(word)
    }
}

/// The text with one thing added under `names`. What is missing on the way
/// there is made.
pub(super) fn add(text: &str, names: &[&'static str], new: &New) -> Result<String, String> {
    let root = parse(text)?;
    let mut node = &root;
    for (at, name) in names.iter().enumerate() {
        if !matches!(node.what, What::Object(_)) {
            return Err(format!("{name} is not where rv expects it"));
        }
        let Some(next) = node.get(name) else {
            let inside = names.get(at + 1..).unwrap_or(&[]);
            let value = match new {
                New::Item(value) => Value::Array(vec![value.clone()]),
                New::Member(name, value) => object(name, value.clone()),
            };
            let value = inside.iter().rev().fold(value, |value, name| object(name, value));
            return Ok(put(text, node, Some(name), &value));
        };
        node = next;
    }
    match (new, &node.what) {
        (New::Item(value), What::List(_)) => Ok(put(text, node, None, value)),
        (New::Member(name, value), What::Object(_)) => Ok(put(text, node, Some(name), value)),
        _ => Err(format!("{} is not what rv expects there", names.last().unwrap_or(&"it"))),
    }
}

fn object(name: &str, value: Value) -> Value {
    Value::Object(Map::from_iter([(name.to_owned(), value)]))
}

/// Writes a value as the last one of a list or an object.
fn put(text: &str, into: &Node, name: Option<&str>, value: &Value) -> String {
    let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let unit = unit(text);
    let written = |indent: Option<&str>| {
        let value = match indent {
            Some(indent) => pretty(value, &unit).replace('\n', &format!("{newline}{indent}")),
            None => value.to_string(),
        };
        let space = if indent.is_some() || text.contains(": ") { " " } else { "" };
        name.map_or(value.clone(), |name| format!("{}:{space}{value}", Value::from(name)))
    };
    let mut out = text.to_owned();
    let Some(last) = into.items().last() else {
        let outer = indent(text, into.at.start);
        let inner = format!("{outer}{unit}");
        let start = into.at.start + 1;
        let is_open = text.get(start..into.at.end).is_some_and(|inside| inside.contains('\n'));
        let end = if is_open { String::new() } else { format!("{newline}{outer}") };
        let start = if is_open { after_comment(text, start) } else { start };
        out.insert_str(start, &format!("{newline}{inner}{}{end}", written(Some(&inner))));
        return out;
    };
    let line = own_line(text, last.at.start);
    let before = match line {
        Some(indent) => format!("{newline}{indent}"),
        None if text.contains(", ") || text.contains(": ") => " ".to_owned(),
        None => String::new(),
    };
    // A person who ends every item with a comma gets one here too.
    let after = if last.comma.is_some() { "," } else { "" };
    let start = last.comma.map_or(last.at.end, |comma| comma + 1);
    let start = if line.is_some() { after_comment(text, start) } else { start };
    out.insert_str(start, &format!("{before}{}{after}", written(line)));
    if last.comma.is_none() {
        out.insert(last.at.end, ',');
    }
    out
}

/// The text without the items for which `ours` is true, in the list or the
/// object under `names`.
pub(super) fn cut(
    text: &str,
    names: &[&str],
    ours: impl Fn(Option<&str>, &Value) -> bool,
) -> Result<String, String> {
    let mut text = text.to_owned();
    loop {
        let root = parse(&text)?;
        let Some(node) = root.at(names) else { return Ok(text) };
        let items = node.items();
        let at = items.iter().position(|item| ours(item.name.as_deref(), &item.value.value()));
        let Some(at) = at else { return Ok(text) };
        cut_one(&mut text, node, at);
    }
}

fn cut_one(text: &mut String, node: &Node, at: usize) {
    let items = node.items();
    let Some(item) = items.get(at) else { return };
    let before = at.checked_sub(1).and_then(|at| items.get(at));
    let start = text.get(..item.at.start).map_or(0, |before| before.trim_end().len());
    let mut end = item.comma.map_or(item.at.end, |comma| comma + 1);
    if items.len() == 1 {
        // What is left between the brackets, when it is only space.
        let rest = text.get(end..node.at.end - 1).unwrap_or("x");
        if rest.trim().is_empty() && start == node.at.start + 1 {
            end = node.at.end - 1;
        }
    }
    text.replace_range(start..end, "");
    let last = at + 1 == items.len();
    if let Some(comma) = before.and_then(|before| before.comma)
        && last
        && item.comma.is_none()
    {
        text.remove(comma);
    }
}

/// Whether an object holds nothing, or does not exist.
pub(super) fn is_bare(text: &str, names: &[&str]) -> bool {
    parse(text).is_ok_and(|root| root.at(names).is_none_or(Node::is_empty))
}

/// The space before what stands at `at`, when nothing else is on its line.
fn own_line(text: &str, at: usize) -> Option<&str> {
    let before = text.get(..at)?;
    let line = before.get(before.rfind('\n')? + 1..)?;
    line.trim().is_empty().then_some(line)
}

/// The space at the start of the line that `at` is on.
fn indent(text: &str, at: usize) -> &str {
    let before = text.get(..at).unwrap_or("");
    let start = before.rfind('\n').map_or(0, |at| at + 1);
    let line = text.get(start..).unwrap_or("");
    let end = line.find(|c| c != ' ' && c != '\t').unwrap_or(0);
    line.get(..end).unwrap_or("")
}

/// One step of indentation in this file.
fn unit(text: &str) -> String {
    let first = text.lines().skip(1).find_map(|line| {
        let end = line.find(|c| c != ' ' && c != '\t').filter(|end| *end > 0)?;
        line.get(..end)
    });
    first.unwrap_or("  ").to_owned()
}

/// Past a comment on the same line, which belongs to what is before it.
fn after_comment(text: &str, at: usize) -> usize {
    let line = text.get(at..).unwrap_or("").split('\n').next().unwrap_or("");
    let line = line.strip_suffix('\r').unwrap_or(line);
    let rest = line.trim_start();
    let is_comment =
        rest.starts_with("//") || rest.starts_with("/*") && rest.trim_end().ends_with("*/");
    if is_comment { at + line.len() } else { at }
}

fn pretty(value: &Value, unit: &str) -> String {
    let mut out = Vec::new();
    let format = serde_json::ser::PrettyFormatter::with_indent(unit.as_bytes());
    let mut writer = serde_json::Serializer::with_formatter(&mut out, format);
    match serde::Serialize::serialize(value, &mut writer) {
        Ok(()) => String::from_utf8_lossy(&out).into_owned(),
        Err(_) => value.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    const HOOKS: [&str; 2] = ["hooks", "PreToolUse"];

    fn ours() -> Value {
        json!({"hooks": [{"command": "rv"}]})
    }

    fn there_and_back(text: &str) -> String {
        let added = add(text, &HOOKS, &New::Item(ours())).unwrap();
        let list = parse(&added).unwrap();
        let list = list.at(&HOOKS).unwrap().value();
        assert_eq!(list.as_array().unwrap().last(), Some(&ours()), "{added}");
        // Everything that was there is there, in the same order.
        let mut rest = added.chars();
        for c in text.chars() {
            assert!(rest.any(|there| there == c), "{c:?} is gone from {added}");
        }
        let back = cut(&added, &HOOKS, |_, value| *value == ours()).unwrap();
        assert!(parse(&back).is_ok(), "{back}");
        back
    }

    #[test]
    fn other_peoples_hooks_stay() {
        for text in [
            "{\n  \"hooks\": {\n    \"PreToolUse\": [\n      { \"hooks\": [] }\n    ]\n  }\n}\n",
            "{\n\t\"hooks\": {\n\t\t\"PreToolUse\": [\n\t\t\t1,\n\t\t\t2\n\t\t]\n\t},\n\t\"a\": 1\n}",
            "{\"hooks\":{\"PreToolUse\":[1]}}",
            "{\"a\": 1, \"hooks\": {\"PreToolUse\": [1, 2]}}\n",
            "// mine\n{\n  // the hooks\n  hooks: {\n    'PreToolUse': [\n      1, // one\n      \
             2, // two\n    ],\n  },\n}\n",
            "{\n  \"hooks\": {\n    \"PreToolUse\": [\n      1 // one\n    ]\n  }\n}\n",
            "{\r\n  \"hooks\": {\r\n    \"PreToolUse\": [\r\n      1\r\n    ]\r\n  }\r\n}\r\n",
            "\u{feff}{\n  \"hooks\": {\n    \"PreToolUse\": []\n  }\n}\n",
        ] {
            assert_eq!(there_and_back(text), text);
        }
    }

    #[test]
    fn what_is_missing_is_made() {
        let text = "{\n    \"model\": \"x\", // the big one\n    \"zeta\": {\"a\": [1]}\n}\n";
        let added = add(text, &HOOKS, &New::Item(json!({"a": 1}))).unwrap();
        assert_eq!(
            added,
            "{\n    \"model\": \"x\", // the big one\n    \"zeta\": {\"a\": [1]},\n    \"hooks\": \
             {\n        \"PreToolUse\": [\n            {\n                \"a\": 1\n            \
             }\n        ]\n    }\n}\n"
        );
        assert_eq!(cut(&added, &[], |name, _| name == Some("hooks")).unwrap(), text);
        let empty = add("{}", &["plugins"], &New::Member("rv", json!({"on": true}))).unwrap();
        assert_eq!(
            parse(&empty).unwrap().value(),
            json!({"plugins": {"rv": {"on": true}}}),
            "{empty}"
        );
    }

    #[test]
    fn nonsense_is_left_alone() {
        for text in ["", "{", "{\"a\" 1}", "[1", "{\"a\": 1} x", "{\"a\": \"b}", "/* {}"] {
            assert!(parse(text).is_err(), "{text}");
        }
        assert!(parse(&"[".repeat(100_000)).is_err());
        assert!(add("[]", &HOOKS, &New::Item(ours())).is_err());
        assert!(add("{\"hooks\": 1}", &HOOKS, &New::Item(ours())).is_err());
        assert!(add("{\"hooks\": {\"PreToolUse\": {}}}", &HOOKS, &New::Item(ours())).is_err());
    }
}
