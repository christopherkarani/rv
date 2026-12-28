//! Shell commands inside the input of a database client: `.shell` in
//! sqlite3, `\!` and `COPY … PROGRAM` in psql, `system` in mysql, `!!` in
//! sqlcmd.

use super::Effects;
use crate::RedirectKind;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Client {
    Sqlite,
    Psql,
    Mysql,
    Sqlcmd,
}

impl Client {
    pub(super) fn named(program: &str) -> Option<Self> {
        Some(match program {
            "sqlite3" | "sqlite" | "duckdb" => Self::Sqlite,
            "psql" => Self::Psql,
            "mysql" | "mariadb" => Self::Mysql,
            "sqlcmd" => Self::Sqlcmd,
            _ => return None,
        })
    }
}

/// Reads the client's input. Strings and comments are skipped, so
/// `SELECT 'system rm -rf /'` runs nothing.
pub(super) fn effects(text: &str, client: Client, out: &mut Effects) {
    let mut rest = text;
    let mut starts_line = true;
    let mut before = ' ';
    while let Some(c) = rest.chars().next() {
        let line = || rest.split('\n').next().unwrap_or("");
        if starts_line && !c.is_whitespace() {
            starts_line = false;
            if at_line_start(line(), client, out).is_some() {
                rest = rest.get(line().len()..).unwrap_or("");
                continue;
            }
        }
        starts_line |= c == '\n';
        if client == Client::Psql
            && let Some(command) = copy_program(before, rest)
        {
            out.scripts.push(command);
        }
        before = c;
        let used = match c {
            '\\' if client == Client::Psql
                || rest.starts_with("\\!")
                || rest.starts_with("\\P") =>
            {
                backslash(line().get(1..).unwrap_or(""), client, out) + 1
            }
            '\'' | '"' | '`' => quoted(rest, c, client == Client::Mysql),
            '-' if rest.starts_with("--") => line().len(),
            '#' if client == Client::Mysql => line().len(),
            '/' if rest.starts_with("/*") => rest.find("*/").map_or(rest.len(), |end| end + 2),
            '$' if client == Client::Psql => dollar_quoted(rest),
            c => c.len_utf8(),
        };
        rest = rest.get(used..).unwrap_or("");
    }
}

/// `COPY t TO PROGRAM 'gzip > x'` runs that on the database's computer.
fn copy_program(before: char, rest: &str) -> Option<String> {
    let word = rest.get(..7).filter(|word| word.eq_ignore_ascii_case("program"))?;
    let after = rest.get(word.len()..)?.trim_start();
    let quote = after.trim_start_matches(['e', 'E']);
    let is_word = !before.is_alphanumeric() && !matches!(before, '_' | '.');
    (is_word && quote.starts_with(['\'', '$'])).then_some(())?;
    if quote.starts_with('$') {
        let tag = dollar_quoted(quote);
        let inner = quote.get(..tag)?.trim_matches('$');
        return Some(inner.to_owned());
    }
    // Two quotes in a string are one.
    let mut command = String::new();
    let mut chars = quote.get(1..)?.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\'' && chars.next_if_eq(&'\'').is_none() {
            break;
        }
        command.push(c);
    }
    Some(command)
}

/// Commands that must stand first on a line. `None` when there is none.
fn at_line_start(line: &str, client: Client, out: &mut Effects) -> Option<()> {
    let (word, rest) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
    match client {
        Client::Sqlite => {
            // Any start of a name will do: `.sh`, `.sys`.
            let is = |names: &[&str]| {
                word.strip_prefix('.')
                    .is_some_and(|w| w.len() > 1 && names.iter().any(|name| name.starts_with(w)))
            };
            let words = words(rest);
            let file = words.iter().find(|w| !w.starts_with('-'));
            if is(&["shell", "system"]) {
                // The client takes the quotes off and puts them back only
                // around words with a space.
                let spell =
                    |w: &String| if w.contains(' ') { format!("\"{w}\"") } else { w.clone() };
                out.scripts.push(words.iter().map(spell).collect::<Vec<_>>().join(" "));
            } else if is(&["output", "once"]) {
                out.pipe_or_file(file?);
            } else if is(&["import", "read"]) {
                out.scripts.push(file?.strip_prefix('|')?.to_owned());
            } else if !word.starts_with('.') {
                return None;
            }
        }
        Client::Mysql => match word.to_ascii_lowercase().as_str() {
            "system" | "pager" => out.scripts.push(rest.to_owned()),
            "tee" => out.pipe_or_file(rest.trim()),
            _ => return None,
        },
        Client::Sqlcmd => {
            out.scripts.push(line.trim_start_matches(':').strip_prefix("!!")?.to_owned());
        }
        Client::Psql => return None,
    }
    Some(())
}

/// A command after a backslash, anywhere on the line. Returns how much of the
/// line it takes up.
fn backslash(line: &str, client: Client, out: &mut Effects) -> usize {
    let name: String = line.chars().take_while(|c| c.is_alphabetic()).collect();
    if let Some(command) = line.strip_prefix('!') {
        out.scripts.push(command.to_owned());
        return line.len();
    }
    let rest = line.get(name.len()..).unwrap_or("");
    if client != Client::Psql {
        out.scripts.push(line.strip_prefix('P').unwrap_or(rest).to_owned());
        return line.len();
    }
    if name.is_empty() {
        return line.len() - line.trim_start_matches('\\').len();
    }
    // Backquotes in any of psql's own commands are run.
    out.scripts.extend(rest.split('`').skip(1).step_by(2).map(str::to_owned));
    match name.as_str() {
        "o" | "out" | "w" | "write" => match rest.trim() {
            command if command.starts_with('|') => out.pipe_or_file(command),
            file => out.pipe_or_file(words(file).first().map_or("", String::as_str)),
        },
        "g" | "gx" => {
            let after = rest.trim_start();
            let after = after
                .starts_with('(')
                .then(|| after.get(closing(after)..))
                .flatten()
                .unwrap_or(after);
            out.pipe_or_file(after.trim());
        }
        "copy" => {
            if let Some((_, command)) =
                rest.split_once(" program ").or(rest.split_once(" PROGRAM "))
            {
                out.scripts.extend(words(command).first().cloned());
            }
        }
        _ => {}
    }
    line.len()
}

/// The length of a `(…)` with strings in it.
fn closing(text: &str) -> usize {
    let mut in_string = false;
    for (at, c) in text.char_indices() {
        match c {
            '\'' => in_string = !in_string,
            ')' if !in_string => return at + 1,
            _ => {}
        }
    }
    text.len()
}

fn quoted(text: &str, quote: char, escapes: bool) -> usize {
    let mut chars = text.char_indices().skip(1);
    while let Some((at, c)) = chars.next() {
        if c == '\\' && escapes {
            chars.next();
        } else if c == quote {
            return at + 1;
        }
    }
    text.len()
}

/// `$tag$ … $tag$`.
fn dollar_quoted(text: &str) -> usize {
    let body = text.get(1..).unwrap_or("");
    let Some(end) = body.find('$') else { return 1 };
    let tag = text.get(..end + 2).unwrap_or("");
    let is_tag =
        body.get(..end).is_some_and(|t| t.chars().all(|c| c.is_alphanumeric() || c == '_'));
    if !is_tag {
        return 1;
    }
    let after = text.get(tag.len()..).unwrap_or("");
    after.find(tag).map_or(text.len(), |at| at + 2 * tag.len())
}

/// Words with their quotes taken off.
fn words(line: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut rest = line.trim();
    while let Some(c) = rest.chars().next() {
        let (word, used) = if matches!(c, '\'' | '"') {
            let used = quoted(rest, c, false);
            (rest.get(1..used - 1).unwrap_or(""), used)
        } else {
            let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
            (rest.get(..end).unwrap_or(""), end)
        };
        found.push(word.to_owned());
        rest = rest.get(used..).unwrap_or("").trim_start();
    }
    found
}

impl Effects {
    /// `|command` or a file's name.
    fn pipe_or_file(&mut self, to: &str) {
        match to.strip_prefix('|') {
            Some(command) => self.scripts.push(command.to_owned()),
            None if to.is_empty() || matches!(to, "stdout" | "off") => {}
            None => self.open(Some(to.to_owned()), RedirectKind::Overwrite),
        }
    }
}
