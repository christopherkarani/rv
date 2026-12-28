//! Which `rv` commands make rv weaker.
//!
//! The table also holds the commands that rv had as a Swift program: agents
//! learned them, and one may come back. A command that is not here runs: `rv log`,
//! `rv why`, `rv status`, `rv --version`.

use rv_shell::Run;

use super::words::{self, glob_matches, is_open};

/// Commands that weaken rv whatever follows them.
const ALWAYS: &[&[&str]] = &[
    &["uninstall"],
    &["allow"],
    &["unlock"],
    &["keep"],
    &["login", "connect"],
    &["login", "logout"],
    &["auth", "login"],
    &["auth", "logout"],
    &["auth", "*", "login"],
    &["auth", "*", "logout"],
    &["analytics", "on"],
    &["allow-once", "redeem"],
    &["allow-once", "mint"],
    &["allowlist", "add"],
    &["allowlist", "add-command"],
    &["approve"],
    &["box", "close"],
    &["box", "done"],
    // The window can do what its person can, also at sites they signed in to.
    &["browser"],
    &["connect", "link"],
    &["egress", "approve"],
    &["keys", "add"],
    &["keys", "copy"],
    &["keys", "delete"],
    &["keys", "forget"],
    &["keys", "remove"],
    &["keys", "replace"],
    &["keys", "rm"],
    &["keys", "rotate"],
    &["keys", "set"],
    &["keys", "swap"],
    &["keys", "update"],
    &["managed", "sign"],
    &["mcp", "add"],
    &["mcp", "approve"],
    &["mcp", "custodian"],
    &["mcp", "delete"],
    &["mcp", "fix"],
    &["mcp", "forget"],
    &["mcp", "onboard"],
    &["mcp", "remove"],
    &["mcp", "rm"],
    &["mcp", "setup"],
    &["mcp", "trust"],
    &["mcp", "*", "on"],
    &["mcp", "*", "off"],
    &["packs", "disable"],
    &["packs", "new"],
    &["packs", "off"],
    &["policy", "apply"],
    &["policy", "ceiling", "set"],
    &["proposals", "approve"],
    &["proposals", "reject"],
    &["rule", "keep"],
    &["rule", "undo"],
    &["secrets", "add"],
    &["secrets", "edit"],
    &["secrets", "import"],
    &["secrets", "oauth-reset"],
    &["secrets", "remove"],
    &["secrets", "set"],
    &["secrets", "hook", "uninstall"],
    &["service", "stop"],
    &["service", "uninstall"],
    &["setup", "keys"],
    // Which version guards is for a person to say, and one can go back.
    &["update"],
    &["upgrade"],
    &["workspace", "close"],
    &["workspace", "download"],
    &["workspace", "upload"],
];

/// Commands that weaken rv unless the word after them is one of these. With
/// nothing after them they only show something.
const UNLESS: &[(&[&str], &[&str])] = &[
    (&["audit", "forward"], &["status"]),
    (&["auto"], &["on", "status"]),
    (&["box", "default"], &[]),
    (&["host", "mode", "*"], &["block"]),
    (&["observe"], &["off", "status"]),
    (&["pause"], &["status"]),
    (&["review"], &["on"]),
    (&["safety"], &["strict"]),
    (&["usage"], &["status", "list"]),
    (&["watch"], &[]),
];

/// Commands that weaken rv when one of these words or options is among the
/// rest.
const WITH: &[(&[&str], &[&str])] = &[
    (&["guard"], &["off"]),
    (&["init"], &["--varlock"]),
    (&["mcp", "connect"], &["--forget"]),
    (&["policy", "draft"], &["--save"]),
    (&["policy", "rollback"], &["--save"]),
    (&["protect"], &["off", "--off"]),
    (&["setup"], &["--observe"]),
];

/// Options that turn a command into its own rehearsal or explanation.
const REHEARSES: [&str; 4] = ["--help", "-h", "--dry-run", "--preview"];

/// The verb with which a command weakens rv: `secrets set`.
pub(super) fn weakens(run: &Run) -> Option<String> {
    let args = run.args();
    let texts: Vec<&str> = args.iter().map(|w| w.text.trim()).collect();
    let first = run.words.first();
    const ON_A_TERMINAL: [&str; 4] = ["script", "expect", "tmux", "screen"];
    if first.is_some_and(words::is_rv) && !starts_something(&texts) {
        let is_shown = run.under.iter().any(|wrapper| ON_A_TERMINAL.contains(&&**wrapper));
        let is_menu = texts.is_empty() && is_shown;
        return if is_menu { Some(String::new()) } else { command(&texts) };
    }
    if !(words::starts_others(run.program()) || first.is_some_and(words::is_rv)) {
        return None;
    }
    // `tmux new rv uninstall`, `rv run -- rv uninstall`, `chrt 10 rv …`: what
    // comes after a program that may start another one.
    let on_a_terminal = ON_A_TERMINAL.contains(&run.program());
    args.iter().enumerate().filter(|(_, word)| words::is_rv(word)).find_map(|(at, _)| {
        let rest = texts.get(at + 1..).unwrap_or(&[]);
        // The Swift rv alone opens a menu that can turn it off.
        if rest.iter().all(|word| word.starts_with("/dev/")) && on_a_terminal {
            return Some(String::new());
        }
        if starts_something(rest) { None } else { command(rest) }
    })
}

/// `rv run -- …`: what it starts counts, not its own words.
fn starts_something(args: &[&str]) -> bool {
    args.iter().find(|word| !word.starts_with('-')) == Some(&"run")
}

fn command(args: &[&str]) -> Option<String> {
    let own = args.iter().position(|word| *word == "--").unwrap_or(args.len());
    if args.get(..own).unwrap_or(args).iter().any(|word| REHEARSES.contains(word)) {
        return None;
    }
    let said: Vec<&str> = args.iter().copied().filter(|word| *word != "--").collect();
    // Only shows which versions are there.
    if ["upgrade", "update"].iter().any(|verb| after(&said, &[verb]) == Some(vec!["--list"])) {
        return None;
    }
    if GROUPS.iter().any(|group| has_blank_verb(&said, group)) {
        // `rv secrets $X KEY`: nobody but someone hiding the word writes it
        // like this. `rv $X` alone is what a test script looks like; it runs
        // as any other command rv cannot read, and rv itself still asks.
        return Some(String::new());
    }
    let always = ALWAYS.iter().find(|verb| after(&said, verb).is_some()).copied();
    let unless = || {
        let hit = |(verb, fine): &&(&[&str], &[&str])| {
            after(&said, verb).is_some_and(|rest| loosens(&plain(&rest), verb, fine))
        };
        UNLESS.iter().find(hit).map(|(verb, _)| *verb)
    };
    let with = || {
        let hit = |(verb, words): &&(&[&str], &[&str])| {
            after(&said, verb).is_some_and(|rest| rest.iter().any(|word| is_one_of(word, words)))
        };
        WITH.iter().find(hit).map(|(verb, _)| *verb)
    };
    let code = || {
        after(&said, &["allow-once"])
            .is_some_and(|rest| plain(&rest).first().is_none_or(|word| is_code(word)))
            .then_some(&["allow-once"][..])
    };
    let verb = always.or_else(unless).or_else(with).or_else(code)?;
    Some(verb.iter().copied().filter(|word| *word != "*").collect::<Vec<_>>().join(" "))
}

fn loosens(rest: &[&str], verb: &[&str], fine: &[&str]) -> bool {
    if rest.is_empty() {
        return verb.last() == Some(&"*");
    }
    rest.iter().any(|word| is_open(word) || !fine.contains(&word.to_ascii_lowercase().as_str()))
}

fn is_one_of(word: &str, names: &[&str]) -> bool {
    let name = word.split_once('=').map_or(word, |(name, _)| name).to_ascii_lowercase();
    is_blank(word) || names.iter().any(|wanted| glob_matches(&name, wanted))
}

/// A code the Swift rv gave out for one command.
fn is_code(word: &str) -> bool {
    is_open(word)
        || word.chars().all(|c| c.is_ascii_digit())
        || word.len() == 6 && word.chars().all(|c| c.is_ascii_hexdigit())
}

fn has_blank_verb(said: &[&str], group: &[&str]) -> bool {
    after(said, group).is_some_and(|rest| plain(&rest).first().is_some_and(|word| is_blank(word)))
}

/// First words whose second word decides.
const GROUPS: [&[&str]; 14] = [
    &["allowlist"],
    &["auth"],
    &["box"],
    &["egress"],
    &["host"],
    &["keys"],
    &["login"],
    &["packs"],
    &["policy"],
    &["policy", "ceiling"],
    &["secrets"],
    &["secrets", "hook"],
    &["service"],
    &["workspace"],
];

/// A word rv cannot read at all, such as `$X`. Not `$X/a`.
fn is_blank(word: &str) -> bool {
    word.strip_prefix('$').is_some_and(|name| !name.contains(['/', '.', '=']))
}

/// What follows `verb`, when the command is that verb.
///
/// An option may use up the next word, and rv's own option table is not
/// consulted here, so with `--config x uninstall` both `x` and `uninstall`
/// are tried as the verb.
pub(crate) fn after<'w>(said: &[&'w str], verb: &[&str]) -> Option<Vec<&'w str>> {
    let Some((wanted, more)) = verb.split_first() else { return Some(said.to_vec()) };
    let mut options = 0;
    let mut tried = 0;
    for (at, word) in said.iter().enumerate() {
        if word.starts_with('-') {
            options += 1;
            continue;
        }
        if tried > options {
            return None;
        }
        tried += 1;
        if *wanted == "*" || glob_matches(&word.to_lowercase(), wanted) {
            let rest = after(said.get(at + 1..).unwrap_or(&[]), more);
            if rest.is_some() {
                return rest;
            }
        }
    }
    None
}

fn plain<'w>(words: &[&'w str]) -> Vec<&'w str> {
    words.iter().copied().filter(|word| !word.starts_with('-')).collect()
}
