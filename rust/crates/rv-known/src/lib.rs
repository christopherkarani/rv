//! What the keys of known services look like: the rules of MongoDB's
//! Kingfisher, without its engine.
//!
//! Its own library builds one large automaton out of all rules, which takes
//! seconds at every start or a trusted file on the disk, and a native library.
//! rv reads one project at a time. So here a rule is only made ready when a
//! text has one of the words that its keys come with, and most never are.
//!
//! `rules.tsv` is written by `update.py`. Nothing here asks a service about a
//! key, and no key leaves this function.

use std::collections::BTreeSet;
use std::ops::Range;
use std::sync::{LazyLock, OnceLock};

use aho_corasick::{AhoCorasick, AhoCorasickBuilder, MatchKind};
use regex::bytes::{Regex, RegexBuilder};

/// A key: what it is, and where it stands in the text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Known {
    /// Kingfisher's name for the rule: `STRIPE_ACCESS_TOKEN`.
    pub name: &'static str,
    /// Where the key itself stands, without what is around it.
    pub place: Range<usize>,
}

struct Rule {
    name: &'static str,
    /// The part of the pattern that is the key. 0 is the first one there is.
    group: usize,
    /// The bits that each letter of a key has at least.
    least: f64,
    /// How many digits, large letters and small ones a key has at least.
    needs: [usize; 3],
    pattern: &'static str,
    ready: OnceLock<Option<Regex>>,
}

struct Rules {
    all: Vec<Rule>,
    /// Finds the words, and `rules_of` says whose they are.
    words: Option<AhoCorasick>,
    rules_of: Vec<Vec<usize>>,
    /// Those without such a word.
    always: Vec<usize>,
}

static RULES: LazyLock<Rules> = LazyLock::new(|| Rules::read(include_str!("rules.tsv")));

/// The keys of known services in a text, in the order of the rules. Two rules
/// can find the same one.
#[must_use]
pub fn keys(text: &str) -> Vec<Known> {
    let mut found = Vec::new();
    for rule in RULES.for_text(text) {
        let Some(pattern) = rule.pattern() else { continue };
        for one in pattern.captures_iter(text.as_bytes()) {
            let named = one.name("TOKEN").or_else(|| one.name("token"));
            let first = || one.iter().skip(1).flatten().next().or_else(|| one.get(0));
            let key = named.or_else(|| if rule.group > 0 { one.get(rule.group) } else { first() });
            let Some(place) = key.map(|key| key.range()) else { continue };
            if text.get(place.clone()).is_some_and(|key| rule.is_met(key) && !is_a_slot(key)) {
                found.push(Known { name: rule.name, place });
            }
        }
    }
    found
}

impl Rules {
    fn read(table: &'static str) -> Self {
        let (mut all, mut words) = (Vec::new(), Vec::<&str>::new());
        let (mut rules_of, mut always) = (Vec::<Vec<usize>>::new(), Vec::new());
        for line in table.lines() {
            let mut fields = line.splitn(6, '\t');
            let mut next = || fields.next().unwrap_or("");
            let (name, own, group, least) = (next(), next(), next(), next());
            let mut needs = next().split(',').map(|count| count.parse().unwrap_or(0));
            let needs = [(); 3].map(|()| needs.next().unwrap_or(0));
            let pattern = next();
            let at = all.len();
            if own.is_empty() {
                always.push(at);
            }
            for word in own.split(',').filter(|word| !word.is_empty()) {
                if let Some(known) = words.iter().position(|known| *known == word) {
                    rules_of.get_mut(known).into_iter().for_each(|rules| rules.push(at));
                } else {
                    words.push(word);
                    rules_of.push(vec![at]);
                }
            }
            all.push(Rule {
                name,
                group: group.parse().unwrap_or(0),
                least: least.parse().unwrap_or(0.0),
                needs,
                pattern,
                ready: OnceLock::new(),
            });
        }
        let words = AhoCorasickBuilder::new()
            .ascii_case_insensitive(true)
            .match_kind(MatchKind::Standard)
            .build(&words)
            .ok();
        Self { all, words, rules_of, always }
    }

    /// The rules whose words are in a text.
    fn for_text<'a>(&'a self, text: &str) -> impl Iterator<Item = &'a Rule> {
        let mut wanted: BTreeSet<usize> = self.always.iter().copied().collect();
        let mut is_seen = vec![false; self.rules_of.len()];
        for word in self.words.iter().flat_map(|words| words.find_overlapping_iter(text)) {
            let at = word.pattern().as_usize();
            if let Some(seen) = is_seen.get_mut(at).filter(|seen| !**seen) {
                *seen = true;
                wanted.extend(self.rules_of.get(at).into_iter().flatten());
            }
        }
        wanted.into_iter().filter_map(|at| self.all.get(at))
    }
}

impl Rule {
    fn pattern(&self) -> Option<&Regex> {
        let make = || RegexBuilder::new(self.pattern).unicode(false).build().ok();
        self.ready.get_or_init(make).as_ref()
    }

    fn is_met(&self, key: &str) -> bool {
        let count = |is: fn(&u8) -> bool| key.bytes().filter(is).count();
        let [digits, large, small] = self.needs;
        count(u8::is_ascii_digit) >= digits
            && count(u8::is_ascii_uppercase) >= large
            && count(u8::is_ascii_lowercase) >= small
            && randomness(key) >= self.least
    }
}

/// What people write where a key will be: `your-api-key`, `${TOKEN}`.
fn is_a_slot(key: &str) -> bool {
    const SLOTS: [&str; 14] = [
        "example",
        "placeholder",
        "replace",
        "changeme",
        "change_me",
        "change-me",
        "your-",
        "your_",
        "redacted",
        "xxxx",
        "****",
        "${",
        "$(",
        "{{",
    ];
    let lower = key.to_ascii_lowercase();
    SLOTS.iter().any(|slot| lower.contains(slot))
}

/// How many bits each letter of a word tells: 0 for `aaaa`, and 4 for a word
/// that has each of 16 letters once.
fn randomness(word: &str) -> f64 {
    let mut counts = [0_u32; 256];
    for b in word.bytes() {
        counts.get_mut(usize::from(b)).into_iter().for_each(|count| *count += 1);
    }
    let length = u32::try_from(word.len()).map_or(f64::MAX, f64::from);
    let shares = counts.iter().filter(|count| **count > 0).map(|count| f64::from(*count) / length);
    -shares.map(|share| share * share.log2()).sum::<f64>()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_rule_can_be_made_ready() {
        for rule in &RULES.all {
            assert!(rule.pattern().is_some(), "{}", rule.name);
            assert!(rule.pattern().unwrap().captures_len() > rule.group, "{}", rule.name);
        }
        assert!(RULES.all.len() > 500 && RULES.words.is_some() && RULES.always.len() < 3);
    }

    #[test]
    fn a_key_is_found_and_a_place_for_one_is_not() {
        let found = |text: &str| {
            let keys = keys(text).into_iter();
            keys.filter_map(|key| text.get(key.place)).map(str::to_owned).collect::<Vec<_>>()
        };
        // Its name is beside it, and the letters alone would say nothing.
        let hex = "3bc783d7c2aef6ab86428cf73004ac77";
        assert_eq!(found(&format!("DATADOG_API_KEY = '{hex}'")), [hex]);
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
        assert_eq!(found(&format!("ü lin_api_{long}s9T0 ü")), [format!("lin_api_{long}s9T0")]);
        for text in ["", "commit 3bc783d7c2ae", "AKIAIOSFODNN7EXAMPLE", "DATADOG_API_KEY=${KEY}"] {
            assert_eq!(found(text), Vec::<String>::new(), "{text}");
        }
    }

    #[test]
    fn randomness_is_told() {
        assert!(randomness("aaaa") < 0.01 && (randomness("0123456789abcdef") - 4.0).abs() < 0.01);
    }
}
