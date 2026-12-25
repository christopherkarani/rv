//! One server in an app's settings. All apps write nearly the same.

use std::collections::BTreeMap;
use std::path::PathBuf;

use rv_core::redact;
use serde_json::{Map, Value};

use super::Draft;
use crate::How;

/// Where apps keep their servers: Claude, Cursor and most others, VS Code,
/// OpenCode, Codex, Zed.
const LISTS: [&str; 5] = ["mcpServers", "servers", "mcp", "mcp_servers", "context_servers"];

/// Every server in some settings, or in a part of them.
pub(super) fn all(value: &Value) -> Vec<Draft> {
    let Some(settings) = value.as_object() else { return Vec::new() };
    if let Some(one) = entry(settings.get("name").and_then(Value::as_str), value) {
        return vec![one];
    }
    if let Some(list) = LISTS.iter().find_map(|list| settings.get(*list)) {
        return all(list);
    }
    settings.iter().filter_map(|(name, value)| entry(Some(name), value)).collect()
}

/// One server as an app has it, or `None` when it is something else.
#[must_use]
pub fn entry(name: Option<&str>, value: &Value) -> Option<Draft> {
    let all = value.as_object()?;
    let text = |names: &[&str]| {
        names.iter().find_map(|name| all.get(*name)?.as_str()).filter(|text| !text.is_empty())
    };
    let mut keys = Keys::new(name);
    let how = if let Some(url) = text(&["url", "serverUrl", "httpUrl", "uri"]) {
        if !url.starts_with("https://") && !url.starts_with("http://") {
            return None;
        }
        let mut headers = BTreeMap::new();
        for (name, value) in map(all, &["headers", "http_headers"]) {
            let value = keys.header(&name, &value);
            headers.insert(name, value);
        }
        if let Some(variable) = text(&["bearer_token_env_var"]) {
            keys.miss(variable);
            headers.insert("Authorization".to_owned(), format!("Bearer ${{{variable}}}"));
        }
        for (name, variable) in map(all, &["env_http_headers"]) {
            keys.miss(&variable);
            headers.insert(name, format!("${{{variable}}}"));
        }
        How::Address { url: keys.address(url), headers }
    } else {
        // OpenCode has the program and its words in one list.
        let mut words: Vec<String> = match all.get("command")? {
            Value::String(program) => vec![program.clone()],
            Value::Array(words) => words.iter().filter_map(string).collect(),
            _ => return None,
        };
        words.extend(
            all.get("args").and_then(Value::as_array).into_iter().flatten().filter_map(string),
        );
        // How the same thing is written for Windows.
        if words.first().is_some_and(|word| word == "cmd")
            && words.get(1).is_some_and(|w| w == "/c")
        {
            words.drain(..2);
        }
        let mut variables = BTreeMap::new();
        for (name, value) in map(all, &["env", "environment"]) {
            if let Some(value) = keys.variable(&name, &value) {
                variables.insert(name, value);
            }
        }
        for name in all.get("env_vars").and_then(Value::as_array).into_iter().flatten() {
            name.as_str().into_iter().for_each(|name| keys.miss(name));
        }
        let folder = text(&["cwd"]).map(PathBuf::from);
        keys.program(words, variables, folder)?
    };
    let is = |name: &str, wanted: bool| all.get(name).and_then(Value::as_bool) == Some(wanted);
    let off = is("disabled", true) || is("enabled", false);
    Some(Draft { off, ..keys.draft(name, how) })
}

fn string(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.clone()),
        Value::Number(number) => Some(number.to_string()),
        Value::Bool(yes) => Some(yes.to_string()),
        _ => None,
    }
}

fn map(all: &Map<String, Value>, names: &[&str]) -> Vec<(String, String)> {
    let found = names.iter().find_map(|name| all.get(*name)?.as_object());
    let pairs = found.into_iter().flatten();
    pairs.filter_map(|(name, value)| Some((name.clone(), string(value)?))).collect()
}

/// Takes the keys out of a setup, and leaves `${NAME}` where they were.
pub(super) struct Keys {
    /// What a key without a name of its own is called after.
    server: String,
    secrets: Vec<(String, rv_keys::Value)>,
    missing: Vec<String>,
}

impl Keys {
    pub(super) fn new(server: Option<&str>) -> Self {
        let server = server.unwrap_or("mcp").to_uppercase();
        let server = server.replace(|c: char| !c.is_ascii_alphanumeric(), "_");
        let digit = server.starts_with(|c: char| c.is_ascii_digit());
        let server = if digit { format!("_{server}") } else { server };
        Self { server, secrets: Vec::new(), missing: Vec::new() }
    }

    pub(super) fn draft(self, name: Option<&str>, how: How) -> Draft {
        Draft { secrets: self.secrets, missing: self.missing, ..Draft::new(name, how) }
    }

    pub(super) fn miss(&mut self, variable: &str) {
        if !self.missing.iter().any(|known| known == variable) {
            self.missing.push(variable.to_owned());
        }
    }

    fn keep(&mut self, variable: &str, value: &str) {
        if !self.secrets.iter().any(|(known, _)| known == variable) {
            self.secrets.push((variable.to_owned(), rv_keys::Value::new(value.to_owned())));
        }
    }

    /// What stays of a variable's value in the setup, if anything.
    pub(super) fn variable(&mut self, name: &str, value: &str) -> Option<String> {
        if let Some(other) = reference(value) {
            // `KEY=${KEY}` says no more than that it wants one.
            self.miss(&other);
            return (other != name).then(|| format!("${{{other}}}"));
        }
        if !is_secret(name, if value.is_empty() { "x" } else { value }) {
            return Some(value.to_owned());
        }
        if is_example(value) {
            self.miss(name);
        } else {
            self.keep(name, value);
        }
        None
    }

    /// What stays of a header.
    pub(super) fn header(&mut self, name: &str, value: &str) -> String {
        let (before, value) = match value.split_once(' ') {
            Some((kind, rest))
                if ["bearer", "basic", "token"].contains(&kind.to_lowercase().as_str()) =>
            {
                (format!("{kind} "), rest.trim())
            }
            _ => (String::new(), value.trim()),
        };
        if let Some(variable) = reference(value) {
            self.miss(&variable);
            return format!("{before}${{{variable}}}");
        }
        if before.is_empty() && !is_secret(name, value) {
            return value.to_owned();
        }
        let variable = format!("{}_KEY", self.server);
        if is_example(value) {
            self.miss(&variable);
        } else {
            self.keep(&variable, value);
        }
        format!("{before}${{{variable}}}")
    }

    /// What stays of an address: `?apiKey=…` is a key too.
    pub(super) fn address(&mut self, url: &str) -> String {
        let Some((start, query)) = url.split_once('?') else { return url.to_owned() };
        let parts: Vec<String> = query.split('&').map(|part| self.assigned(part)).collect();
        format!("{start}?{}", parts.join("&"))
    }

    /// `name=value` in an address or a program's words.
    fn assigned(&mut self, part: &str) -> String {
        let Some((name, value)) = part.split_once('=') else { return part.to_owned() };
        let plain = name.trim_start_matches('-');
        if value.is_empty() || (!is_secret(plain, value) && reference(value).is_none()) {
            return part.to_owned();
        }
        format!("{name}={}", self.named(plain, value))
    }

    /// `${NAME}` for a value whose name is only a flag's or a parameter's.
    fn named(&mut self, name: &str, value: &str) -> String {
        if let Some(variable) = reference(value) {
            self.miss(&variable);
            return format!("${{{variable}}}");
        }
        let mut variable = String::new();
        let mut small = false;
        for c in name.chars() {
            if c.is_ascii_uppercase() && small {
                variable.push('_');
            }
            small = c.is_ascii_lowercase();
            variable.push(if c.is_ascii_alphanumeric() { c.to_ascii_uppercase() } else { '_' });
        }
        // `--api-key` alone does not say whose.
        if !variable.starts_with(&self.server) {
            variable = format!("{}_{variable}", self.server);
        }
        if is_example(value) {
            self.miss(&variable);
        } else {
            self.keep(&variable, value);
        }
        format!("${{{variable}}}")
    }

    /// A program with its words, or the address behind a program that only
    /// passes everything on to one.
    pub(super) fn program(
        &mut self,
        words: Vec<String>,
        variables: BTreeMap<String, String>,
        folder: Option<PathBuf>,
    ) -> Option<How> {
        if let Some(how) = self.passed_on(&words) {
            return Some(how);
        }
        let mut words = words.into_iter();
        let program = words.next().filter(|program| !program.trim().is_empty())?;
        let mut arguments: Vec<String> = Vec::new();
        for word in words {
            let flag =
                arguments.last().filter(|flag| flag.starts_with("--") && !flag.contains('='));
            let kept = match flag.cloned() {
                Some(flag) if !word.starts_with('-') && is_secret(&flag, &word) => {
                    self.named(flag.trim_start_matches('-'), &word)
                }
                _ if word.contains('=') => self.assigned(&word),
                _ if is_secret("", &word) => self.named("url", &word),
                _ => word,
            };
            arguments.push(kept);
        }
        Some(How::Program { program, arguments, variables, folder })
    }

    /// `npx mcp-remote https://…` was how apps without addresses reached one.
    fn passed_on(&mut self, words: &[String]) -> Option<How> {
        let at = words
            .iter()
            .position(|word| word == "mcp-remote" || word.starts_with("mcp-remote@"))?;
        let mut rest = words.get(at + 1..)?.iter();
        let url = rest.next().filter(|url| url.starts_with("https://"))?;
        let mut headers = BTreeMap::new();
        while let Some(word) = rest.next() {
            // Anything else would be lost.
            let (name, value) = rest.next().filter(|_| word == "--header")?.split_once(':')?;
            let value = self.header(name, value.trim());
            headers.insert(name.to_owned(), value);
        }
        Some(How::Address { url: self.address(url), headers })
    }
}

/// Whether a value in a setup is a secret. A `…_KEY` that some server wants is
/// one, also where the same name in a command may be a key of a table.
fn is_secret(name: &str, value: &str) -> bool {
    // `REQUIRE_API_KEY=true` holds none.
    let is_switch = ["true", "false", "yes", "no", "on", "off"].contains(&value)
        || value.len() < 6 && !value.is_empty() && value.bytes().all(|b| b.is_ascii_digit());
    if is_switch {
        return false;
    }
    let ends = name.to_lowercase();
    let ends = ["key", "pat", "dsn"].iter().any(|end| {
        ends.strip_suffix(end)
            .is_some_and(|rest| rest.is_empty() || rest.ends_with(['_', '-', '.']))
            || name.ends_with("Key")
    });
    let is_path = value.starts_with(['/', '~', '.']);
    redact::is_secret(name, value) || ends && !is_path && !value.contains(char::is_whitespace)
}

/// The variable in `$KEY`, `${KEY}`, `${env:KEY}`, `{env:KEY}` and
/// `${input:key}`.
fn reference(value: &str) -> Option<String> {
    let value = value.trim();
    let inside = match value.strip_prefix('$') {
        Some(rest) => rest.strip_prefix('{').map_or(Some(rest), |rest| rest.strip_suffix('}'))?,
        None => value.strip_prefix("{env:")?.strip_suffix('}')?,
    };
    let (inside, _) = inside.split_once(":-").unwrap_or((inside, ""));
    let name = inside.trim_start_matches("env:").trim_start_matches("input:");
    let name = name.replace('-', "_").to_uppercase();
    let fits = name.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
    fits.then_some(name)
}

/// Whether a value only shows where one goes: `YOUR_API_KEY`, `<token>`,
/// `sk-...`, `xxxx`.
fn is_example(value: &str) -> bool {
    let value = value.trim();
    let low = value.to_lowercase();
    let word =
        |word: &str| low.split(|c: char| !c.is_ascii_alphanumeric()).any(|part| part == word);
    value.len() < 6
        || value.starts_with(['<', '[', '{'])
        || value.ends_with("...")
        || value.contains('…')
        || word("your")
        || word("example")
        || word("placeholder")
        || low.contains("xxxx")
        || low.contains("****")
        || low.starts_with("your")
        || low.contains("_here")
        || low.contains("-here")
}
