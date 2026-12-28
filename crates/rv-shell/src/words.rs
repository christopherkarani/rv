//! What a word means: quotes removed, known variables filled in.

use brush_parser::ParserOptions;
use brush_parser::word::{
    self, Parameter, ParameterExpr, TildeExpr, WordPiece, WordPieceWithSource,
};

use crate::Word;

/// Looks up a variable set earlier in the same text.
pub(crate) type Lookup<'a> = &'a dyn Fn(&str) -> Option<String>;

/// How a word spells the folder the text starts in. Like `$HOME` and the two
/// below it counts as known, though only the caller knows where it is.
pub const START: &str = "$PWD";

/// How a word spells the project's root, `$(git rev-parse --show-toplevel)`.
pub const TOP: &str = "$(git-toplevel)";

/// How a word spells the folder for temporary files.
pub const TEMP: &str = "$TMPDIR";

/// How a word spells a name that is not known but surely is one, and no path:
/// a number, a date.
const SOME_NAME: &str = "…";

/// How a word spells something that is not known at all.
pub(crate) const UNKNOWN: &str = "$…";

/// A word's fields after expansion, and the `$(…)` bodies found inside it.
#[derive(Default)]
pub(crate) struct Expanded {
    /// Usually one word. More when an unquoted variable held spaces or a
    /// brace list was written out. None for an empty unquoted variable.
    pub(crate) words: Vec<Word>,
    /// Command substitutions, to be read as text of their own.
    pub(crate) inner: Vec<String>,
    /// Variables the word itself gives a value: zsh's `${X::=/}`.
    pub(crate) set: Vec<String>,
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
    set: Vec<String>,
}

pub(crate) fn expand(source: &str, options: &ParserOptions, lookup: Lookup<'_>) -> Expanded {
    let mut out = Expanded::default();
    // Most words are letters and nothing else.
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"-_./:,=+@%".contains(&b);
    if !source.is_empty() && source.bytes().all(plain) {
        out.words.push(Word::plain(source));
        return out;
    }
    for spelled in braces(source, options) {
        let mut builder = Builder {
            lookup,
            options,
            fields: vec![String::new()],
            open: false,
            exact: true,
            inner: Vec::new(),
            set: Vec::new(),
        };
        match word::parse(&spelled, options) {
            Ok(pieces) => builder.pieces(&pieces, false),
            Err(_) => {
                builder.push(&spelled.replace(['\'', '"'], ""));
                builder.exact = false;
            }
        }
        out.inner.append(&mut builder.inner);
        out.set.append(&mut builder.set);
        // `xargs -I{} sh -c 'rm {}'` puts it into a text.
        let exact = builder.exact && !spelled.contains(UNKNOWN);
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
        // `IFS=,` splits at other places.
        let marks = (self.lookup)("IFS").filter(|marks| marks != " ");
        let splits = |c: char| match &marks {
            Some(marks) => marks.contains(c),
            None => c.is_whitespace(),
        };
        let mut parts = text.split(splits).filter(|part| !part.is_empty());
        if text.starts_with(splits) && self.open {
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
        if text.ends_with(splits) && self.open {
            self.fields.push(String::new());
            self.open = false;
        }
    }

    fn pieces(&mut self, pieces: &[WordPieceWithSource], quoted: bool) {
        for (at, piece) in pieces.iter().enumerate() {
            let after = pieces.get(at + 1).map(|next| &next.piece);
            match (&piece.piece, after) {
                // zsh reads `$X:h` as the folder that holds `$X`.
                (WordPiece::ParameterExpansion(_), Some(WordPiece::Text(next)))
                    if next
                        .strip_prefix(':')
                        .is_some_and(|m| m.starts_with(char::is_alphabetic)) =>
                {
                    self.exact = false;
                    self.push(UNKNOWN);
                }
                (piece, _) => self.piece(piece, quoted),
            }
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
                self.pieces(inner, true);
            }
            WordPiece::TildeExpansion(TildeExpr::Home) => {
                // `export HOME=/tmp/h; touch ~/.zshrc`
                let home = (self.lookup)("HOME").filter(|home| home.starts_with(['/', '$']));
                self.push(home.as_deref().unwrap_or("~"));
            }
            WordPiece::TildeExpansion(TildeExpr::UserHome(user)) => self.push(&format!("~{user}")),
            WordPiece::TildeExpansion(TildeExpr::WorkingDir) => self.named("PWD", None, quoted),
            WordPiece::TildeExpansion(TildeExpr::OldWorkingDir) => {
                self.named("OLDPWD", None, quoted);
            }
            WordPiece::TildeExpansion(_) => {
                self.exact = false;
                self.push("$OLDPWD");
            }
            WordPiece::ParameterExpansion(expr) => self.parameter(expr, quoted),
            WordPiece::CommandSubstitution(body)
            | WordPiece::BackquotedCommandSubstitution(body) => {
                self.inner.push(body.clone());
                if let Some(value) = said(body, self.options, self.lookup) {
                    self.value(&value, quoted);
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
        use ParameterExpr as P;
        if let Some(value) = trimmed(expr, self.lookup) {
            return self.value(&value, quoted);
        }
        if let Some((name, splits, other)) = given(expr) {
            return self.named(&name, other, quoted && !splits);
        }
        match expr {
            P::Parameter { parameter: Parameter::Named(name), indirect: false } => {
                self.named(name, None, quoted);
            }
            P::UseDefaultValues {
                parameter: Parameter::Named(name),
                indirect: false,
                default_value: other,
                ..
            }
            | P::AssignDefaultValues {
                parameter: Parameter::Named(name),
                indirect: false,
                default_value: other,
                ..
            } => self.named(name, other.as_deref(), quoted),
            P::IndicateErrorIfNullOrUnset {
                parameter: Parameter::Named(name),
                indirect: false,
                ..
            } => self.named(name, None, quoted),
            P::UseAlternativeValue { alternative_value: other, .. } => {
                self.named("…", other.as_deref(), quoted);
            }
            P::Substring { parameter: Parameter::Named(name), offset, length, .. }
                if offset.value.is_empty()
                    && length.as_ref().is_some_and(|value| value.value.starts_with('=')) =>
            {
                self.set.push(name.clone());
                self.named("…", None, quoted);
            }
            P::Parameter {
                parameter: Parameter::Special(word::SpecialParameter::ProcessId),
                ..
            } => self.push(SOME_NAME),
            _ => self.named("…", None, quoted),
        }
    }

    /// Fills in a variable, or what `${X:-…}` puts in its place.
    fn named(&mut self, name: &str, other: Option<&str>, quoted: bool) {
        let known = (self.lookup)(name);
        if let Some(value) = known.as_ref().filter(|v| other.is_none() || !v.is_empty()) {
            return self.value(value, quoted);
        }
        let home = |so_far: &String| matches!(so_far.as_str(), "/Users/" | "/home/");
        match name {
            "HOME" => return self.push("$HOME"),
            "TMPDIR" => return self.push(TEMP),
            "USER" | "LOGNAME" if self.fields.last().is_some_and(home) => {
                self.fields.pop();
                self.fields.push("$HOME".to_owned());
                return;
            }
            "RANDOM" | "SECONDS" | "UID" | "EUID" | "PPID" | "BASHPID" | "EPOCHSECONDS" => {
                return self.push(SOME_NAME);
            }
            _ => {}
        }
        // `${X:-/}` runs with `/` whenever X is unset, so that is what is
        // judged; the caller sees `exact: false`.
        self.exact &= known.is_some();
        match other.filter(|other| !other.is_empty()).map(|o| word::parse(o, self.options)) {
            Some(Ok(pieces)) => self.pieces(&pieces, quoted),
            Some(Err(_)) => self.value(other.unwrap_or(""), quoted),
            None => self.push(&format!("${name}")),
        }
    }

    fn value(&mut self, value: &str, quoted: bool) {
        if quoted {
            self.push(value);
        } else {
            self.push_split(value);
        }
    }
}

/// `${x%.txt}`, `${x%/*}`, `${x##*/}`: a known value without its end or its
/// start. Other patterns are not worked out.
fn trimmed(expr: &ParameterExpr, lookup: Lookup<'_>) -> Option<String> {
    use ParameterExpr as P;
    let (P::RemoveSmallestSuffixPattern { parameter, indirect: false, pattern }
    | P::RemoveLargestSuffixPattern { parameter, indirect: false, pattern }
    | P::RemoveSmallestPrefixPattern { parameter, indirect: false, pattern }
    | P::RemoveLargestPrefixPattern { parameter, indirect: false, pattern }) = expr
    else {
        return None;
    };
    let value = match parameter {
        Parameter::Named(name) => lookup(name),
        Parameter::Positional(at) => lookup(&at.to_string()),
        _ => None,
    }?;
    let pattern = pattern.as_deref()?;
    let plain = |text: &str| !text.contains(['*', '?', '[', '$', '"', '\'', '\\', '`']);
    let without = match expr {
        P::RemoveSmallestSuffixPattern { .. } | P::RemoveLargestSuffixPattern { .. } => {
            let largest = matches!(expr, P::RemoveLargestSuffixPattern { .. });
            match pattern.strip_suffix('*').filter(|mark| !mark.is_empty()) {
                Some(mark) if plain(mark) => {
                    let at = if largest { value.find(mark) } else { value.rfind(mark) };
                    at.and_then(|at| value.get(..at))
                }
                None if plain(pattern) => value.strip_suffix(pattern),
                _ => return None,
            }
        }
        _ => {
            let largest = matches!(expr, P::RemoveLargestPrefixPattern { .. });
            match pattern.strip_prefix('*').filter(|mark| !mark.is_empty()) {
                Some(mark) if plain(mark) => {
                    let at = if largest { value.rfind(mark) } else { value.find(mark) };
                    at.and_then(|at| value.get(at + mark.len()..))
                }
                None if plain(pattern) => value.strip_prefix(pattern),
                _ => return None,
            }
        }
    };
    Some(without.unwrap_or(&value).to_owned())
}

/// `$1`, `${2:-x}`, `$@` and `${list[@]}`: the variable's name, whether it is
/// split into words even inside quotes, and what stands in when it is empty.
fn given(expr: &ParameterExpr) -> Option<(String, bool, Option<&str>)> {
    use word::SpecialParameter::AllPositionalParameters;
    let (parameter, other) = match expr {
        ParameterExpr::Parameter { parameter, indirect: false }
        | ParameterExpr::IndicateErrorIfNullOrUnset { parameter, indirect: false, .. } => {
            (parameter, None)
        }
        ParameterExpr::UseDefaultValues {
            parameter,
            indirect: false,
            default_value: other,
            ..
        } => (parameter, other.as_deref()),
        _ => return None,
    };
    match parameter {
        Parameter::Positional(at) if *at > 0 => Some((at.to_string(), false, other)),
        Parameter::Special(AllPositionalParameters { .. }) => Some(("@".to_owned(), true, other)),
        // A list's value holds all its words.
        Parameter::NamedWithAllIndices { name, .. } => Some((name.clone(), true, other)),
        _ => None,
    }
}

/// What a `$(…)` leaves behind, for the few commands whose output is plain
/// from their words.
fn said(body: &str, options: &ParserOptions, lookup: Lookup<'_>) -> Option<String> {
    const PLAIN: [&str; 8] = ["echo", "printf", "which", "command", "type", "pwd", "git", "mktemp"];
    const NAMES: [&str; 5] = ["date", "id", "uuidgen", "uname", "nproc"];
    if body.split_whitespace().next().is_some_and(|program| NAMES.contains(&program))
        && !body.contains([';', '|', '&', '<', '>', '`', '$', '/', '\n'])
    {
        return Some(SOME_NAME.to_owned());
    }
    if !body.split_whitespace().next().is_some_and(|program| PLAIN.contains(&program)) {
        return None;
    }
    let tokens = brush_parser::uncached_tokenize_str(body.trim(), &Default::default()).ok()?;
    let mut words = Vec::new();
    for token in &tokens {
        let brush_parser::Token::Word(word, _) = token else { return None };
        // Deeper `$(…)` bodies are read by the caller, as text of their own.
        let expanded = expand(word, options, lookup);
        for word in expanded.words {
            words.push(word.exact.then_some(word.text)?);
        }
    }
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["echo" | "printf", said @ ..] => {
            let said: Vec<&str> =
                said.iter().copied().filter(|w| !matches!(*w, "-n" | "-e" | "-ne")).collect();
            let plain = !said.iter().any(|w| w.contains(['%', '\\', '\n']));
            plain.then(|| said.join(" "))
        }
        // `$(which rm) -rf x` runs rm.
        ["which" | "command" | "type", options @ .., name] => {
            options.iter().all(|o| o.starts_with('-')).then(|| (*name).to_owned())
        }
        ["pwd"] => lookup("PWD"),
        ["git", "rev-parse", "--show-toplevel"] => lookup("TOP…"),
        ["mktemp", options @ ..] => Some(made(options)),
        _ => None,
    }
}

/// The name `mktemp` gives what it makes, near enough to say which folder it
/// is in.
fn made(options: &[&str]) -> String {
    let template = options.iter().find(|o| o.contains("XXX"));
    match template {
        Some(template) if template.contains('/') => (*template).to_owned(),
        Some(template) => format!("/tmp/{template}"),
        None => "/tmp/tmp.XXXXXXXXXX".to_owned(),
    }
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
    fn some_output_is_known() {
        assert_eq!(texts("$(echo rm)"), ["rm"]);
        assert_eq!(texts("$(echo 'rm -rf')"), ["rm", "-rf"]);
        assert_eq!(texts("$(command -v rm)"), ["rm"]);
        assert_eq!(texts("$(mktemp -d)/x"), ["/tmp/tmp.XXXXXXXXXX/x"]);
        assert_eq!(texts("$(mktemp -d /tmp/a.XXXX)"), ["/tmp/a.XXXX"]);
        assert_eq!(texts("$(cat list)"), ["$(…)"]);
        assert_eq!(texts("$(echo $Y)"), ["$(…)"]);
    }

    #[test]
    fn a_zsh_modifier_makes_a_value_unknown() {
        assert_eq!(texts("$X:h/a"), ["$…:h/a"]);
        assert_eq!(texts("$X:/app"), ["rm", "-rf:/app"]);
    }
}
