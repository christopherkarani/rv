//! Options and plain words, told apart. Programs differ in which options take
//! a value; the caller says which.

use rv_shell::Word;

pub(super) struct Args<'w> {
    /// `f` for `-f`, `--force` for `--force`, with the value it took.
    options: Vec<(&'w str, Option<Word>)>,
    /// Everything else, in order.
    pub(super) plain: Vec<&'w Word>,
    /// How many plain words stood in front of `--`, when there was one.
    pub(super) before_dashes: Option<usize>,
}

/// `short` holds the letters that take a value, `long` the long options that
/// take the next word when not written with `=`.
pub(super) fn parse<'w>(words: &'w [Word], short: &str, long: &[&str]) -> Args<'w> {
    let mut args = Args { options: Vec::new(), plain: Vec::new(), before_dashes: None };
    let mut rest = words.iter();
    while let Some(word) = rest.next() {
        let text = word.text.as_str();
        if args.before_dashes.is_some() || text == "-" || !text.starts_with('-') {
            args.plain.push(word);
        } else if text == "--" {
            args.before_dashes = Some(args.plain.len());
        } else if text.starts_with("--") || long.contains(&text) {
            let (name, value) = match text.split_once('=') {
                Some((name, value)) => {
                    (name, Some(Word { exact: word.exact, ..Word::plain(value) }))
                }
                None if long.contains(&text) => (text, rest.next().cloned()),
                None => (text, None),
            };
            args.options.push((name, value));
        } else {
            let letters = text.get(1..).unwrap_or("");
            for (at, letter) in letters.char_indices() {
                let end = at + letter.len_utf8();
                let name = letters.get(at..end).unwrap_or("");
                if !short.contains(letter) {
                    args.options.push((name, None));
                    continue;
                }
                let attached = letters.get(end..).filter(|v| !v.is_empty());
                let value = match attached {
                    Some(value) => Some(Word { exact: word.exact, ..Word::plain(value) }),
                    None => rest.next().cloned(),
                };
                args.options.push((name, value));
                break;
            }
        }
    }
    args
}

impl Args<'_> {
    /// Whether an option is there, by its letter or its long name.
    pub(super) fn has(&self, letter: char, long: &str) -> bool {
        self.options.iter().any(|(name, _)| {
            (!long.is_empty() && *name == long) || (name.len() == 1 && name.starts_with(letter))
        })
    }

    /// Whether an option is there, by its name as [`parse`] gives it.
    pub(super) fn is(&self, name: &str) -> bool {
        self.options.iter().any(|(n, _)| *n == name)
    }

    /// Whether some long option starts like this.
    pub(super) fn starts(&self, start: &str) -> bool {
        self.options.iter().any(|(name, _)| name.starts_with(start))
    }

    /// How often a letter is there: 2 for `-ff`.
    pub(super) fn count(&self, letter: char, long: &str) -> usize {
        let is = |name: &str| name == long || (name.len() == 1 && name.starts_with(letter));
        self.options.iter().filter(|(name, _)| is(name)).count()
    }

    /// The values an option was given.
    pub(super) fn values(&self, letter: char, long: &str) -> Vec<&Word> {
        self.options
            .iter()
            .filter(|(name, _)| *name == long || (name.len() == 1 && name.starts_with(letter)))
            .filter_map(|(_, value)| value.as_ref())
            .collect()
    }
}

pub(super) const RSYNC_VALUES: &[&str] = &[
    "--rsh",
    "--exclude",
    "--include",
    "--exclude-from",
    "--include-from",
    "--files-from",
    "--filter",
    "--chmod",
    "--chown",
    "--bwlimit",
    "--timeout",
    "--port",
    "--max-size",
    "--min-size",
    "--log-file",
    "--out-format",
    "--info",
    "--debug",
    "--backup-dir",
    "--suffix",
    "--compare-dest",
    "--copy-dest",
    "--link-dest",
    "--partial-dir",
    "--password-file",
    "--rsync-path",
    "--temp-dir",
    "--block-size",
    "--compress-level",
    "--skip-compress",
    "--modify-window",
    "--max-delete",
    "--usermap",
    "--groupmap",
    "--remote-option",
];

pub(super) const CURL_VALUES: &[&str] = &[
    "--output",
    "--output-dir",
    "--header",
    "--data",
    "--data-raw",
    "--data-binary",
    "--data-urlencode",
    "--json",
    "--user",
    "--request",
    "--user-agent",
    "--cookie",
    "--cookie-jar",
    "--referer",
    "--form",
    "--upload-file",
    "--write-out",
    "--proxy",
    "--max-time",
    "--range",
    "--config",
    "--cert",
    "--key",
    "--cacert",
    "--capath",
    "--continue-at",
    "--dump-header",
    "--retry",
    "--retry-delay",
    "--retry-max-time",
    "--connect-timeout",
    "--resolve",
    "--url",
    "--limit-rate",
    "--max-redirs",
    "--oauth2-bearer",
    "--proxy-user",
    "--interface",
    "--connect-to",
];
