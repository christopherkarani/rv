//! The name of a website that a person signs in to.

use std::fmt;

/// A website by its name, such as `staging.shop.com`. Never an address by
/// number, and never this computer or a box.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Site(String);

impl Site {
    /// Reads what a person typed: a name, or an address on that site.
    #[must_use]
    pub fn parse(typed: &str) -> Option<Self> {
        let name = typed.trim().to_ascii_lowercase();
        let name = without_scheme(&name);
        let name = name.split(['/', '?', '#']).next().unwrap_or_default();
        let name = name.strip_suffix(":443").unwrap_or(name).trim_end_matches('.');
        let labels: Vec<&str> = name.split('.').collect();
        let is_label = |label: &&str| {
            let is_letter = |byte: u8| byte.is_ascii_alphanumeric() || byte == b'-';
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.bytes().all(is_letter)
        };
        let ends_well = labels
            .last()
            .is_some_and(|last| last.len() > 1 && last.starts_with(|c: char| c.is_alphabetic()));
        let fits = labels.len() > 1 && name.len() <= 253 && labels.iter().all(is_label);
        (fits && ends_well && !name.ends_with(".localhost")).then(|| Self(name.to_owned()))
    }

    /// Whether somebody named a page of their own computer or box, which
    /// needs no sharing.
    #[must_use]
    pub fn is_local(typed: &str) -> bool {
        let name = typed.trim().to_ascii_lowercase();
        let name = without_scheme(&name);
        let host = name.split(['/', ':', '?', '#']).next().unwrap_or_default();
        host == "localhost"
            || host.ends_with(".localhost")
            || host.starts_with("127.")
            || name.starts_with("[::1]")
    }

    /// The name.
    #[must_use]
    pub fn name(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for Site {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

fn without_scheme(name: &str) -> &str {
    name.strip_prefix("https://").or_else(|| name.strip_prefix("http://")).unwrap_or(name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_site_is_a_name_with_a_dot() {
        for (typed, name) in [
            ("staging.shop.com", "staging.shop.com"),
            ("https://Staging.Shop.com:443/login?next=/", "staging.shop.com"),
            ("shop.com.", "shop.com"),
            ("xn--bcher-kva.example", "xn--bcher-kva.example"),
        ] {
            assert_eq!(Site::parse(typed).unwrap().name(), name);
        }
        for typed in [
            "",
            "shop",
            "localhost",
            "localhost:3000",
            "app.localhost",
            "127.0.0.1",
            "10.0.0.7",
            "../x",
            "a..b",
            "-a.com",
            "a.com:8080",
            "user@shop.com",
            "[::1]",
            "shop.c",
            "a b.com",
        ] {
            assert_eq!(Site::parse(typed), None, "{typed}");
        }
    }

    #[test]
    fn local_pages_need_no_sharing() {
        for typed in
            ["localhost", "http://localhost:3000/x", "a.localhost", "127.0.0.1:80", "[::1]:3"]
        {
            assert!(Site::is_local(typed), "{typed}");
        }
        assert!(!Site::is_local("localhost.shop.com"));
    }
}
