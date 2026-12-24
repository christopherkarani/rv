//! Words every match of a pattern must contain.
//!
//! The answer is a list of sets; a text can only match when, for each set, it
//! contains at least one of the set's words. Everything is lower case and is
//! checked against lower-cased text, so case never matters.
//!
//! It works on a simpler pattern that matches at least as much: look-arounds
//! are dropped, atomic groups become plain groups, back-references become
//! "anything". When in doubt a part contributes nothing, which costs time and
//! never a match. `tests/needs_are_sound.rs` checks this against the corpora.

use regex_syntax::hir::{Class, Hir, HirKind, Literal};

/// Sets kept per pattern. More sets reject more, and cost a search each.
const MOST_SETS: usize = 4;
/// Words in one set. A larger alternation contributes nothing.
const MOST_WORDS: usize = 24;

pub(crate) fn needs(pattern: &str) -> Vec<Vec<String>> {
    if pattern == super::NEVER {
        return vec![Vec::new()];
    }
    let Ok(hir) = regex_syntax::Parser::new().parse(&simpler(pattern)) else {
        return Vec::new();
    };
    let mut sets = walk(&hir).closed();
    sets.sort_by_key(|set| std::cmp::Reverse(weight(set)));
    sets.dedup();
    sets.retain(|set| weight(set) >= 2);
    sets.truncate(MOST_SETS);
    sets
}

/// How much a set narrows things down: its shortest word.
fn weight(set: &[String]) -> usize {
    set.iter().map(String::len).min().unwrap_or(0)
}

/// What a part of a pattern needs.
#[derive(Default)]
struct Needs {
    sets: Vec<Vec<String>>,
    /// The part is exactly one of these words, nothing before or after.
    exact: Option<Vec<String>>,
}

impl Needs {
    fn exactly(words: Vec<String>) -> Self {
        Self { sets: Vec::new(), exact: Some(words) }
    }

    /// Everything needed, with an exact part turned into a set.
    fn closed(mut self) -> Vec<Vec<String>> {
        if let Some(words) = self.exact
            && words.iter().all(|w| !w.is_empty())
        {
            self.sets.push(words);
        }
        self.sets
    }
}

fn walk(hir: &Hir) -> Needs {
    match hir.kind() {
        HirKind::Empty | HirKind::Look(_) => Needs::exactly(vec![String::new()]),
        HirKind::Literal(Literal(bytes)) => match std::str::from_utf8(bytes) {
            Ok(text) if text.is_ascii() => Needs::exactly(vec![text.to_ascii_lowercase()]),
            _ => Needs::default(),
        },
        HirKind::Class(class) => small_class(class).map_or_else(Needs::default, Needs::exactly),
        HirKind::Capture(capture) => walk(&capture.sub),
        HirKind::Repetition(repetition) => {
            let inner = walk(&repetition.sub);
            match (repetition.min, repetition.max) {
                (1, Some(1)) => inner,
                (0, Some(1)) => match inner.exact {
                    Some(mut words) if words.len() < MOST_WORDS => {
                        words.push(String::new());
                        Needs::exactly(words)
                    }
                    _ => Needs::default(),
                },
                (0, _) => Needs::default(),
                _ => Needs { sets: inner.closed(), exact: None },
            }
        }
        HirKind::Concat(parts) => concat(parts),
        HirKind::Alternation(parts) => alternation(parts),
    }
}

fn concat(parts: &[Hir]) -> Needs {
    let mut sets = Vec::new();
    let mut run: Option<Vec<String>> = Some(vec![String::new()]);
    let mut whole = true;
    for part in parts {
        let next = walk(part);
        match next.exact {
            Some(words) => {
                let joined = run.as_ref().and_then(|run| product(run, &words));
                if joined.is_none() {
                    whole = false;
                    sets.extend(Needs { sets: Vec::new(), exact: run.take() }.closed());
                }
                run = joined.or(Some(words));
            }
            None => {
                whole = false;
                sets.extend(Needs { sets: Vec::new(), exact: run.take() }.closed());
                sets.extend(next.sets);
            }
        }
    }
    if whole {
        return Needs { sets, exact: run };
    }
    sets.extend(Needs { sets: Vec::new(), exact: run }.closed());
    Needs { sets, exact: None }
}

fn product(left: &[String], right: &[String]) -> Option<Vec<String>> {
    if left.len() * right.len() > MOST_WORDS {
        return None;
    }
    Some(left.iter().flat_map(|l| right.iter().map(move |r| format!("{l}{r}"))).collect())
}

fn alternation(parts: &[Hir]) -> Needs {
    let walked: Vec<Needs> = parts.iter().map(walk).collect();
    if walked.iter().all(|n| n.exact.is_some()) {
        let words: Vec<String> = walked.iter().filter_map(|n| n.exact.clone()).flatten().collect();
        if words.len() <= MOST_WORDS {
            return Needs::exactly(words);
        }
    }
    // One set for the whole alternation: the best set of each branch.
    let mut words = Vec::new();
    for branch in walked {
        let Some(best) = branch.closed().into_iter().max_by_key(|set| weight(set)) else {
            return Needs::default();
        };
        words.extend(best);
    }
    words.sort();
    words.dedup();
    if words.len() > MOST_WORDS || weight(&words) == 0 {
        return Needs::default();
    }
    Needs { sets: vec![words], exact: None }
}

/// `[rR]` is the word "r"; `[ab]` is "a" or "b". Larger classes say nothing.
fn small_class(class: &Class) -> Option<Vec<String>> {
    let Class::Unicode(class) = class else { return None };
    let mut words = Vec::new();
    for range in class.ranges() {
        if range.len() > 4 {
            return None;
        }
        for c in range.start()..=range.end() {
            // `(?i)k` also means the Kelvin sign and `(?i)s` the long s; the
            // guard folds both before it looks.
            let c = match c {
                '\u{212A}' => 'k',
                '\u{17F}' => 's',
                c if c.is_ascii() => c.to_ascii_lowercase(),
                _ => return None,
            };
            if !words.contains(&c.to_string()) {
                words.push(c.to_string());
            }
        }
    }
    (!words.is_empty() && words.len() <= 4).then_some(words)
}

/// The same pattern without what `regex-syntax` cannot read, matching at
/// least as much.
fn simpler(pattern: &str) -> String {
    let chars: Vec<char> = pattern.chars().collect();
    let mut out = String::new();
    let mut at = 0;
    let mut class = 0_usize;
    while let Some(&c) = chars.get(at) {
        match c {
            '\\' => {
                let next = chars.get(at + 1).copied().unwrap_or('\\');
                if class == 0 && ('1'..='9').contains(&next) {
                    out.push_str("(?s:.*)");
                } else {
                    out.extend([c, next]);
                }
                at += 2;
                continue;
            }
            '[' => class += 1,
            ']' if class > 0 => class -= 1,
            '(' if class == 0 => {
                let ahead: String = chars.iter().skip(at + 1).take(3).collect();
                if ["?=", "?!", "?<=", "?<!"].iter().any(|look| ahead.starts_with(look)) {
                    at = past_group(&chars, at);
                    out.push_str("(?:)");
                    continue;
                }
                if ahead.starts_with("?>") {
                    out.push_str("(?:");
                    at += 3;
                    continue;
                }
            }
            _ => {}
        }
        out.push(c);
        at += 1;
    }
    out
}

/// The index after the group that opens at `at`.
fn past_group(chars: &[char], mut at: usize) -> usize {
    let (mut open, mut class) = (0_usize, 0_usize);
    while let Some(&c) = chars.get(at) {
        match c {
            '\\' => at += 1,
            '[' => class += 1,
            ']' if class > 0 => class -= 1,
            '(' if class == 0 => open += 1,
            ')' if class == 0 => {
                open -= 1;
                if open == 0 {
                    return at + 1;
                }
            }
            _ => {}
        }
        at += 1;
    }
    at
}
