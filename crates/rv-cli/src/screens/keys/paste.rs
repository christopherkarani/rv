//! What a person pastes: a key, a whole line with a key in it, or something
//! that is no key at all.

use rv_core::Result;
use rv_keys::known::{self, Service};
use rv_keys::{SHORTEST_VALUE, Value};

use super::Desk;
use crate::look::{self, Mark, Tone, grey};

/// A key, taken out of whatever was around it.
pub(in crate::screens) struct Paste {
    pub(in crate::screens) value: Value,
    /// `STRIPE_SECRET_KEY`, when it was pasted in front of the key.
    pub(in crate::screens) variable: Option<String>,
}

/// Takes the key out of a line: `export STRIPE_SECRET_KEY="…"`, `Bearer …`.
/// Otherwise a sentence on why this can be no key.
pub(in crate::screens) fn read(text: &str) -> std::result::Result<Paste, String> {
    let mut rest = text.trim();
    let mut variable = None;
    if let Some((before, after)) = rest.split_once(['=', ':']) {
        let name = before.trim().trim_start_matches("export ").trim().trim_matches(['"', '\'']);
        let is_name = name.starts_with(|c: char| c.is_ascii_uppercase())
            && name.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_');
        // A key can end in `=` too.
        if is_name && after.trim().len() >= SHORTEST_VALUE {
            variable = Some(name.to_owned());
            rest = after.trim();
        } else if name.eq_ignore_ascii_case("authorization") {
            rest = after.trim();
        }
    }
    rest = unquoted(rest);
    if let Some(after) = rest.get(..7).filter(|start| start.eq_ignore_ascii_case("bearer ")) {
        rest = rest.get(after.len()..).unwrap_or("").trim();
    }
    let letters = rest.chars().count();
    if letters == 0 {
        return Err("Nothing was pasted.".to_owned());
    }
    if rest.contains(char::is_whitespace) {
        return Err("There is a space in it, and a key is one word.".to_owned());
    }
    if letters < SHORTEST_VALUE {
        let are = if letters == 1 { "1 letter is" } else { &format!("{letters} letters is") };
        return Err(format!("{are} too short for a key."));
    }
    if !rest.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("There is a letter in it that no key has.".to_owned());
    }
    Ok(Paste { value: Value::new(rest.to_owned()), variable })
}

/// A value without its quotes, or without the comment behind it.
pub(super) fn unquoted(text: &str) -> &str {
    let text = text.trim().trim_end_matches([',', ';']);
    for quote in ['"', '\'', '`'] {
        if let Some((inside, _)) = text.strip_prefix(quote).and_then(|rest| rest.split_once(quote))
        {
            return inside.trim();
        }
    }
    text.split_once(" #").map_or(text, |(value, _)| value).trim()
}

/// Whose key something is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::screens) enum Whose {
    Service(&'static Service),
    /// The first half of an AWS key: `AKIA…`
    Aws,
    /// It checks messages that come in. The app needs the real one.
    Webhook,
    /// Everybody may read it.
    Public,
    /// Nothing about it says so.
    Unknown,
}

pub(in crate::screens) fn whose(value: &str) -> Whose {
    let is_id =
        value.len() == 20 && value.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit());
    if value.starts_with("AKIA") && is_id {
        return Whose::Aws;
    }
    if value.starts_with("whsec_") {
        return Whose::Webhook;
    }
    if value.starts_with("pk_live_") || value.starts_with("pk_test_") {
        return Whose::Public;
    }
    if let Some(service) = known::whose(value) {
        return Whose::Service(service);
    }
    // Longer rules know more keys. They count when they agree.
    let mut found = None;
    for rule in rv_known::keys(value) {
        let Some(service) = known::service(rule.name).filter(|_| rule.place == (0..value.len()))
        else {
            continue;
        };
        if found.is_some_and(|other: &Service| other.name != service.name) {
            return Whose::Unknown;
        }
        found = Some(service);
    }
    found.map_or(Whose::Unknown, Whose::Service)
}

/// Whether the service's keys look like this, as far as rv can tell.
pub(super) fn is_usual(service: &Service, value: &str) -> bool {
    if service.starts.is_empty() || service.starts.iter().any(|start| value.starts_with(start)) {
        return true;
    }
    let line = format!("{}={value}", service.variable);
    let is_its = |name: &str| known::service(name).is_some_and(|other| other.name == service.name);
    rv_known::keys(&line).iter().any(|rule| is_its(rule.name))
}

/// Asks until something is pasted that can be a key. `None` when the person
/// gave up.
pub(super) fn ask(desk: &Desk<'_>, question: &str) -> Result<Option<Paste>> {
    loop {
        let Some(text) = desk.person.types(question)? else { return Ok(None) };
        let paste = match read(text.expose()) {
            Ok(paste) => paste,
            Err(why) => {
                look::point(&format!("{} {why} Try once more.", Mark::Partly));
                continue;
            }
        };
        if let Some(variable) = &paste.variable {
            look::detail(&format!("Taken out of the line {variable}=…"));
        }
        let (what, why) = match whose(paste.value.expose()) {
            Whose::Webhook => (
                "That is a webhook secret. It is never sent anywhere.",
                "Your app checks with it who is calling, so it needs the real one. Leave it in .env.",
            ),
            Whose::Public => (
                "That is a publishable key. Everybody may see it.",
                "It can stay where it is. rv keeps the secret one, which starts with sk_.",
            ),
            _ => return Ok(Some(paste)),
        };
        look::blank();
        look::bar(Tone::Amber, what, "", why);
        look::blank();
    }
}

/// `•••••••••••• ends in mnop`: enough to see that the right one was pasted.
pub(in crate::screens) fn ending(text: &Value) -> String {
    let Ok(paste) = read(text.expose()) else {
        // Too little to hide anything of, and rv says what is wrong with it.
        return "•".repeat(text.expose().chars().count().min(SHORTEST_VALUE));
    };
    match rv_keys::index::Looks::of(&paste.value).ending {
        Some(end) => format!("•••••••••••• ends in {}", look::plain(&end)),
        None => "••••••••••••".to_owned(),
    }
}

/// `test key · in Keychain · clipboard emptied`, without what is empty.
pub(in crate::screens) fn notes(all: &[&str]) -> String {
    all.iter().filter(|one| !one.is_empty()).copied().collect::<Vec<_>>().join(" · ")
}

/// The question's own hint, in grey behind it.
pub(in crate::screens) fn with_hint(question: &str, hint: &str) -> String {
    format!("{question}  {}", grey(hint))
}

#[cfg(test)]
mod tests {
    use super::*;

    const BODY: &str = "51H8abcdefGHIJKLmnop";

    fn key(start: &str) -> String {
        format!("{start}{BODY}")
    }

    #[test]
    fn a_key_is_taken_out_of_what_is_around_it() {
        let key = key("sk_live_");
        for (text, variable) in [
            (key.clone(), None),
            (format!("  {key}\n"), None),
            (format!("\"{key}\""), None),
            (format!("Bearer {key}"), None),
            (format!("Authorization: Bearer {key}"), None),
            (format!("STRIPE_SECRET_KEY={key}"), Some("STRIPE_SECRET_KEY")),
            (format!("export STRIPE_SECRET_KEY='{key}' # live"), Some("STRIPE_SECRET_KEY")),
            (format!("STRIPE_SECRET_KEY = {key} # live"), Some("STRIPE_SECRET_KEY")),
            (format!("\"STRIPE_SECRET_KEY\": \"{key}\","), Some("STRIPE_SECRET_KEY")),
        ] {
            let paste = read(&text).unwrap_or_else(|why| panic!("{text}: {why}"));
            assert_eq!(paste.value.expose(), key, "{text}");
            assert_eq!(paste.variable.as_deref(), variable, "{text}");
        }
        // These are a part of the key itself.
        for whole in ["ABCDEFGHIJKLMNOP==", "12345678:abcdefghijklmnop", "abc=defghijklmnopq"] {
            assert_eq!(read(whole).unwrap().value.expose(), whole);
        }
    }

    #[test]
    fn what_is_no_key_is_said_in_a_sentence() {
        for (text, says) in [
            ("", "Nothing was pasted."),
            ("sk_live_a", "9 letters is too short for a key."),
            ("a", "1 letter is too short for a key."),
            ("this is a sentence", "There is a space in it, and a key is one word."),
            ("clé-0123456789abcdef", "There is a letter in it that no key has."),
        ] {
            assert_eq!(read(text).err().unwrap(), says);
        }
    }

    #[test]
    fn a_key_says_whose_it_is() {
        let service = |value: &str| match whose(value) {
            Whose::Service(service) => service.name,
            _ => "",
        };
        assert_eq!(service(&key("sk_test_")), "Stripe");
        assert_eq!(service(&key("sk-proj-")), "OpenAI");
        assert_eq!(service(&key("lin_api_")), "Linear");
        assert_eq!(whose(&key("whsec_")), Whose::Webhook);
        assert_eq!(whose(&key("pk_live_")), Whose::Public);
        assert_eq!(whose(concat!("AKIA", "IOSFODNN7EXAMPLE")), Whose::Aws);
        // Many services have keys like these.
        for value in [key("sk-"), key("key_"), "0123456789abcdef0123456789abcdef".to_owned()] {
            assert_eq!(whose(&value), Whose::Unknown, "{value}");
        }
    }

    #[test]
    fn a_pasted_key_shows_only_its_end() {
        let ending = |text: &str| ending(&Value::new(text.to_owned()));
        assert_eq!(ending(&key("sk_live_")), "•••••••••••• ends in mnop");
        assert_eq!(ending(&format!("A_KEY=\"{}\"", key("sk_live_"))), "•••••••••••• ends in mnop");
        assert_eq!(ending("0123456789abc"), "••••••••••••", "its end would say much about it");
        assert_eq!(ending("sk_live_a"), "•••••••••");
    }
}
