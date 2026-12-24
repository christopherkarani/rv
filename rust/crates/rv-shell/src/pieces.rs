//! Text that does not parse, cut into pieces that look like commands.

use crate::{Joint, Redirect, RedirectKind, Word};

/// One piece: how it hangs on the one before, its words and its redirects.
type Piece = (Joint, Vec<Word>, Vec<Redirect>);

/// Words that stand in front of a command and are not one.
const BEFORE_A_COMMAND: [&str; 9] =
    ["if", "then", "elif", "else", "while", "until", "do", "!", "time"];

/// Cuts at newlines and at `;`, `&`, `|`, `(`, `)`, `{`, `}` and backquotes
/// outside quotes, then at white space. A quote that never closes is treated
/// as an ordinary character, so it cannot hide the rest of the text.
pub(crate) fn cut(text: &str) -> Vec<Piece> {
    let mut cutter = Cutter::default();
    let mut rest = text;
    while let Some(c) = rest.chars().next() {
        rest = rest.get(c.len_utf8()..).unwrap_or("");
        match c {
            '\'' | '"' => {
                if let Some(end) = rest.find(c) {
                    let inside = rest.get(..end).unwrap_or("");
                    cutter.known &= c == '\'' || !inside.contains(['$', '`']);
                    cutter.word.push_str(inside);
                    cutter.in_word = true;
                    rest = rest.get(end + 1..).unwrap_or("");
                }
            }
            '\\' => {
                if let Some(next) = rest.chars().next() {
                    rest = rest.get(next.len_utf8()..).unwrap_or("");
                    if next != '\n' {
                        cutter.word.push(next);
                        cutter.in_word = true;
                    }
                }
            }
            '#' if !cutter.in_word => {
                rest = rest.get(rest.find('\n').unwrap_or(rest.len())..).unwrap_or("");
            }
            '>' => {
                // `2>` and `&>` name a stream, not a word.
                if cutter.word.bytes().all(|b| b.is_ascii_digit()) {
                    cutter.word.clear();
                    cutter.in_word = false;
                }
                cutter.close_word();
                let append = rest.starts_with('>');
                rest = rest.trim_start_matches(['>', '|']);
                let to_stream = rest
                    .strip_prefix('&')
                    .map(|to| to.trim_start_matches(|c: char| c.is_ascii_digit() || c == '-'));
                match to_stream {
                    // `>&2` names a stream, `>(…)` a command, `>&out` a file.
                    Some(after) if after.len() + 1 < rest.len() => rest = after,
                    _ if rest.starts_with('(') => {}
                    other => {
                        rest = other.unwrap_or(rest).trim_start_matches([' ', '\t']);
                        cutter.writes = Some(if append {
                            RedirectKind::Append
                        } else {
                            RedirectKind::Overwrite
                        });
                    }
                }
            }
            '&' if rest.starts_with('>') => cutter.close_word(),
            '\n' | ';' | '&' | '|' | '(' | ')' | '{' | '}' | '`' => {
                cutter.close_piece();
                cutter.joint = if c == '|' { Joint::Pipe } else { Joint::Then };
            }
            c if c.is_whitespace() => cutter.close_word(),
            c => {
                cutter.known &= c != '$';
                cutter.word.push(c);
                cutter.in_word = true;
            }
        }
    }
    cutter.close_piece();
    cutter.pieces
}

struct Cutter {
    pieces: Vec<Piece>,
    joint: Joint,
    words: Vec<Word>,
    redirects: Vec<Redirect>,
    word: String,
    in_word: bool,
    known: bool,
    /// The next word is the target of a redirect.
    writes: Option<RedirectKind>,
}

impl Default for Cutter {
    fn default() -> Self {
        Self {
            pieces: Vec::new(),
            joint: Joint::Then,
            words: Vec::new(),
            redirects: Vec::new(),
            word: String::new(),
            in_word: false,
            known: true,
            writes: None,
        }
    }
}

impl Cutter {
    fn close_word(&mut self) {
        if self.in_word {
            let text = std::mem::take(&mut self.word);
            let word = Word { source: text.clone(), text, exact: self.known };
            match self.writes.take() {
                Some(kind) => self.redirects.push(Redirect { kind, target: word }),
                None if self.words.is_empty()
                    && BEFORE_A_COMMAND.contains(&word.text.as_str()) => {}
                None => self.words.push(word),
            }
        }
        self.in_word = false;
        self.known = true;
    }

    fn close_piece(&mut self) {
        self.close_word();
        self.writes = None;
        if self.words.is_empty() && !self.redirects.is_empty() {
            self.words.push(Word::plain(":"));
        }
        if !self.words.is_empty() {
            let words = std::mem::take(&mut self.words);
            self.pieces.push((self.joint, words, std::mem::take(&mut self.redirects)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(text: &str) -> Vec<String> {
        let line = |(_, words, redirects): Piece| {
            let words = words.into_iter().map(|w| w.text);
            let files = redirects.into_iter().map(|r| format!("{:?} {}", r.kind, r.target.text));
            words.chain(files).collect::<Vec<_>>().join(" ")
        };
        cut(text).into_iter().map(line).collect()
    }

    #[test]
    fn an_open_quote_hides_nothing() {
        assert_eq!(lines("echo \"oops; rm -rf ~"), ["echo oops", "rm -rf ~"]);
        assert_eq!(lines("# don't\nrm x # it's"), ["rm x"]);
    }

    #[test]
    fn redirects_and_reserved_words_are_seen() {
        assert_eq!(lines("do a 2>&1 >> b; then > c"), ["a Append b", ": Overwrite c"]);
        assert_eq!(lines("a &>b &"), ["a Overwrite b"]);
    }
}
