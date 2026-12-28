//! Splits a command's arguments into options and plain words.

use rv_shell::Word;

/// A command's arguments.
pub(crate) struct Args<'r> {
    /// Options without their dashes, `-rf` as `r` and `f`, each with its
    /// value when it takes one.
    pub(crate) options: Vec<(&'r str, Option<&'r str>)>,
    pub(crate) plain: Vec<&'r Word>,
    /// How many plain words stand before `--`.
    pub(crate) before_dashes: Option<usize>,
}

/// `valued` names the options that take a value: letters and long names.
pub(crate) fn split<'r>(args: &'r [Word], valued: &[&str]) -> Args<'r> {
    let mut found = Args { options: Vec::new(), plain: Vec::new(), before_dashes: None };
    let mut rest = args.iter();
    while let Some(word) = rest.next() {
        let text = word.text.as_str();
        if found.before_dashes.is_some() || !text.starts_with('-') || text == "-" {
            found.plain.push(word);
        } else if text == "--" {
            found.before_dashes = Some(found.plain.len());
        } else if let Some(long) = text.strip_prefix("--") {
            let (name, value) = match long.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None if valued.contains(&long) => (long, rest.next().map(|w| w.text.as_str())),
                None => (long, None),
            };
            found.options.push((name, value));
        } else {
            let letters = text.get(1..).unwrap_or("");
            for (at, c) in letters.char_indices() {
                let end = at + c.len_utf8();
                let letter = letters.get(at..end).unwrap_or("");
                if !valued.contains(&letter) {
                    found.options.push((letter, None));
                    continue;
                }
                let glued = letters.get(end..).filter(|value| !value.is_empty());
                let value = glued.or_else(|| rest.next().map(|w| w.text.as_str()));
                found.options.push((letter, value));
                break;
            }
        }
    }
    found
}

impl<'r> Args<'r> {
    pub(crate) fn has(&self, names: &[&str]) -> bool {
        self.options.iter().any(|(name, _)| names.contains(name))
    }

    pub(crate) fn value(&self, names: &[&str]) -> Option<&'r str> {
        self.options.iter().find(|(name, _)| names.contains(name)).and_then(|(_, value)| *value)
    }

    /// Whether a long option is there, also cut short the way most programs
    /// allow: `--forc` for `--force`.
    pub(crate) fn has_long(&self, name: &str, shortest: usize) -> bool {
        self.options.iter().any(|(o, _)| o.len() >= shortest && name.starts_with(o))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn groups_values_and_dashes() {
        let words: Vec<Word> =
            "-rf -ofile -o x --to=y --at z a -- -b".split(' ').map(Word::plain).collect();
        let args = split(&words, &["o", "at"]);
        let options = [("r", None), ("f", None), ("o", Some("file")), ("o", Some("x"))];
        assert_eq!(args.options.get(..4).unwrap(), options);
        assert_eq!(args.options.get(4..).unwrap(), [("to", Some("y")), ("at", Some("z"))]);
        assert_eq!(args.plain.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["a", "-b"]);
        assert_eq!(args.before_dashes, Some(1));
    }
}
