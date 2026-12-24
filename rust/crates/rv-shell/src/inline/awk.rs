//! What an awk program runs and writes: `system("…")`, `print | "…"`,
//! `"…" | getline` and `print > "…"`.

use super::tokens::{Language, Token, tokens};
use super::{Effects, is_shell};
use crate::RedirectKind;

pub(super) fn effects(code: &str, out: &mut Effects) {
    let tokens = tokens(code, Language::Awk);
    // Where the statement said `print`, if it has.
    let mut printed = None;
    let mut at = 0;
    while let Some(token) = tokens.get(at) {
        let rest = tokens.get(at + 1..).unwrap_or(&[]);
        match token {
            Token::Name("print" | "printf") => printed = Some(at + 1),
            Token::Mark(';' | '\n' | '{' | '}') => printed = None,
            Token::Name("system") if rest.first() == Some(&Token::Mark('(')) => {
                let (text, after) = literal(rest.get(1..).unwrap_or(&[]));
                if after == Some(&Token::Mark(')')) {
                    out.scripts.extend(text);
                }
            }
            Token::Mark('|') => {
                // `|&` talks to a command both ways.
                let rest = rest.strip_prefix(&[Token::Mark('&')]).unwrap_or(rest);
                if let (Some(command), _) = literal(rest) {
                    if is_shell(command.trim()) {
                        let said = printed.and_then(|from| tokens.get(from..at)).unwrap_or(&[]);
                        if let (Some(text), None) = literal(said) {
                            out.scripts.push(text);
                        }
                    } else {
                        out.scripts.push(command);
                    }
                } else if let Some(before) = at.checked_sub(1).and_then(|at| tokens.get(at))
                    && let (Token::Text(Some(command)), Some(Token::Name("getline"))) =
                        (before, rest.first())
                {
                    out.scripts.push(command.clone());
                }
            }
            Token::Mark('>') if printed.is_some() => {
                let append = rest.first() == Some(&Token::Mark('>'));
                let (file, after) = literal(rest.get(usize::from(append)..).unwrap_or(&[]));
                let whole = matches!(after, None | Some(Token::Mark(';' | '\n' | '}')));
                let kind = if append { RedirectKind::Append } else { RedirectKind::Overwrite };
                if whole {
                    out.open(file, kind);
                }
                at += usize::from(append);
            }
            _ => {}
        }
        at += 1;
    }
}

/// The strings that stand first, joined as awk joins them, and what follows.
fn literal<'t, 'c>(tokens: &'t [Token<'c>]) -> (Option<String>, Option<&'t Token<'c>>) {
    let mut text = None::<String>;
    let mut rest = tokens.iter();
    for token in rest.by_ref() {
        match token {
            Token::Text(Some(more)) => text.get_or_insert_default().push_str(more),
            other => return (text, Some(other)),
        }
    }
    (text, None)
}
