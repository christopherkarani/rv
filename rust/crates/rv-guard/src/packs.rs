//! The rule packs, built into the binary, and the search over them.

use std::sync::OnceLock;

use fancy_regex::Regex;
use memchr::memmem;
use rv_core::Severity;

/// One pack file, as `build/main.rs` wrote it.
#[derive(Debug)]
pub struct Pack {
    /// `core.git`.
    pub id: &'static str,
    /// `Git`, for people.
    pub title: &'static str,
    keywords: &'static [&'static str],
    safe: &'static [Pattern],
    /// What the pack stops.
    pub rules: &'static [Rule],
}

/// One thing a pack stops.
#[derive(Debug)]
pub struct Rule {
    /// The part after the colon: `reset-hard`.
    pub name: &'static str,
    /// Only high and critical rules stop.
    pub severity: Severity,
    /// What it does, for the stop card.
    pub harm: &'static str,
    /// What to run instead.
    pub instead: Option<&'static str>,
    /// Why that is safer.
    pub instead_note: Option<&'static str>,
    /// Who may run the original after all.
    pub who_acts: Option<&'static str>,
    /// The pattern never matches; code in [`crate::rules`] raises this name.
    pub by_code: bool,
    pattern: Pattern,
}

/// A pattern, compiled the first time a text could match it.
#[derive(Debug)]
pub struct Pattern {
    /// Its place in [`COMPILED`].
    id: usize,
    source: &'static str,
    spans: bool,
    needs: &'static [&'static [&'static str]],
}

include!(concat!(env!("OUT_DIR"), "/packs.rs"));

static COMPILED: [OnceLock<Option<Regex>>; PATTERNS] = [const { OnceLock::new() }; PATTERNS];

/// Every pack rv ships, on or off.
#[must_use]
pub fn all() -> &'static [Pack] {
    PACKS
}

/// The pack and rule a full name such as `core.git:reset-hard` means.
#[must_use]
pub fn rule(pack: &str, name: &str) -> Option<(&'static Pack, &'static Rule)> {
    let pack = PACKS.iter().find(|p| p.id == pack)?;
    pack.rules.iter().find(|r| r.name == name).map(|rule| (pack, rule))
}

/// A search that ran out of steps. The guard stops the command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Spent;

/// Text ready to be searched, with a folded copy for the quick look.
#[derive(Debug)]
pub struct Text<'t> {
    raw: &'t str,
    folded: String,
}

impl<'t> Text<'t> {
    /// Prepares a text.
    #[must_use]
    pub fn new(raw: &'t str) -> Self {
        let folded = if raw.is_ascii() {
            raw.to_ascii_lowercase()
        } else {
            // The two letters that `(?i)` treats as ASCII ones.
            raw.replace('\u{212A}', "k").replace('\u{17F}', "s").to_ascii_lowercase()
        };
        Self { raw, folded }
    }

    /// Whether the text holds the word, not as a part of a longer one:
    /// `git` is in `$(git log)` and not in `.gitignore` or `digit`.
    fn has_word(&self, word: &str) -> bool {
        let bytes = self.folded.as_bytes();
        let part = |at: Option<&u8>| {
            at.is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        };
        memmem::find_iter(bytes, word.as_bytes()).any(|at| {
            let before = at.checked_sub(1).and_then(|i| bytes.get(i));
            !part(before) && !part(bytes.get(at + word.len()))
        })
    }
}

impl Pattern {
    /// Whether the words any match must contain are there.
    #[must_use]
    pub fn could_match(&self, text: &Text<'_>) -> bool {
        let folded = text.folded.as_bytes();
        self.needs
            .iter()
            .all(|any| any.iter().any(|w| memmem::find(folded, w.as_bytes()).is_some()))
    }

    /// Whether the pattern matches somewhere in the text.
    ///
    /// # Errors
    ///
    /// [`Spent`] when the search took too many steps, or when the pattern
    /// does not compile, which the tests rule out for every shipped pack.
    pub fn matches(&self, text: &Text<'_>) -> Result<bool, Spent> {
        if !self.could_match(text) {
            return Ok(false);
        }
        let cell = COMPILED.get(self.id).ok_or(Spent)?;
        let regex = cell.get_or_init(|| Regex::new(self.source).ok());
        regex.as_ref().ok_or(Spent)?.is_match(text.raw).map_err(|_| Spent)
    }
}

impl Rule {
    /// The pattern, for tests that compare it with ICU.
    #[must_use]
    pub const fn pattern(&self) -> &Pattern {
        &self.pattern
    }
}

/// Which rules a search uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    /// One command on its own: every rule.
    Command,
    /// Several commands with their operators: only rules that name one, such
    /// as `curl … | sh`.
    Joined,
}

impl Pack {
    /// Whether the text holds one of the pack's words at all.
    #[must_use]
    pub fn concerns(&self, text: &Text<'_>) -> bool {
        self.keywords.iter().any(|word| {
            if word.bytes().all(|b| b.is_ascii_lowercase()) {
                text.has_word(word)
            } else {
                text.raw.contains(word)
            }
        })
    }

    /// The rules that match, unless one of the pack's safe patterns does.
    ///
    /// # Errors
    ///
    /// [`Spent`] when a search did not finish.
    pub fn search(&self, text: &Text<'_>, scope: Scope) -> Result<Vec<&'static Rule>, Spent>
    where
        Self: 'static,
    {
        if !self.concerns(text) {
            return Ok(Vec::new());
        }
        let rules: &'static [Rule] = self.rules;
        let mut found = Vec::new();
        for rule in rules {
            if (scope == Scope::Command || rule.pattern.spans) && rule.pattern.matches(text)? {
                found.push(rule);
            }
        }
        if found.is_empty() {
            return Ok(found);
        }
        for safe in self.safe {
            if safe.matches(text)? {
                return Ok(Vec::new());
            }
        }
        Ok(found)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_pattern_compiles() {
        let mut count = 0;
        for pack in all() {
            for pattern in pack.safe.iter().chain(pack.rules.iter().map(|r| &r.pattern)) {
                assert!(Regex::new(pattern.source).is_ok(), "{}: {}", pack.id, pattern.source);
                count += 1;
            }
        }
        assert_eq!((all().len(), count), (89, 1_758));
    }

    /// The quick look may let a pattern through that then does not match. It
    /// must never hold one back that would have matched.
    #[test]
    fn the_quick_look_never_hides_a_match() {
        let corpora = rv_testkit::corpora();
        let commands: Vec<String> = corpora
            .iter()
            .flat_map(|c| &c.rows)
            .filter_map(|row| row.command.clone())
            .chain(rv_testkit::false_stops())
            .flat_map(|c| [c.to_uppercase(), c])
            .collect();
        let texts: Vec<Text<'_>> = commands.iter().map(|c| Text::new(c)).collect();
        let (mut looks, mut let_through, mut matched) = (0_u32, 0_u32, 0_u32);
        for pattern in
            all().iter().flat_map(|p| p.safe.iter().chain(p.rules.iter().map(|r| &r.pattern)))
        {
            let regex = Regex::new(pattern.source).unwrap();
            for text in &texts {
                let could = pattern.could_match(text);
                let does = regex.is_match(text.raw).unwrap();
                assert!(could || !does, "{} hides {:?}", pattern.source, text.raw);
                looks += 1;
                let_through += u32::from(could);
                matched += u32::from(does);
            }
        }
        println!("{looks} looks, {let_through} let through, {matched} matched");
        assert!(matched > 1_000);
    }

    #[test]
    fn a_pack_wakes_on_whole_words() {
        let git = all().iter().find(|p| p.id == "core.git").unwrap();
        assert!(git.concerns(&Text::new("echo $(GIT log)")));
        assert!(!git.concerns(&Text::new("cat .gitignore digit")));
    }
}
