//! Small questions about one word.

use rv_shell::Word;

/// The command names of this rv and of the Swift rv beside it. The last one is
/// the build before this one, which `release/put-in.sh` keeps.
const NAMES: [&str; 4] = ["rv", rv_core::paths::COMMAND_NAME, "rv-cli", "rv.before"];

/// Whether a word in the program's place runs rv: `rv`, `~/.rv2/bin/rv`,
/// `r[v]`, `$RV`, `$(which rv)`.
pub(crate) fn is_rv(word: &Word) -> bool {
    if names_rv(&word.text) {
        return true;
    }
    // A word rv cannot fill in, but which says where it comes from.
    !word.exact
        && word.text.starts_with('$')
        && !word.text.contains('/')
        && (word.source.split(|c: char| !c.is_ascii_alphanumeric()))
            .any(|part| NAMES.contains(&part.to_ascii_lowercase().as_str()))
}

/// The same for text without its source.
pub(crate) fn names_rv(text: &str) -> bool {
    let name = base(text).to_ascii_lowercase();
    NAMES
        .iter()
        .any(|wanted| name == *wanted || name.contains(['r', 'v']) && glob_matches(&name, wanted))
}

/// The last part of a path.
pub(crate) fn base(path: &str) -> &str {
    path.trim_end_matches('/').rsplit('/').next().unwrap_or(path)
}

/// Whether part of a word is only known when the shell runs it.
pub(crate) fn is_open(word: &str) -> bool {
    word.contains(['$', '`'])
}

/// Whether a word holds characters the shell fills in with file names.
pub(crate) fn has_glob(word: &str) -> bool {
    word.contains(['*', '?', '['])
}

/// Whether `pattern`, a word as the shell sees it, can stand for `name`.
/// Without `*`, `?` and `[…]` it must be the same. A pattern does not match
/// a leading dot by accident, as in the shell. Case counts.
pub(crate) fn glob_matches(pattern: &str, name: &str) -> bool {
    if !has_glob(pattern) {
        return pattern == name;
    }
    if name.starts_with('.') && !pattern.starts_with('.') {
        return false;
    }
    let pattern: Vec<char> = pattern.chars().take(256).collect();
    let name: Vec<char> = name.chars().collect();
    // Which places in the pattern can be reached after each letter.
    let mut at = vec![false; pattern.len() + 1];
    if let Some(first) = at.first_mut() {
        *first = true;
    }
    skip_stars(&pattern, &mut at);
    for letter in name {
        let mut next = vec![false; pattern.len() + 1];
        for (i, _) in at.iter().enumerate().filter(|(_, on)| **on) {
            let (step, stays) = match pattern.get(i) {
                None => continue,
                Some('*') => (0, true),
                Some('?') => (1, false),
                Some('[') => match class(pattern.get(i + 1..).unwrap_or(&[]), letter) {
                    Some((length, true)) => (length + 1, false),
                    Some((_, false)) => continue,
                    // No closing bracket: the bracket means itself.
                    None if letter == '[' => (1, false),
                    None => continue,
                },
                Some(same) if *same == letter => (1, false),
                Some(_) => continue,
            };
            if let Some(place) = next.get_mut(if stays { i } else { i + step }) {
                *place = true;
            }
        }
        skip_stars(&pattern, &mut next);
        at = next;
    }
    at.last().copied().unwrap_or(false)
}

fn skip_stars(pattern: &[char], at: &mut [bool]) {
    for (i, letter) in pattern.iter().enumerate() {
        if *letter == '*'
            && at.get(i).copied().unwrap_or(false)
            && let Some(next) = at.get_mut(i + 1)
        {
            *next = true;
        }
    }
}

/// Reads `a-z]…` after a `[`: how many letters it is, and whether `letter`
/// is in it. A named class such as `[:alpha:]` counts as holding any letter.
fn class(rest: &[char], letter: char) -> Option<(usize, bool)> {
    let not = matches!(rest.first(), Some('!' | '^'));
    let mut at = usize::from(not);
    let start = at;
    let mut found = false;
    loop {
        let one = *rest.get(at)?;
        if one == ']' && at > start {
            return Some((at + 1, found != not));
        }
        if one == '[' && rest.get(at + 1) == Some(&':') {
            let end = rest.get(at..)?.windows(2).position(|pair| pair == [':', ']'])?;
            found |= letter.is_ascii_alphanumeric();
            at += end + 2;
            continue;
        }
        if rest.get(at + 1) == Some(&'-') && rest.get(at + 2).is_some_and(|c| *c != ']') {
            let to = *rest.get(at + 2)?;
            found |= (one..=to).contains(&letter);
            at += 3;
            continue;
        }
        found |= one == letter;
        at += 1;
    }
}

/// Programs that use their words as text or file names and start nothing.
const STARTS_NOTHING: [&str; 62] = [
    ":", "[", "ag", "alias", "apropos", "awk", "base64", "basename", "bat", "cat", "cd", "chmod",
    "chown", "code", "comm", "cp", "curl", "cut", "diff", "dirname", "du", "echo", "egrep",
    "export", "false", "fgrep", "file", "gawk", "gh", "git", "grep", "gzip", "head", "hexdump",
    "hg", "jq", "less", "ln", "ls", "man", "mkdir", "more", "mv", "od", "open", "printf",
    "readlink", "realpath", "rg", "rm", "rmdir", "sed", "sort", "stat", "tail", "tar", "tee",
    "test", "touch", "tr", "type", "which",
];

/// Whether a program may start another one that its words name.
pub(crate) fn starts_others(program: &str) -> bool {
    !STARTS_NOTHING.contains(&program) && !names_rv(program)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn globs_match_as_in_the_shell() {
        for (pattern, name) in [
            ("r?", "rv"),
            ("r[v]", "rv"),
            ("unin*", "uninstall"),
            ("*", "rv"),
            (".e?v", ".env"),
            (".[!a]nv", ".env"),
            ("clau[[:alpha:]]e", "claude"),
            ("a**b", "ab"),
            ("r[a-z]", "rv"),
        ] {
            assert!(glob_matches(pattern, name), "{pattern} {name}");
        }
        for (pattern, name) in
            [("*", ".env"), ("?env", ".env"), ("r[!v]", "rv"), ("rv", "rvm"), ("r[v", "rv")]
        {
            assert!(!glob_matches(pattern, name), "{pattern} {name}");
        }
    }

    #[test]
    fn rv_is_found_by_other_names() {
        let word = |text: &str, source: &str| Word {
            text: text.into(),
            source: source.into(),
            exact: !text.contains('$'),
        };
        for (text, source) in
            [("RV", "RV"), ("~/.rv2/bin/rv", ""), ("$RV", "${RV}"), ("$(…)", "$(which rv)")]
        {
            assert!(is_rv(&word(text, source)), "{source}");
        }
        for (text, source) in
            [("rvm", "rvm"), ("server", "server"), ("$SRV", "$SRV"), ("$X/tool", "$RV/tool")]
        {
            assert!(!is_rv(&word(text, source)), "{source}");
        }
        assert!(names_rv("/usr/local/bin/r?"));
        assert!(!names_rv("*"));
    }
}
