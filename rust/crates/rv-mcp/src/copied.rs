//! Setups that people copy from a server's site, and what apps already have.
//!
//! Every site shows it differently: a piece of JSON for one app or another, a
//! line for the terminal, or only an address. All of them say the same few
//! things. A key inside is taken out here, so that it never gets into
//! `servers.json`.

mod entry;
mod line;

use serde_json::Value;

use crate::How;
pub use entry::entry;

/// A server that somebody described, before it is added.
#[derive(Debug, Clone)]
pub struct Draft {
    /// What it was called there.
    pub name: Option<String>,
    /// How it is reached. `${NAME}` is where a key goes.
    pub how: How,
    /// Keys that were in it, by the variable they are for.
    pub secrets: Vec<(String, rv_keys::Value)>,
    /// Variables it wants that were empty, or only an example.
    pub missing: Vec<String>,
    /// Whether it was switched off there.
    pub off: bool,
}

impl PartialEq for Draft {
    fn eq(&self, other: &Self) -> bool {
        let keys = |draft: &Self| {
            let keys =
                draft.secrets.iter().map(|(name, value)| (name.clone(), value.expose().to_owned()));
            keys.collect::<Vec<_>>()
        };
        (&self.name, &self.how, &self.missing, self.off)
            == (&other.name, &other.how, &other.missing, other.off)
            && keys(self) == keys(other)
    }
}

impl Draft {
    fn new(name: Option<&str>, how: How) -> Self {
        let name = name.map(str::to_owned);
        Self { name, how, secrets: Vec::new(), missing: Vec::new(), off: false }
    }

    /// A name for it: the one it came with, or what its address or its
    /// program is called.
    #[must_use]
    pub fn called(&self) -> Option<String> {
        let given = self.name.as_deref().and_then(crate::servers::tidy_name);
        given.or_else(|| crate::servers::tidy_name(&name_of(&self.how)?))
    }
}

/// What stands for a secret in an app's words, unlike anything a person or an
/// app writes there.
fn mark(name: &str) -> String {
    format!("${{rv keeps {name}}}")
}

/// An app's own words for a server, without the secrets that were found in
/// them.
#[must_use]
pub fn hide(entry: &Value, secrets: &[(String, rv_keys::Value)]) -> Value {
    each_text(entry, &|text| {
        let mut text = text.to_owned();
        for (name, value) in secrets.iter().filter(|(_, value)| !value.expose().is_empty()) {
            text = text.replace(value.expose(), &mark(name));
        }
        text
    })
}

/// The same words with the secrets in them again.
#[must_use]
pub fn fill(entry: &Value, secrets: &[(String, rv_keys::Value)]) -> Value {
    each_text(entry, &|text| {
        let mut text = text.to_owned();
        for (name, value) in secrets {
            text = text.replace(&mark(name), value.expose());
        }
        text
    })
}

fn each_text(value: &Value, with: &impl Fn(&str) -> String) -> Value {
    match value {
        Value::String(text) => with(text).into(),
        Value::Array(all) => all.iter().map(|value| each_text(value, with)).collect(),
        Value::Object(all) => {
            all.iter().map(|(name, value)| (name.clone(), each_text(value, with))).collect()
        }
        other => other.clone(),
    }
}

/// The servers in a text that a person copied, or none.
#[must_use]
pub fn read(text: &str) -> Vec<Draft> {
    let text = text.trim().trim_matches('`').trim();
    if text.is_empty() || text.len() > 100_000 {
        return Vec::new();
    }
    if let Some(all) = json(text).map(|value| entry::all(&value)).filter(|all| !all.is_empty()) {
        return all;
    }
    if let Ok(settings) = text.parse::<toml::Table>() {
        let all = serde_json::to_value(settings).map(|value| entry::all(&value));
        if let Some(all) = all.ok().filter(|all| !all.is_empty()) {
            return all;
        }
    }
    line::read(text).into_iter().collect()
}

/// The server in some words that a person typed to rv.
#[must_use]
pub fn typed(words: &[String]) -> Option<Draft> {
    match words {
        [one] => line::read(one).or_else(|| line::typed(vec![one.clone()], true)),
        words => line::typed(words.to_vec(), true),
    }
}

/// JSON as people copy it: whole, or only the lines in the middle, with a
/// comma at the end and comments between.
fn json(text: &str) -> Option<Value> {
    let clean = without_comments(text);
    let clean = clean.trim().trim_end_matches(',');
    serde_json::from_str(clean).or_else(|_| serde_json::from_str(&format!("{{{clean}}}"))).ok()
}

/// Takes comments out, and commas before a closing bracket.
pub(crate) fn without_comments(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut letters = text.chars().peekable();
    let mut quoted = false;
    while let Some(c) = letters.next() {
        match c {
            '\\' if quoted => {
                out.push(c);
                out.extend(letters.next());
                continue;
            }
            '"' => quoted = !quoted,
            '/' if !quoted && letters.peek() == Some(&'/') => {
                while letters.peek().is_some_and(|c| *c != '\n') {
                    letters.next();
                }
                continue;
            }
            '/' if !quoted && letters.peek() == Some(&'*') => {
                let mut before = ' ';
                letters.next();
                for c in letters.by_ref() {
                    if before == '*' && c == '/' {
                        break;
                    }
                    before = c;
                }
                continue;
            }
            '}' | ']' if !quoted => {
                let end = out.trim_end();
                if let Some(end) = end.strip_suffix(',') {
                    out.truncate(end.len());
                }
            }
            _ => {}
        }
        out.push(c);
    }
    out
}

/// `linear` for `https://mcp.linear.app/mcp`, `playwright` for a program that
/// runs `@playwright/mcp`.
fn name_of(how: &How) -> Option<String> {
    match how {
        How::Address { .. } => {
            let host = how.site()?.host;
            let mut parts: Vec<&str> = host.split('.').collect();
            // The end says little: `.app`, `.co.uk`.
            parts.pop();
            let is_end = |part: &&str| ["co", "com", "org", "net", "ac"].contains(part);
            if parts.len() > 1 && parts.last().is_some_and(is_end) {
                parts.pop();
            }
            parts.last().map(|part| (*part).to_owned())
        }
        How::Program { program, arguments, .. } => {
            let runs_others = ["npx", "bunx", "uvx", "uv", "pnpm", "yarn", "node", "bun", "deno"]
                .contains(&file_name(program))
                || file_name(program).starts_with("python")
                || file_name(program) == "docker";
            let says = |word: &&String| !word.starts_with('-') && !word.contains('=');
            let steps = ["run", "dlx", "tool", "exec", "x"];
            let mut words = arguments.iter().filter(says).filter(|w| !steps.contains(&w.as_str()));
            let what = if runs_others { words.next()? } else { program };
            Some(name_of_package(what))
        }
    }
}

fn file_name(program: &str) -> &str {
    program.rsplit('/').next().unwrap_or(program)
}

/// `@modelcontextprotocol/server-memory@latest` is `memory`, `@playwright/mcp`
/// is `playwright` and `mcp-server-git` is `git`.
fn name_of_package(package: &str) -> String {
    let from = usize::from(package.starts_with('@'));
    let end = package.get(from..).and_then(|rest| rest.find(['@', '='])).map(|at| at + from);
    let bare = end.and_then(|end| package.get(..end)).unwrap_or(package);
    let mut parts = bare.trim_start_matches('@').rsplit('/');
    let is_plain = |word: &str| ["mcp", "server", "mcpserver", ""].contains(&word);
    let tidy = |part: &str| {
        let part = part.trim_end_matches(".js").trim_end_matches(".py").replace(['.', '_'], "-");
        part.split('-').filter(|word| !is_plain(&word.to_lowercase())).collect::<Vec<_>>().join("-")
    };
    parts.find_map(|part| Some(tidy(part)).filter(|name| !name.is_empty())).unwrap_or_default()
}

#[cfg(test)]
mod tests;
