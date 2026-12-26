//! What rv knows about keys by their name: whose they are, where they may go,
//! and which variable points a program at another address.

use rv_core::{Error, Result};

use crate::{Key, KeyKind, Site};

/// A service, and the variable its programs read their key from.
#[derive(Debug, PartialEq, Eq)]
pub struct Service {
    id: &'static str,
    /// `Stripe`.
    pub name: &'static str,
    /// `STRIPE_SECRET_KEY`.
    pub variable: &'static str,
    /// Every host that is the service's own.
    pub hosts: &'static [&'static str],
    /// The variable that many of its programs take an address from.
    pub(crate) base_variable: &'static str,
    /// The address they would use without it, without `https://`.
    pub(crate) base: &'static str,
    /// How its keys start, when no other service's start so: `sk_live_`.
    pub starts: &'static [&'static str],
    /// The page where a person makes and deletes its keys, or nothing.
    pub page: &'static str,
    /// Other keys with its name in theirs go somewhere else.
    exact: bool,
}

include!(concat!(env!("OUT_DIR"), "/services.rs"));

/// The two names of an AWS key. rv keeps the pair under the second.
pub const AWS_KEY_ID: &str = "AWS_ACCESS_KEY_ID";
/// See [`AWS_KEY_ID`].
pub const AWS_SECRET: &str = "AWS_SECRET_ACCESS_KEY";

/// Parts of AWS whose answers hold new keys. Those keys would reach the
/// program, and rv has no stand-in for them.
const HANDS_OUT_KEYS: [&str; 13] = [
    "sts",
    "iam",
    "sso",
    "sso-oauth",
    "awsssoportal",
    "awsssooidc",
    "signin",
    "cognito-identity",
    "cognito-idp",
    "s3express",
    "ecr",
    "ecr-public",
    "codeartifact",
];

/// The service a variable belongs to. The exact name first; then a name that
/// holds the service's, as `STRIPE_API_KEY` and `MY_OPENAI_KEY` do.
#[must_use]
pub fn service(variable: &str) -> Option<&'static Service> {
    let exact = SERVICES.iter().find(|service| service.variable == variable);
    exact.or_else(|| {
        let mut words = variable.split('_');
        let is = |word: &str| {
            let mut named = SERVICES.iter().filter(|s| s.id.eq_ignore_ascii_case(word));
            // `supabase` is what a person types, `SUPABASE_SERVICE_ROLE_KEY`
            // is a key for a site of the person's own.
            named.find(|s| !s.exact || word.len() == variable.len())
        };
        words.find_map(is)
    })
}

/// Every service rv knows, once for each variable. The usual one comes first.
#[must_use]
pub const fn services() -> &'static [Service] {
    SERVICES
}

/// The service a key goes to. Its site says more than its name: a program
/// that speaks to one service can read another's key.
#[must_use]
pub fn of(key: &Key) -> Option<&'static Service> {
    let first = key.sites.first()?;
    let is_its = |service: &&Service| {
        first.port == 443 && service.hosts.iter().any(|host| *host == first.host)
    };
    service(&key.name).filter(is_its).or_else(|| SERVICES.iter().find(is_its))
}

/// Whose key this is, by how it starts.
#[must_use]
pub fn whose(value: &str) -> Option<&'static Service> {
    SERVICES.iter().find(|service| service.starts.iter().any(|start| value.starts_with(start)))
}

/// Names that a run or the computer itself gives a meaning to. A key by one of
/// these would break the program or let it past rv.
const TAKEN: [&str; 8] =
    ["PATH", "HOME", "SHELL", "USER", "TMPDIR", "LD_PRELOAD", "NODE_OPTIONS", "NO_PROXY"];

/// Checks that a key can have this name: that of an environment variable.
///
/// # Errors
///
/// When it cannot. The message does not repeat the name: people paste the
/// key itself here.
pub fn check_name(name: &str) -> Result<()> {
    const EXAMPLE: Option<&str> = Some("rv keys add STRIPE_SECRET_KEY");
    let refuse = |what: &str| Err(Error::Usage { what: what.to_owned(), try_this: EXAMPLE });
    let is_name = name.len() <= 100
        && name.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
    if !is_name {
        return refuse(
            "A key goes by the variable that programs read it from: letters, digits and _. \
             rv asks for the key itself.",
        );
    }
    let taken =
        TAKEN.iter().chain(&crate::run::PROXY_VARIABLES).chain(&crate::run::TRUST_VARIABLES);
    if taken.into_iter().any(|taken| taken.eq_ignore_ascii_case(name)) {
        return refuse("That variable is not a key. Programs need it for something else.");
    }
    Ok(())
}

/// How a key by this name is used.
#[must_use]
pub fn kind(variable: &str) -> KeyKind {
    if [AWS_KEY_ID, AWS_SECRET].contains(&variable) { KeyKind::AwsSigning } else { KeyKind::Sent }
}

/// Reads a site as a person writes it: `api.acme.com`, with a port, or a whole
/// `https://` address.
///
/// # Errors
///
/// When it is not one exact name on the internet that speaks HTTPS.
pub fn site(text: &str, kind: KeyKind) -> Result<Site> {
    const EXAMPLE: Option<&str> = Some("rv keys add ACME_API_KEY --for api.acme.com");
    let refuse = |what: String| Error::Usage { what, try_this: EXAMPLE };
    let text = text.trim();
    let rest = match text.split_once("://") {
        None => text,
        Some(("https", rest)) => rest,
        Some(_) => {
            return Err(refuse("A key only travels over https.".to_owned()));
        }
    };
    let place = rest.split(['/', '?', '#']).next().unwrap_or("");
    let (host, port) = match place.split_once(':') {
        None => (place, Some(443)),
        Some((host, port)) => (host, port.parse().ok().filter(|port| *port != 0)),
    };
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    let label = |label: &str| {
        (1..=63).contains(&label.len())
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    };
    let mut labels = host.split('.');
    let is_name = host.contains('.')
        && labels.all(label)
        && !host.rsplit('.').next().is_some_and(|last| last.bytes().all(|b| b.is_ascii_digit()));
    let (true, Some(port)) = (is_name, port) else {
        return Err(refuse(format!(
            "\u{201c}{place}\u{201d} is not the full name of a site. It cannot be a number or hold a *."
        )));
    };
    if kind == KeyKind::AwsSigning
        && let Some((part, _)) = aws_part(&host)
        && HANDS_OUT_KEYS.contains(&part)
    {
        return Err(refuse(format!(
            "{host} hands out new AWS keys, and a program would see those. rv does not sign for it."
        )));
    }
    Ok(Site { host, port })
}

/// Which part of AWS a host is, and in which region: `s3` and `eu-central-1`
/// for `photos.s3.eu-central-1.amazonaws.com`. `None` outside Amazon.
pub(crate) fn aws_part(host: &str) -> Option<(&str, &str)> {
    let inner = host.strip_suffix(".amazonaws.com").or(host.strip_suffix(".amazonaws.com.cn"))?;
    let (before, last) = inner.rsplit_once('.').unwrap_or(("", inner));
    // `iam.amazonaws.com` names no region. It is signed for the first one.
    let is_region = last.contains('-') && last.ends_with(|c: char| c.is_ascii_digit());
    let (part, region) = if is_region { (before, last) } else { (inner, "us-east-1") };
    // `runtime.sagemaker` is sagemaker, `photos.s3` is s3.
    let part = part.rsplit('.').next().unwrap_or(part);
    let part = match part {
        "email" | "email-smtp" => "ses",
        name if name.starts_with("bedrock") => "bedrock",
        name => name,
    };
    Some((part, region))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_service_is_here() {
        let ids: std::collections::BTreeSet<_> = SERVICES.iter().map(|s| s.id).collect();
        assert!(ids.len() >= 40, "{ids:?}");
        let stripe = service("STRIPE_SECRET_KEY").unwrap();
        assert_eq!((stripe.name, stripe.hosts), ("Stripe", ["api.stripe.com"].as_slice()));
        assert_eq!(service("GITHUB_TOKEN").unwrap().hosts, ["api.github.com", "github.com"]);
        assert_eq!(service("OPENAI_API_KEY").unwrap().base, "api.openai.com/v1");
        assert_eq!(service("STRIPE_API_KEY").unwrap().name, "Stripe");
        assert_eq!(service("ACME_API_KEY"), None);
        assert_eq!(service("supabase").unwrap().hosts, ["api.supabase.com"]);
        assert_eq!(service("SUPABASE_SERVICE_ROLE_KEY"), None, "it goes to the project's site");
        // Setup asks no one which site these are for.
        for (variable, host) in [
            ("TAVILY_API_KEY", "api.tavily.com"),
            ("TELEGRAM_BOT_TOKEN", "api.telegram.org"),
            ("NVIDIA_API_KEY", "integrate.api.nvidia.com"),
            ("BRAVE_API_KEY", "api.search.brave.com"),
            ("JINA_API_KEY", "r.jina.ai"),
            ("FIGMA_API_KEY", "api.figma.com"),
        ] {
            assert!(service(variable).unwrap().hosts.contains(&host), "{variable}");
        }
        for service in SERVICES {
            for host in service.hosts {
                assert_eq!(site(host, KeyKind::Sent).unwrap(), Site::new(host));
            }
        }
    }

    #[test]
    fn a_key_says_whose_it_is() {
        let whose = |value: &str| whose(value).map(|service| service.variable);
        for (value, variable) in [
            ("sk_test_x", "STRIPE_SECRET_KEY"),
            ("sk-ant-api03-x", "ANTHROPIC_API_KEY"),
            ("sk-or-v1-x", "OPENROUTER_API_KEY"),
            ("sk-proj-x", "OPENAI_API_KEY"),
            ("github_pat_x", "GITHUB_TOKEN"),
            ("ntn_x", "NOTION_API_KEY"),
            ("tvly-x", "TAVILY_API_KEY"),
            ("nvapi-x", "NVIDIA_API_KEY"),
        ] {
            assert_eq!(whose(value), Some(variable), "{value}");
        }
        // Several services have keys like these.
        assert_eq!((whose("sk-0123"), whose("sk_0123"), whose("")), (None, None, None));
        let all: Vec<(&str, &str)> = SERVICES
            .iter()
            .flat_map(|service| service.starts.iter().map(|start| (service.id, *start)))
            .collect();
        for (id, start) in &all {
            assert!(start.len() >= 3);
            let same = all.iter().find(|(other, more)| other != id && more.starts_with(start));
            assert_eq!(same, None, "{id} {start}");
        }
        for service in SERVICES.iter().filter(|service| !service.page.is_empty()) {
            assert!(service.page.starts_with("https://"), "{}", service.id);
        }
    }

    #[test]
    fn a_name_is_a_variable() {
        for name in ["STRIPE_SECRET_KEY", "_x9", "npm_config__authToken"] {
            assert!(check_name(name).is_ok(), "{name}");
        }
        for name in
            ["", "9X", "A-B", "A B", "A=B", "PATH", "https_proxy", "SSL_CERT_FILE", "Zürich"]
        {
            let refused = check_name(name).unwrap_err().to_string();
            assert!(name.len() < 3 || !refused.contains(name), "{refused}");
        }
    }

    #[test]
    fn a_site_is_one_exact_name() {
        let read = |text| site(text, KeyKind::Sent).map(|site| site.to_string());
        assert_eq!(read("API.Acme.com").unwrap(), "api.acme.com");
        assert_eq!(read("https://api.acme.com/v1?x=1").unwrap(), "api.acme.com");
        assert_eq!(read("api.acme.com:8443").unwrap(), "api.acme.com:8443");
        for wrong in [
            "",
            "http://api.acme.com",
            "*.acme.com",
            "10.0.0.1",
            "[::1]",
            "localhost",
            "a b.com",
            "acme.com@evil.com",
            "acme..com",
            "acme.com:0",
            "acme.com:https",
            "acme.com\nevil.com",
        ] {
            assert!(read(wrong).is_err(), "{wrong}");
        }
    }

    #[test]
    fn a_part_of_aws_is_read_from_its_name() {
        for (host, part) in [
            ("s3.eu-central-1.amazonaws.com", ("s3", "eu-central-1")),
            ("photos.s3.eu-central-1.amazonaws.com", ("s3", "eu-central-1")),
            ("a.b.s3.us-west-2.amazonaws.com", ("s3", "us-west-2")),
            ("s3.amazonaws.com", ("s3", "us-east-1")),
            ("runtime.sagemaker.us-east-1.amazonaws.com", ("sagemaker", "us-east-1")),
            ("bedrock-runtime.us-east-1.amazonaws.com", ("bedrock", "us-east-1")),
            ("dynamodb.us-gov-west-1.amazonaws.com", ("dynamodb", "us-gov-west-1")),
            ("sqs.cn-north-1.amazonaws.com.cn", ("sqs", "cn-north-1")),
        ] {
            assert_eq!(aws_part(host), Some(part), "{host}");
        }
        assert_eq!(aws_part("abc.r2.cloudflarestorage.com"), None);
        assert_eq!(aws_part("amazonaws.com.evil.test"), None);
        for host in ["sts.amazonaws.com", "sts.eu-west-1.amazonaws.com", "iam.amazonaws.com"] {
            assert!(site(host, KeyKind::AwsSigning).is_err(), "{host}");
        }
    }
}
