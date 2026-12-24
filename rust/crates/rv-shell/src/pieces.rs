//! Text that does not parse, cut into pieces that look like commands.

use crate::Word;

/// Cuts at newlines and at `;`, `&`, `|`, `(`, `)`, `{`, `}` and backquotes
/// outside quotes, then at white space. A quote that never closes is treated
/// as an ordinary character, so it cannot hide the rest of the text.
pub(crate) fn cut(text: &str) -> Vec<Vec<Word>> {
    let mut commands = Vec::new();
    let mut words: Vec<Word> = Vec::new();
    let mut word = String::new();
    let mut rest = text;
    while let Some(c) = rest.chars().next() {
        rest = rest.get(c.len_utf8()..).unwrap_or("");
        match c {
            '\'' | '"' => {
                if let Some(end) = rest.find(c) {
                    word.push_str(rest.get(..end).unwrap_or(""));
                    rest = rest.get(end + 1..).unwrap_or("");
                }
            }
            '\\' => {
                if let Some(next) = rest.chars().next() {
                    rest = rest.get(next.len_utf8()..).unwrap_or("");
                    if next != '\n' {
                        word.push(next);
                    }
                }
            }
            '\n' | ';' | '&' | '|' | '(' | ')' | '{' | '}' | '`' => {
                close_word(&mut word, &mut words);
                if !words.is_empty() {
                    commands.push(std::mem::take(&mut words));
                }
            }
            c if c.is_whitespace() => close_word(&mut word, &mut words),
            c => word.push(c),
        }
    }
    close_word(&mut word, &mut words);
    if !words.is_empty() {
        commands.push(words);
    }
    commands
}

fn close_word(word: &mut String, words: &mut Vec<Word>) {
    if !word.is_empty() {
        let text = std::mem::take(word);
        words.push(Word { source: text.clone(), text, exact: false });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_open_quote_hides_nothing() {
        let cut = cut("echo \"oops; rm -rf ~");
        let texts: Vec<Vec<&str>> =
            cut.iter().map(|c| c.iter().map(|w| w.text.as_str()).collect()).collect();
        assert_eq!(texts, [vec!["echo", "oops"], vec!["rm", "-rf", "~"]]);
    }
}
