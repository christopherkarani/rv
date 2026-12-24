//! What a word means: quotes removed, known variables filled in.

use brush_parser::ParserOptions;
use brush_parser::word::{self, Parameter, ParameterExpr, TildeExpr, WordPiece};

use crate::Word;

/// Looks up a variable set earlier in the same text.
pub(crate) type Lookup<'a> = &'a dyn Fn(&str) -> Option<String>;

/// A word's fields after expansion, and the `$(…)` bodies found inside it.
#[derive(Default)]
pub(crate) struct Expanded {
    /// Usually one word. More when an unquoted variable held spaces or a
    /// brace list was written out. None for an empty unquoted variable.
    pub(crate) words: Vec<Word>,
    /// Command substitutions, to be read as text of their own.
    pub(crate) inner: Vec<String>,
}

/// A word being put together from its pieces.
struct Builder<'a> {
    lookup: Lookup<'a>,
    options: &'a ParserOptions,
    fields: Vec<String>,
    /// Whether the last field exists yet: `""` makes an empty word, an unset
    /// variable makes none.
    open: bool,
    exact: bool,
    inner: Vec<String>,
}

pub(crate) fn expand(source: &str, options: &ParserOptions, lookup: Lookup<'_>) -> Expanded {
    let mut out = Expanded::default();
    for spelled in braces(source, options) {
        let mut builder = Builder {
            lookup,
            options,
            fields: vec![String::new()],
            open: false,
            exact: true,
            inner: Vec::new(),
        };
        match word::parse(&spelled, options) {
            Ok(pieces) => pieces.iter().for_each(|p| builder.piece(&p.piece, false)),
            Err(_) => {
                builder.push(&spelled.replace(['\'', '"'], ""));
                builder.exact = false;
            }
        }
        out.inner.append(&mut builder.inner);
        let exact = builder.exact;
        if !builder.open {
            builder.fields.pop();
        }
        let single = builder.fields.len() == 1;
        out.words.extend(builder.fields.into_iter().map(|text| {
            let source = if single { spelled.clone() } else { text.clone() };
            Word { text, source, exact }
        }));
    }
    out
}

impl Builder<'_> {
    fn push(&mut self, text: &str) {
        self.open = true;
        if let Some(last) = self.fields.last_mut() {
            last.push_str(text);
        }
    }

    /// An unquoted value is split at white space, as the shell does.
    fn push_split(&mut self, text: &str) {
        let mut parts = text.split_whitespace();
        if text.starts_with(char::is_whitespace) && self.open {
            self.fields.push(String::new());
            self.open = false;
        }
        if let Some(first) = parts.next() {
            self.push(first);
        }
        for part in parts {
            self.fields.push(String::new());
            self.push(part);
        }
    }

    fn piece(&mut self, piece: &WordPiece, quoted: bool) {
        match piece {
            WordPiece::Text(t) | WordPiece::SingleQuotedText(t) => self.push(t),
            WordPiece::AnsiCQuotedText(t) => self.push(&ansi_c(t)),
            WordPiece::EscapeSequence(t) => {
                let bare = t.strip_prefix('\\').unwrap_or(t);
                self.push(if bare == "\n" { "" } else { bare });
            }
            WordPiece::DoubleQuotedSequence(inner)
            | WordPiece::GettextDoubleQuotedSequence(inner) => {
                self.push("");
                inner.iter().for_each(|p| self.piece(&p.piece, true));
            }
            WordPiece::TildeExpansion(TildeExpr::Home) => self.push("~"),
            WordPiece::TildeExpansion(TildeExpr::UserHome(user)) => self.push(&format!("~{user}")),
            WordPiece::TildeExpansion(TildeExpr::WorkingDir) => self.push("$PWD"),
            WordPiece::TildeExpansion(_) => {
                self.exact = false;
                self.push("$OLDPWD");
            }
            WordPiece::ParameterExpansion(expr) => self.parameter(expr, quoted),
            WordPiece::CommandSubstitution(body)
            | WordPiece::BackquotedCommandSubstitution(body) => {
                self.inner.push(body.clone());
                if let Some(value) = said(body, self.options, self.lookup) {
                    if quoted { self.push(&value) } else { self.push_split(&value) }
                } else {
                    self.exact = false;
                    self.push("$(…)");
                }
            }
            WordPiece::ArithmeticExpression(_) => {
                self.exact = false;
                self.push("$((…))");
            }
        }
    }

    fn parameter(&mut self, expr: &ParameterExpr, quoted: bool) {
        let (name, fallback) = match expr {
            ParameterExpr::Parameter { parameter: Parameter::Named(name), indirect: false } => {
                (name.as_str(), None)
            }
            ParameterExpr::UseDefaultValues {
                parameter: Parameter::Named(name),
                indirect: false,
                default_value,
                ..
            }
            | ParameterExpr::AssignDefaultValues {
                parameter: Parameter::Named(name),
                indirect: false,
                default_value,
                ..
            } => (name.as_str(), default_value.as_deref()),
            _ => ("…", None),
        };
        if let Some(value) = (self.lookup)(name) {
            if quoted {
                self.push(&value)
            } else {
                self.push_split(&value)
            }
            return;
        }
        // `${X:-/}` runs with `/` whenever X is unset, so that is what is
        // judged; the caller sees `exact: false`.
        self.exact = false;
        match fallback {
            Some(value) if !value.is_empty() => {
                let value = value.trim_matches(['"', '\'']);
                if quoted { self.push(value) } else { self.push_split(value) }
            }
            _ => self.push(&format!("${name}")),
        }
    }
}

/// What `$(echo rm)` or `$(printf rm)` leaves behind, when that is plain.
fn said(body: &str, options: &ParserOptions, lookup: Lookup<'_>) -> Option<String> {
    let rest = body.trim().strip_prefix("echo ").or_else(|| body.trim().strip_prefix("printf "))?;
    if rest.contains(['|', ';', '&', '<', '>', '`', '$', '\n', '%', '\\', '(']) {
        return None;
    }
    let _ = lookup;
    let words: Vec<String> = rest
        .split_whitespace()
        .filter(|w| !matches!(*w, "-n" | "-e" | "-ne"))
        .map(|w| {
            word::parse(w, options).ok().map(|_| w.replace(['\'', '"'], "")).unwrap_or_default()
        })
        .collect();
    Some(words.join(" "))
}

/// `{a,b}` written out, at most 64 words. Anything larger, and number ranges,
/// stay as they are.
fn braces(source: &str, options: &ParserOptions) -> Vec<String> {
    use brush_parser::word::{BraceExpressionMember, BraceExpressionOrText};

    fn spread(parts: &[BraceExpressionOrText]) -> Option<Vec<String>> {
        let mut built = vec![String::new()];
        for part in parts {
            let choices = match part {
                BraceExpressionOrText::Text(text) => vec![text.clone()],
                BraceExpressionOrText::Expr(members) => {
                    let mut choices = Vec::new();
                    for member in members {
                        let BraceExpressionMember::Child(child) = member else { return None };
                        choices.extend(spread(child)?);
                    }
                    choices
                }
            };
            if built.len() * choices.len() > 64 {
                return None;
            }
            built =
                built.iter().flat_map(|b| choices.iter().map(move |c| format!("{b}{c}"))).collect();
        }
        Some(built)
    }

    if !source.contains('{') || !source.contains(',') || source.contains("${") {
        return vec![source.to_owned()];
    }
    word::parse_brace_expansions(source, options)
        .ok()
        .flatten()
        .and_then(|parts| spread(&parts))
        .unwrap_or_else(|| vec![source.to_owned()])
}

/// `$'…'` escapes that can spell a letter: `\x72\x6d` is `rm`.
fn ansi_c(text: &str) -> String {
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        let Some(kind) = chars.next() else { break };
        let (radix, most) = match kind {
            'x' => (16, 2),
            'u' => (16, 4),
            'U' => (16, 8),
            '0'..='7' => (8, 2),
            _ => {
                out.push(match kind {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'a' | 'b' | 'e' | 'E' | 'f' | 'v' => ' ',
                    other => other,
                });
                continue;
            }
        };
        let mut value = if radix == 8 { kind.to_digit(8).unwrap_or(0) } else { 0 };
        for _ in 0..most {
            let Some(digit) = chars.peek().and_then(|d| d.to_digit(radix)) else { break };
            value = value.wrapping_mul(radix).wrapping_add(digit);
            chars.next();
        }
        out.push(char::from_u32(value).unwrap_or('\u{FFFD}'));
    }
    out
}

/// A word the way a rule pattern expects it: bare when it can be, otherwise
/// in the quotes it was written with, or in single quotes.
pub(crate) fn spell(word: &Word) -> String {
    let simple = |c: char| c.is_alphanumeric() || "_-./:=,@%+~^$*?[]{}!#…()".contains(c);
    if !word.text.is_empty() && word.text.chars().all(simple) {
        return word.text.clone();
    }
    let quote = if word.source.starts_with('"') { '"' } else { '\'' };
    format!("{quote}{}{quote}", word.text)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn texts(source: &str) -> Vec<String> {
        let lookup = |name: &str| (name == "X").then(|| "rm -rf".to_owned());
        let expanded = expand(source, &ParserOptions::default(), &lookup);
        expanded.words.into_iter().map(|w| w.text).collect()
    }

    #[test]
    fn quotes_and_escapes_disappear() {
        assert_eq!(texts(r#"r"m""#), ["rm"]);
        assert_eq!(texts(r"\rm"), ["rm"]);
        assert_eq!(texts(r"$'\x72\155'"), ["rm"]);
        assert_eq!(texts("''"), [""]);
    }

    #[test]
    fn variables_split_only_when_bare() {
        assert_eq!(texts("$X"), ["rm", "-rf"]);
        assert_eq!(texts("\"$X\""), ["rm -rf"]);
        assert_eq!(texts("$Y/a"), ["$Y/a"]);
        assert_eq!(texts("${Y:-/}"), ["/"]);
    }

    #[test]
    fn brace_lists_are_written_out() {
        assert_eq!(texts("{rv,uninstall}"), ["rv", "uninstall"]);
        assert_eq!(texts("a{1,2}b"), ["a1b", "a2b"]);
        assert_eq!(texts("{a}"), ["{a}"]);
    }

    #[test]
    fn a_plain_echo_is_known() {
        assert_eq!(texts("$(echo rm)"), ["rm"]);
        assert_eq!(texts("$(cat list)"), ["$(…)"]);
    }
}
