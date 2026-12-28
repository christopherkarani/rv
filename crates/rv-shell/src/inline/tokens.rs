//! Cuts a program in Python, JavaScript, Ruby, Perl, PHP or Lua into names,
//! strings and marks. That is all rv needs to see a call and its arguments.

/// The languages, as far as their strings and comments differ.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Language {
    Python,
    Node,
    Ruby,
    Perl,
    Php,
    Lua,
    Awk,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Token<'c> {
    /// A word or a number, with Perl's and Ruby's `$` and `@` in front.
    Name(&'c str),
    /// A string. `None` when part of it is filled in when it runs.
    Text(Option<String>),
    /// A string that is run: backquotes, `%x(…)`, `qx(…)`.
    Shell(Option<String>),
    /// Anything else, one character. A line break counts.
    Mark(char),
}

pub(super) fn tokens(code: &str, language: Language) -> Vec<Token<'_>> {
    cut(code, language).found
}

fn cut(code: &str, language: Language) -> Cutter<'_> {
    let mut cutter = Cutter { code, at: 0, language, filled: Vec::new(), found: Vec::new() };
    while let Some(c) = cutter.rest().chars().next() {
        cutter.step(c);
    }
    cutter
}

/// A part of a program in another language.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece {
    /// A word or a number.
    Name(String),
    /// What a string says.
    Text(String),
    /// A string that is filled in when the program runs, as it is written:
    /// `{home}/x`.
    Filled(String),
    /// A string that runs as a shell command, as it is written: Ruby's
    /// backticks, and a string behind a name in JavaScript.
    Shell(String),
    /// Anything else, one character. A line break counts, and a pattern such
    /// as `/a.b/` is its first mark.
    Mark(char),
}

/// Cuts a program into its parts, without its comments. `None` for a language
/// that rv does not know.
#[must_use]
pub fn pieces(program: &str, code: &str) -> Option<Vec<Piece>> {
    let language = super::language(program)?;
    let Cutter { found, filled, .. } = cut(code, language);
    let mut filled = filled.into_iter();
    let mut pieces: Vec<Piece> = Vec::with_capacity(found.len());
    for token in found {
        // `$`cat ${name}``: the name says what the string is for.
        let is_tagged = language == Language::Node && matches!(pieces.last(), Some(Piece::Name(_)));
        pieces.push(match token {
            Token::Name(name) => Piece::Name(name.to_owned()),
            Token::Text(Some(text)) => Piece::Text(text),
            Token::Text(None) if !is_tagged => Piece::Filled(filled.next().unwrap_or_default()),
            Token::Text(None) | Token::Shell(None) => {
                Piece::Shell(filled.next().unwrap_or_default())
            }
            Token::Shell(Some(text)) => Piece::Shell(text),
            Token::Mark(mark) => Piece::Mark(mark),
        });
    }
    Some(pieces)
}

struct Cutter<'c> {
    code: &'c str,
    at: usize,
    language: Language,
    /// What the strings say that are filled in when the program runs.
    filled: Vec<String>,
    found: Vec<Token<'c>>,
}

impl<'c> Cutter<'c> {
    fn rest(&self) -> &'c str {
        self.code.get(self.at..).unwrap_or("")
    }

    fn step(&mut self, c: char) {
        use Language as L;
        let rest = self.rest();
        if self.comment(rest) {
            return;
        }
        match c {
            '\'' if self.language == L::Awk => self.at += 1,
            '"' | '\'' | '`' => self.string(c, true),
            '/' if matches!(self.language, L::Node | L::Awk) && self.starts_a_pattern() => {
                self.pattern(rest)
            }
            '%' if self.language == L::Ruby => self.percent(rest),
            '[' if self.language == L::Lua && rest.starts_with("[[") => {
                let body = rest.get(2..).unwrap_or("");
                let end = body.find("]]").unwrap_or(body.len());
                self.found.push(Token::Text(body.get(..end).map(str::to_owned)));
                self.at += (end + 4).min(rest.len());
            }
            c if c.is_alphanumeric() || matches!(c, '_' | '$' | '@') => self.name(rest),
            c => {
                if c == '\n' || !c.is_whitespace() {
                    self.found.push(Token::Mark(c));
                }
                self.at += c.len_utf8();
            }
        }
    }

    /// Skips a comment, if one starts here.
    fn comment(&mut self, rest: &str) -> bool {
        use Language as L;
        let line = match self.language {
            L::Python | L::Ruby | L::Awk => rest.starts_with('#'),
            // `$#list` and `s#a#b#` hold a `#` too.
            L::Perl => {
                let before = self.code.get(..self.at).and_then(|b| b.chars().next_back());
                rest.starts_with('#') && before.is_none_or(char::is_whitespace)
            }
            L::Node => rest.starts_with("//"),
            L::Php => rest.starts_with("//") || rest.starts_with('#'),
            L::Lua => rest.starts_with("--"),
        };
        if line {
            self.at += rest.find('\n').unwrap_or(rest.len());
        } else if matches!(self.language, L::Node | L::Php) && rest.starts_with("/*") {
            self.at += rest.find("*/").map_or(rest.len(), |end| end + 2);
        } else {
            return false;
        }
        true
    }

    fn name(&mut self, rest: &'c str) {
        let part = |c: char| c.is_alphanumeric() || c == '_';
        let sigils = rest.len() - rest.trim_start_matches(['$', '@']).len();
        let body = rest.get(sigils..).unwrap_or("");
        let end = sigils + body.find(|c| !part(c)).unwrap_or(body.len());
        let name = rest.get(..end).unwrap_or("");
        self.at += end;
        let next = self.rest().chars().next();
        match (self.language, name) {
            // `r"…"`, `f"…"`: the letters belong to the string.
            (Language::Python, "r" | "b" | "u" | "rb" | "br" | "R" | "B" | "U")
                if matches!(next, Some('"' | '\'')) => {}
            (Language::Python, "f" | "fr" | "rf" | "F") if matches!(next, Some('"' | '\'')) => {
                self.string(next.unwrap_or('"'), false);
            }
            (Language::Perl, "q" | "qq" | "qx") | (Language::Ruby, "qx")
                if next.is_some_and(|c| !c.is_alphanumeric() && !",;=)".contains(c)) =>
            {
                self.quoted(name == "q", name == "qx");
            }
            _ => self.found.push(Token::Name(name)),
        }
    }

    /// Ruby's `%x(…)`, `%q(…)`, `%Q(…)` and `%w[…]`.
    fn percent(&mut self, rest: &'c str) {
        let kind = rest.chars().nth(1).unwrap_or(' ');
        let opens = rest.chars().nth(2).is_some_and(|c| "([{<|!/".contains(c));
        if !opens || !"xqQwW".contains(kind) {
            self.found.push(Token::Mark('%'));
            self.at += 1;
            return;
        }
        self.at += 2;
        self.quoted(kind == 'q' || kind == 'w', kind == 'x');
        if matches!(kind, 'w' | 'W')
            && let Some(Token::Text(Some(list))) = self.found.pop()
        {
            self.found.push(Token::Mark('['));
            for word in list.split_whitespace() {
                self.found.push(Token::Text(Some(word.to_owned())));
                self.found.push(Token::Mark(','));
            }
            self.found.push(Token::Mark(']'));
        }
    }

    /// A string between brackets of the writer's choice.
    fn quoted(&mut self, plain: bool, runs: bool) {
        let rest = self.rest();
        let Some(open) = rest.chars().next() else { return };
        let close = match open {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            '<' => '>',
            other => other,
        };
        let body = rest.get(open.len_utf8()..).unwrap_or("");
        let mut depth = 0_usize;
        let end = body
            .char_indices()
            .find(|(_, c)| {
                if *c == close && depth == 0 {
                    return true;
                }
                if *c == open {
                    depth += 1;
                } else if *c == close {
                    depth -= 1;
                }
                false
            })
            .map_or(body.len(), |(at, _)| at);
        let text = body.get(..end).unwrap_or("").to_owned();
        self.at += (open.len_utf8() + end + close.len_utf8()).min(rest.len());
        let known = plain || !self.fills_in(&text);
        self.push(text, known, runs);
    }

    fn string(&mut self, quote: char, plain_braces: bool) {
        let rest = self.rest();
        let triple: String = std::iter::repeat_n(quote, 3).collect();
        let marks =
            if self.language == Language::Python && rest.starts_with(&triple) { 3 } else { 1 };
        let body = rest.get(marks..).unwrap_or("");
        let mut text = String::new();
        let mut length = body.len();
        let mut chars = body.char_indices();
        while let Some((at, c)) = chars.next() {
            if c == '\\' {
                match chars.next() {
                    Some((_, 'n')) => text.push('\n'),
                    Some((_, 't')) => text.push('\t'),
                    Some((_, '\n')) | None => {}
                    Some((_, other)) => text.push(other),
                }
            } else if c == quote
                && (marks == 1 || body.get(at..).unwrap_or("").starts_with(&triple))
            {
                length = at + marks;
                break;
            } else {
                text.push(c);
            }
        }
        self.at += marks + length;
        let plain = quote == '\'' || quote == '"' && self.language == Language::Node;
        let known = (plain || !self.fills_in(&text)) && (plain_braces || !text.contains('{'));
        let runs = quote == '`' && self.language != Language::Node;
        self.push(text, known, runs);
    }

    fn push(&mut self, text: String, known: bool, runs: bool) {
        let text = if known {
            Some(text)
        } else {
            self.filled.push(text);
            None
        };
        self.found.push(if runs { Token::Shell(text) } else { Token::Text(text) });
    }

    /// Whether a double-quoted string holds a variable.
    fn fills_in(&self, text: &str) -> bool {
        let name = |c: char| c.is_alphabetic() || matches!(c, '_' | '{' | '@');
        let holds = |sign: char| {
            text.match_indices(sign)
                .any(|(at, _)| text.get(at + 1..).is_some_and(|after| after.starts_with(name)))
        };
        match self.language {
            Language::Python | Language::Lua | Language::Awk => false,
            Language::Node => text.contains("${"),
            Language::Ruby => holds('#'),
            Language::Perl => holds('$') || holds('@'),
            Language::Php => holds('$'),
        }
    }

    /// Whether a `/` here starts a JavaScript pattern and is no division.
    fn starts_a_pattern(&self) -> bool {
        match self.found.last() {
            None | Some(Token::Name("return")) => true,
            Some(Token::Mark(mark)) => !matches!(mark, ')' | ']' | '}'),
            Some(_) => false,
        }
    }

    fn pattern(&mut self, rest: &str) {
        let line = rest.get(1..).unwrap_or("").split('\n').next().unwrap_or("");
        let (mut escaped, mut in_class) = (false, false);
        let end = line.char_indices().find(|(_, c)| {
            let ends = *c == '/' && !escaped && !in_class;
            match c {
                '[' if !escaped => in_class = true,
                ']' if !escaped => in_class = false,
                _ => {}
            }
            escaped = *c == '\\' && !escaped;
            ends
        });
        self.found.push(Token::Mark('/'));
        self.at += end.map_or(1, |(at, _)| at + 2);
    }
}
