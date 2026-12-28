//! Keys that stand in a project's `.env`: which there are, and how they move
//! into rv.

use std::path::{Path, PathBuf};

use rv_core::{Error, Result};
use rv_keys::index::Looks;
use rv_keys::known::{self, Service};
use rv_keys::store::{self, Spot};
use rv_keys::{Key, KeyKind, Loan, SHORTEST_VALUE, Value};

use super::add::{Named, ask_site, is_value};
use super::paste::{self, Whose};
use super::{Desk, files_with_keys, hosts, in_store, title, while_it};
use crate::look::{self, Mark, Question, Row, bold, green, grey, pad, red};
use crate::screens::run::few;

/// A key in a file of the project.
#[derive(Debug, Clone)]
pub(super) struct InFile {
    pub(super) path: PathBuf,
    /// The variable.
    pub(super) name: String,
    /// The last line it stands on.
    pub(super) line: usize,
    /// Every line that sets it to this value.
    lines: Vec<usize>,
    /// Lines before it that set another one, which rv does not keep.
    older: Vec<usize>,
    pub(super) value: Value,
    /// Where it goes, when rv can tell.
    pub(super) service: Option<&'static Service>,
}

impl InFile {
    /// `Stripe`
    pub(super) fn called(&self) -> String {
        let service = self.service.map(|service| service.name.to_owned());
        service.or_else(|| title(&self.name)).unwrap_or_else(|| self.name.clone())
    }

    /// `.env`
    pub(super) fn file(&self) -> String {
        file_name(&self.path)
    }

    /// How it ends.
    pub(super) fn ending(&self) -> Option<String> {
        Looks::of(&self.value).ending
    }
}

fn file_name(path: &Path) -> String {
    look::plain(&path.file_name().map(|name| name.to_string_lossy()).unwrap_or_default())
}

/// Whether a word behind `rv keys add` is a file and not a name.
pub(super) fn is_file(word: &str) -> bool {
    let name = word.rsplit('/').next().unwrap_or(word);
    word.contains('/') || name.starts_with('.') || name.ends_with(".env")
}

/// What stands in a file: its keys, and the names of what is none.
pub(super) struct Contents {
    pub(super) text: String,
    pub(super) keys: Vec<InFile>,
    stays: Vec<String>,
}

/// More than any `.env` needs.
pub(super) const LARGEST: u64 = 1024 * 1024;

/// The keys in the `.env` files right in this folder.
pub(super) fn in_folder(folder: &Path) -> Vec<InFile> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| is_dotenv(&entry.file_name().to_string_lossy()))
        .map(|entry| entry.path())
        .filter(|path| path.metadata().is_ok_and(|file| file.is_file() && file.len() <= LARGEST))
        .collect();
    files.sort();
    let mut found: Vec<InFile> = Vec::new();
    for path in files {
        let Ok(text) = std::fs::read_to_string(&path) else { continue };
        for one in contents(&path, text).keys {
            // `.env.local` often has what `.env` has.
            if !found.iter().any(|other| other.name == one.name) {
                found.push(one);
            }
        }
    }
    found
}

/// A template holds examples.
fn is_dotenv(name: &str) -> bool {
    const EXAMPLES: [&str; 5] = [".example", ".sample", ".template", ".dist", ".schema"];
    name.starts_with(".env") && !EXAMPLES.iter().any(|end| name.ends_with(end))
}

pub(super) fn contents(path: &Path, text: String) -> Contents {
    let (mut keys, mut stays): (Vec<InFile>, Vec<String>) = (Vec::new(), Vec::new());
    let mut open_quote = None;
    for (at, line) in text.lines().enumerate() {
        // The lines of a value that goes on: a certificate.
        if let Some(quote) = open_quote {
            if line.contains(quote) {
                open_quote = None;
            }
            continue;
        }
        let line = line.trim();
        let line = line.strip_prefix("export ").unwrap_or(line);
        let Some((name, value)) = line.split_once('=') else { continue };
        let name = name.trim_end();
        if known::check_name(name).is_err() {
            continue;
        }
        let value = value.trim();
        open_quote = ['"', '\'']
            .into_iter()
            .find(|quote| value.strip_prefix(*quote).is_some_and(|rest| !rest.contains(*quote)));
        let value = paste::unquoted(value);
        if open_quote.is_some() || !is_key(name, value) {
            if !stays.iter().any(|other| other == name) && !value.is_empty() {
                stays.push(name.to_owned());
            }
            continue;
        }
        let service = match paste::whose(value) {
            Whose::Service(service) => Some(service),
            _ => known::service(name),
        };
        let one = InFile {
            path: path.to_owned(),
            name: name.to_owned(),
            line: at + 1,
            lines: vec![at + 1],
            older: Vec::new(),
            value: Value::new(value.to_owned()),
            service,
        };
        match keys.iter_mut().find(|other| other.name == name) {
            // The last one counts.
            Some(other) => {
                let mut older = std::mem::take(&mut other.older);
                let mut lines = std::mem::take(&mut other.lines);
                if other.value.expose() != one.value.expose() {
                    older.append(&mut lines);
                }
                lines.push(at + 1);
                *other = InFile { lines, older, ..one };
            }
            None => keys.push(one),
        }
    }
    Contents { text, keys, stays }
}

/// Whether this is a key that a program sends to a service. A secret that the
/// app itself works with, such as what it signs its cookies with, is of no
/// use as a stand-in.
fn is_key(name: &str, value: &str) -> bool {
    const LOCAL: [&str; 25] = [
        "SIGNING",
        "WEBHOOK",
        "JWT",
        "COOKIE",
        "SESSION",
        "PASSWORD",
        "PASSWD",
        "PASS",
        "SALT",
        "PUBLIC",
        "PUBLISHABLE",
        "ANON",
        "DSN",
        "ENCRYPTION",
        "ENCRYPT",
        "PRIVATE",
        "NEXTAUTH",
        "DJANGO",
        "RAILS",
        "BASE",
        "AWS",
        "HASH",
        "CSRF",
        "SSH",
        "VITE",
    ];
    const APPS_OWN: [&str; 6] =
        ["SECRET", "SECRET_KEY", "APP_KEY", "APP_SECRET", "AUTH_SECRET", "BETTER_AUTH_SECRET"];
    const KEYS: [&str; 6] = ["KEY", "TOKEN", "SECRET", "APIKEY", "PAT", "KEYS"];
    const ELSEWHERE: [&str; 6] = ["encrypted:", "op://", "$", "vault:", "http://", "https://"];
    const MADE_UP: [&str; 7] = ["your", "xxxx", "changeme", "example", "...", "placeholder", "<"];
    let upper = name.to_ascii_uppercase();
    let mut words = upper.split('_');
    if words.clone().any(|word| LOCAL.contains(&word)) || APPS_OWN.contains(&&*upper) {
        return false;
    }
    let lower = value.to_ascii_lowercase();
    if value.len() < SHORTEST_VALUE
        || !value.bytes().all(|b| b.is_ascii_graphic())
        || ELSEWHERE.iter().any(|start| lower.starts_with(start))
        || MADE_UP.iter().any(|part| lower.contains(part))
    {
        return false;
    }
    match paste::whose(value) {
        Whose::Service(_) => true,
        Whose::Webhook | Whose::Public | Whose::Aws => false,
        Whose::Unknown => words.any(|word| KEYS.contains(&word)),
    }
}

/// `rv keys add .env`. `first` is one that the person picked already.
pub(super) fn add(desk: &Desk<'_>, file: &Path, first: Option<&str>) -> Result<()> {
    desk.person.check("add keys")?;
    let path = desk.here.join(file);
    let name = file_name(&path);
    let read = std::fs::metadata(&path).and_then(|about| {
        if about.len() > LARGEST { Ok(String::new()) } else { std::fs::read_to_string(&path) }
    });
    let text = match read {
        Ok(text) => text,
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => {
            let what =
                format!("There is no {name} in {}.", look::place(&desk.here, desk.paths.home()));
            return Err(Error::NotFound { what, try_this: Some("rv keys add") });
        }
        Err(why) => return Err(Error::file("Reading", &path)(why)),
    };
    let Contents { text, keys, stays } = contents(&path, text);
    look::header("keys add", &look::place(&path, desk.paths.home()));
    let stay =
        if stays.is_empty() { String::new() } else { format!("Stays there: {}", few(&stays)) };
    if keys.is_empty() {
        look::result(Mark::Off, &format!("No key in {name} that rv can keep"), "");
        if !stay.is_empty() {
            look::detail(&stay);
        }
        return Ok(());
    }
    look::detail("Keys in it");

    let has = desk.keys()?;
    let known: Vec<(bool, &str)> = keys
        .iter()
        .map(|one| {
            let here = rv_keys::index::serving(has.clone(), &desk.here);
            let mine = here.into_iter().find(|kept| kept.key.name == one.name);
            match mine {
                Some(kept) if kept.looks == Looks::of(&one.value) => (true, "rv has it already"),
                Some(_) => (false, "rv has another one here"),
                None if one.service.is_none() => (false, "rv asks which site it is for"),
                None => (true, ""),
            }
        })
        .collect();
    let picked: Vec<bool> = keys
        .iter()
        .zip(&known)
        .map(|(one, (is_usual, _))| *is_usual || first == Some(&*one.name))
        .collect();
    let rows = |picked: &[bool]| rows(&keys, &known, picked);
    let Some(picked) = desk.person.picks(&rows, picked, &stay) else { return desk.unchanged() };
    let picked: Vec<&InFile> =
        keys.iter().zip(picked).filter(|(_, is_picked)| *is_picked).map(|(one, _)| one).collect();
    if picked.is_empty() {
        look::detail("Nothing picked. Nothing changed.");
        return Ok(());
    }
    look::blank();
    let mut new = Vec::new();
    for one in &picked {
        let sites = match one.service {
            Some(service) => hosts(service),
            None => {
                let kept = has.iter().find(|kept| kept.key.name == one.name);
                let sites = kept.map(|kept| kept.key.sites.clone());
                let ask = format!("Which site is {} for?", one.name);
                let hint = "such as api.acme.com";
                match sites.or_else(|| ask_site(desk, &ask, hint, KeyKind::Sent)) {
                    Some(sites) => sites,
                    None => return desk.unchanged(),
                }
            }
        };
        new.push((Key::new(&one.name, sites, KeyKind::Sent), one.value.clone()));
    }
    let (is, them) = if new.len() == 1 { ("is", "it") } else { ("are", "them") };
    let store = desk.store()?;
    let there = in_store(&*store);
    while_it(&format!("Putting {them} {there}"), || {
        new.iter().try_for_each(|(key, value)| keep(desk, &*store, key, value))
    })?;
    let ready = format!("{} {is} ready", look::count(new.len(), "key", "keys"));
    look::success(&ready, &there);
    look::blank();

    let question = Question {
        ask: &format!("Take {them} out of {name}?"),
        answers: &["yes", "No"],
        usual: 1,
        note: "your app then starts with rv run",
    };
    if desk.person.answers(&question) != 0 {
        look::blank();
        let what = if new.len() == 1 { "key" } else { "keys" };
        look::detail(&format!(
            "{name} still has the real {what}. A box gets stand-ins either way."
        ));
        desk.next(&format!("Start an agent with {them}"), "rv claude");
        return Ok(());
    }
    // The file may have the only copy.
    store.again()?;
    for (key, value) in &new {
        let mine = Named::read(desk, &key.name)?.mine;
        if !mine.is_some_and(|kept| is_value(&*store, &kept, value)) {
            return Err(Error::NotHere(format!(
                "rv could not read {} back {there}, so it left {name} as it is.",
                key.name
            )));
        }
    }
    take_out(&path, &text, &picked)?;
    let loans: Vec<Loan> =
        new.into_iter().filter_map(|(key, value)| Loan::new(key, value).ok()).collect();
    let folder = path.parent().unwrap_or(&desk.here);
    let left = files_with_keys(&loans, folder);
    match left.iter().find(|(file, ..)| *file == name) {
        // In a comment, or inside another value.
        Some((_, key, line)) => {
            let at = line.map(|line| format!(" on line {line}")).unwrap_or_default();
            look::result(
                Mark::Partly,
                &format!("{name} still has {key}{at}"),
                "take it out by hand",
            );
        }
        None => look::success(&format!("{name} has no keys that rv keeps"), ""),
    }
    look::blank();
    for one in &picked {
        let end = one.ending().map(|end| look::plain(&end)).unwrap_or_default();
        look::say(&format!("  {} {}", red("−"), grey(&format!("{}=••••••••{end}", one.name))));
    }
    look::say(&format!("  {} {}", green("+"), grey(&note(&picked))));
    for one in picked.iter().filter(|one| !one.older.is_empty()) {
        let line = one.older.iter().max().copied().unwrap_or_default();
        look::blank();
        look::point(&format!(
            "{} {name} has another {} on line {}. rv left it there.",
            Mark::Partly,
            one.name,
            line_now(line, &picked)
        ));
    }
    if let Some((file, key, _)) = left.iter().find(|(file, ..)| *file != name) {
        look::blank();
        look::point(&format!("{} {file} has {key} too.", Mark::Partly));
    }
    let node = desk.project.join("package.json").exists();
    desk.next("Start your app", if node { "rv run npm run dev" } else { "rv run <program>" });
    Ok(())
}

fn rows(keys: &[InFile], known: &[(bool, &str)], picked: &[bool]) -> Vec<Row> {
    let called: Vec<String> = keys.iter().map(InFile::called).collect();
    let first = called.iter().map(|name| look::width(name)).max().unwrap_or(0).clamp(8, 24) + 2;
    let second = keys.iter().map(|one| one.name.len()).max().unwrap_or(0).clamp(18, 32) + 2;
    let all = keys.iter().zip(&called).zip(known).zip(picked);
    all.map(|(((one, called), (_, note)), is_picked)| {
        let mark = if *is_picked { Mark::On } else { Mark::Off };
        let end = one.ending().map(|end| look::plain(&end)).unwrap_or_default();
        let more = format!("{}{}{note}", pad(&one.name, second), pad(&end, 9));
        let called = if *is_picked { bold(&pad(called, first)) } else { pad(called, first) };
        Row::new(format!("  {mark} {called}{}", grey(more.trim_end())))
    })
    .collect()
}

/// Lets rv keep it for this project. Another project's key stays as it is.
pub(super) fn keep(
    desk: &Desk<'_>,
    store: &dyn store::Store,
    key: &Key,
    value: &Value,
) -> Result<()> {
    let folder = desk.paths.keys();
    let all = Named::read(desk, &key.name)?;
    let spot = match &all.mine {
        Some(mine) if is_value(store, mine, value) => return Ok(()),
        Some(mine) if all.is_shared => Spot::Own(Some(Box::new(mine.key.clone()))),
        Some(mine) => Spot::InPlaceOf(Box::new(mine.key.clone())),
        None => match all.others.iter().find(|kept| is_value(store, kept, value)) {
            Some(same) => {
                return rv_keys::index::allow(&folder, &same.key.filed(), &desk.project);
            }
            None => all.spot(),
        },
    };
    store::put_for(&desk.paths.keys(), store, key, value, &spot, &desk.project).map(drop)
}

/// `# STRIPE_SECRET_KEY and OPENAI_API_KEY are in rv`
fn note(picked: &[&InFile]) -> String {
    let names: Vec<String> = picked.iter().map(|one| one.name.clone()).collect();
    format!("# {} {} in rv", names.join(", "), if names.len() == 1 { "is" } else { "are" })
}

/// Where a line stands when the picked ones are out and the note is in.
fn line_now(line: usize, picked: &[&InFile]) -> usize {
    let gone = || picked.iter().flat_map(|one| one.lines.iter()).filter(|at| **at < line);
    line - gone().count() + usize::from(gone().next().is_some())
}

/// The files that shells read when they start. Whatever they export, every
/// program of the person has, and every agent.
pub(super) const SHELL: [&str; 6] =
    [".zshrc", ".zshenv", ".zprofile", ".bashrc", ".bash_profile", ".profile"];

/// Writes the file without these lines. A note stands where the first was.
///
/// A shell's start file is a script: a key's line may be all there is inside
/// an `if` or a function, and without it the shell reads nothing of the
/// rest. There each line becomes `:`, which does nothing, with the note.
pub(super) fn take_out(path: &Path, text: &str, picked: &[&InFile]) -> Result<()> {
    let writing = Error::file("Writing", path);
    // What a link points to is the file.
    let real = path.canonicalize().map_err(Error::file("Finding", path))?;
    let now = std::fs::read_to_string(&real).map_err(Error::file("Reading", path))?;
    if now != text {
        return Err(Error::NotHere(format!(
            "{} was changed meanwhile, so rv left it as it is. The keys are in rv.",
            file_name(path)
        )));
    }
    let gone: Vec<usize> = picked.iter().flat_map(|one| one.lines.iter().copied()).collect();
    let is_script = SHELL.contains(&file_name(path).as_str());
    let first = gone.iter().min().copied().filter(|_| !is_script);
    let mut new = String::new();
    for (at, line) in text.split_inclusive('\n').enumerate() {
        let whose = picked.iter().find(|one| one.lines.contains(&(at + 1)));
        if let (true, Some(one)) = (is_script, whose) {
            let indent: String =
                line.chars().take_while(|c| c.is_whitespace() && *c != '\n').collect();
            let end = if line.ends_with('\n') { "\n" } else { "" };
            new.push_str(&format!("{indent}: {}{end}", note(&[one])));
            continue;
        }
        if Some(at + 1) == first {
            new.push_str(&note(picked));
            new.push('\n');
        }
        if !gone.contains(&(at + 1)) {
            new.push_str(line);
        }
    }
    let write = || {
        let half = real.with_file_name(format!(".env.rv-{}", std::process::id()));
        let allowed = std::fs::metadata(&real)?.permissions();
        let done = std::fs::File::create_new(&half).and_then(|mut file| {
            file.set_permissions(allowed)?;
            std::io::Write::write_all(&mut file, new.as_bytes())?;
            file.sync_all()?;
            std::fs::rename(&half, &real)
        });
        if done.is_err() {
            let _ = std::fs::remove_file(&half);
        }
        done
    };
    write().map_err(writing)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(text: &str) -> (Vec<(String, usize)>, Vec<String>) {
        let all = contents(Path::new("/shop/.env"), text.to_owned());
        (all.keys.into_iter().map(|one| (one.name, one.line)).collect(), all.stays)
    }

    #[test]
    fn keys_that_are_sent_move_and_the_apps_own_secrets_stay() {
        let body = "51H8abcdefGHIJKLmnop";
        let text = format!(
            "# shop\nPORT=3000\nexport STRIPE_SECRET_KEY='sk_test_{body}'\n\
             ACME_API_KEY={body}\nDATABASE_URL=postgres://a:b@c/d\nJWT_SECRET={body}\n\
             STRIPE_WEBHOOK_SECRET=whsec_{body}\nNEXT_PUBLIC_STRIPE_KEY=pk_test_{body}\n\
             AUTH_SECRET={body}\nPAYMENTS=sk_live_{body} # live\nEMPTY_KEY=\n\
             OTHER_API_KEY=your-key-goes-here\nREF_TOKEN=op://vault/item/token\n"
        );
        let (keys, stays) = read(&text);
        let keys: Vec<(&str, usize)> = keys.iter().map(|(name, line)| (&**name, *line)).collect();
        assert_eq!(keys, [("STRIPE_SECRET_KEY", 3), ("ACME_API_KEY", 4), ("PAYMENTS", 10)]);
        assert_eq!(stays.len(), 8, "{stays:?}");
    }

    /// A shell that can't read its start file reads nothing of it.
    #[test]
    fn a_start_file_stays_a_script_the_shell_can_read() {
        let folder = tempfile::tempdir().unwrap();
        let body = ["51H8abcd", "efGHIJKL", "mnop"].concat();
        let text = format!(
            "if [ -n \"$TERM\" ]; then\n  export ACME_API_KEY={body}\nfi\n\
             keys() {{\n\texport OTHER_API_KEY={body}\n}}\nalias l='ls -la'\n"
        );
        let mode = std::os::unix::fs::PermissionsExt::from_mode(0o600);
        // A link, as dotfiles often are: the file it points to changes.
        let real = folder.path().join("zshrc");
        std::fs::write(&real, &text).unwrap();
        std::fs::set_permissions(&real, mode).unwrap();
        for name in [".zshrc", ".bashrc"] {
            let path = folder.path().join(name);
            std::fs::write(&real, &text).unwrap();
            let _ = std::fs::remove_file(&path);
            std::os::unix::fs::symlink(&real, &path).unwrap();
            let all = contents(&path, text.clone());
            let picked: Vec<&InFile> = all.keys.iter().collect();
            assert_eq!(
                picked.len(),
                2,
                "{:?}",
                all.keys.iter().map(|one| &one.name).collect::<Vec<_>>()
            );
            take_out(&path, &text, &picked).unwrap();
            let left = std::fs::read_to_string(&path).unwrap();
            assert_eq!(
                left,
                "if [ -n \"$TERM\" ]; then\n  : # ACME_API_KEY is in rv\nfi\n\
                 keys() {\n\t: # OTHER_API_KEY is in rv\n}\nalias l='ls -la'\n"
            );
            assert!(std::fs::symlink_metadata(&path).unwrap().file_type().is_symlink());
            let now = std::os::unix::fs::PermissionsExt::mode(
                &std::fs::metadata(&real).unwrap().permissions(),
            );
            assert_eq!(now & 0o777, 0o600);
            for shell in ["/bin/bash", "/bin/zsh"] {
                if Path::new(shell).exists() {
                    let read =
                        std::process::Command::new(shell).arg("-n").arg(&path).output().unwrap();
                    assert!(read.status.success(), "{shell}: {read:?}\n{left}");
                }
            }
        }
    }

    #[test]
    fn a_value_of_many_lines_is_left_alone() {
        let body = "51H8abcdefGHIJKLmnop";
        let text =
            format!("CERT_KEY=\"-----BEGIN\nGITHUB_TOKEN=ghp_{body}\n-----END\"\nA_KEY={body}");
        assert_eq!(read(&text).0, [("A_KEY".to_owned(), 4)]);
    }

    #[test]
    fn a_name_that_is_set_twice_leaves_with_each_line_of_the_kept_value() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join(".env");
        let (old, new) = ("51H8abcdefGHIJKLmnop", "61H8abcdefGHIJKLmnop");
        let text = format!("A=1\nA_KEY={new}\nB=2\nA_KEY={new}\nC=3");
        std::fs::write(&path, &text).unwrap();
        let all = contents(&path, text.clone());
        assert_eq!((all.keys.len(), all.keys[0].value.expose()), (1, new));
        take_out(&path, &text, &[&all.keys[0]]).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "A=1\n# A_KEY is in rv\nB=2\nC=3");
        // Somebody wrote to it meanwhile.
        assert!(take_out(&path, &text, &[&all.keys[0]]).is_err());

        // rv does not keep the first of two others, so that one stays.
        let text = format!("A=1\nA_KEY={new}\nA_KEY={old}\nB=2\nA_KEY={old}\n");
        std::fs::write(&path, &text).unwrap();
        let all = contents(&path, text.clone());
        let one = &all.keys[0];
        assert_eq!((one.value.expose(), &*one.lines, &*one.older), (old, &[3, 5][..], &[2][..]));
        take_out(&path, &text, &[one]).unwrap();
        let left = std::fs::read_to_string(&path).unwrap();
        assert_eq!(left, format!("A=1\nA_KEY={new}\n# A_KEY is in rv\nB=2\n"));
        assert_eq!(line_now(2, &[one]), 2);
    }

    #[test]
    fn a_word_with_a_dot_or_a_slash_is_a_file() {
        for word in [".env", "./.env", "apps/web/.env.local", "prod.env", "/tmp/.env"] {
            assert!(is_file(word), "{word}");
        }
        for word in ["stripe", "ACME_API_KEY", "env"] {
            assert!(!is_file(word), "{word}");
        }
        assert!(is_dotenv(".env.local") && !is_dotenv(".env.example"));
    }
}
