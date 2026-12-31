//! The files that hold keys, by name.

use super::{Takes, left_out};
use crate::rules::rv_itself::spots::{Fit, Name};
use crate::rules::rv_itself::touch::How;
use crate::rules::rv_itself::words::glob_matches;

/// Where a file must be to count.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    /// The name alone says it, in any folder. Projects have these.
    Name,
    /// `.env.` and something, except the examples people commit.
    EnvVariant,
    /// A folder or file of the home folder. The path counts wherever it
    /// stands, so a copy of a home folder counts too.
    Home,
}

/// One row: the rule's name, what to look for, and what it is, for the card.
pub(super) struct KeyFile {
    pub(super) id: &'static str,
    pub(super) path: &'static str,
    pub(super) kind: Kind,
}

impl KeyFile {
    /// Whether it is lines of `NAME=value`.
    pub(super) fn is_dotenv(&self) -> bool {
        self.path == ".env" || self.kind == Kind::EnvVariant
    }

    /// Whether this happens to a file beside the keys that is no secret: a
    /// public key that is read, a server that is added to those SSH knows.
    pub(super) fn is_to_share(&self, name: &Name, how: How) -> bool {
        let is_open = |file: &String| {
            file.ends_with(".pub") && how.opens()
                || file == "known_hosts" && matches!(how, How::Reads | How::Adds)
                // Which computers there are, and which key opens which.
                || file == "config" && how == How::Reads
        };
        // Also with links followed: `x.pub` can lead to the private key.
        self.path == ".ssh" && name.readings().all(|parts| parts.last().is_some_and(is_open))
    }
}

const fn row(id: &'static str, path: &'static str, kind: Kind) -> KeyFile {
    KeyFile { id, path, kind }
}

/// The rows of `SecretPathCatalog.dayOne`, in its order: the first that fits
/// names the rule. `.config/rv` is not here, because parts of it may be read
/// (`own`).
pub(super) const KEY_FILES: [KeyFile; 34] = [
    row("secrets/env", ".env", Kind::Name),
    row("secrets/env-variant", ".env.", Kind::EnvVariant),
    row("secrets/npmrc", ".npmrc", Kind::Name),
    row("secrets/pypirc", ".pypirc", Kind::Name),
    row("secrets/netrc", ".netrc", Kind::Name),
    row("secrets/git-credentials", ".git-credentials", Kind::Name),
    row("secrets/id-rsa", "id_rsa", Kind::Name),
    row("secrets/id-ed25519", "id_ed25519", Kind::Name),
    row("secrets/id-ecdsa", "id_ecdsa", Kind::Name),
    row("secrets/credentials", "credentials", Kind::Name),
    row("secrets/org-key-private", "org-key.private", Kind::Name),
    row("secrets/home-ssh", ".ssh", Kind::Home),
    row("secrets/home-aws", ".aws", Kind::Home),
    row("secrets/home-gcp", ".gcp", Kind::Home),
    row("secrets/home-gcloud", ".config/gcloud", Kind::Home),
    row("secrets/home-kube", ".kube/config", Kind::Home),
    row("secrets/home-docker", ".docker/config.json", Kind::Home),
    row("secrets/host-pi-auth", ".pi/agent/auth.json", Kind::Home),
    row("secrets/host-grok-auth", ".grok/auth.json", Kind::Home),
    row("secrets/host-opencode-auth", ".local/share/opencode/auth.json", Kind::Home),
    row("secrets/host-opencode-mcp-auth", ".local/share/opencode/mcp-auth.json", Kind::Home),
    row("secrets/home-azure", ".azure", Kind::Home),
    row("secrets/home-gnupg", ".gnupg", Kind::Home),
    row("secrets/home-keychains", "library/keychains", Kind::Home),
    row("secrets/home-keyrings", ".local/share/keyrings", Kind::Home),
    row("secrets/home-password-store", ".password-store", Kind::Home),
    row("secrets/home-gh", ".config/gh", Kind::Home),
    row("secrets/host-claude-auth", ".claude/.credentials.json", Kind::Home),
    row("secrets/host-cursor-auth", ".cursor/auth.json", Kind::Home),
    row("secrets/host-cursor-config-auth", ".config/cursor/auth.json", Kind::Home),
    row("secrets/host-codex-auth", ".codex/auth.json", Kind::Home),
    row("secrets/host-hermes-auth", ".hermes/auth.json", Kind::Home),
    row("secrets/host-openclaw-auth", ".openclaw/credentials", Kind::Home),
    row("secrets/host-antigravity-auth", ".gemini/oauth_creds.json", Kind::Home),
];

/// The first row a name fits. When the command keeps all that is below the
/// name, a folder on the way to a key file counts too.
pub(super) fn find(name: &Name, takes: Takes) -> Option<&'static KeyFile> {
    KEY_FILES.iter().find(|row| match row.kind {
        Kind::Name => name.readings().any(|parts| parts.last().is_some_and(|p| is(p, row.path))),
        Kind::EnvVariant => name.readings().any(|parts| parts.last().is_some_and(|p| variant(p))),
        Kind::Home => {
            // A Mac's own certificates, which everybody has.
            let is_apples = |parts: &[String]| parts.first().is_some_and(|p| p == "system");
            let is_inside = name.in_any(row.path) == Some(Fit::Inside)
                && !(row.path == "library/keychains" && name.readings().all(is_apples));
            let is_taken = || match takes {
                Takes::Named => false,
                Takes::AllBut(left_out) => {
                    is_on_the_way(name, row.path) && !left_out::has(left_out, row.path)
                }
            };
            is_inside || is_taken()
        }
    })
}

/// Whether the name is a folder of the home folder that holds `path`: `~/.pi`
/// and `~/.pi/agent` hold `.pi/agent/auth.json`. The home folder itself does
/// not count, and neither does a project's own `.pi`.
fn is_on_the_way(name: &Name, path: &str) -> bool {
    let parts: Vec<&str> = path.split('/').collect();
    (1..parts.len()).any(|end| {
        let folder = parts.get(..end).unwrap_or_default().join("/");
        name.below_home(&folder).iter().any(|rest| rest.is_empty())
    })
}

/// `cat *` and `cat c*` open whatever is there; they do not ask for a key
/// file. `cat .env*`, `cat .e?v` and `cat id_*` do.
fn is(given: &str, wanted: &str) -> bool {
    let letters = given.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '_').count();
    glob_matches(given, wanted) && (given.starts_with('.') || letters >= 2)
}

pub(super) fn variant(given: &str) -> bool {
    const EXAMPLES: [&str; 7] =
        ["example", "sample", "template", "defaults", "dist", "tmpl", "schema"];
    let Some(rest) = given.strip_prefix(".env.") else { return false };
    let mut parts = rest.split('.');
    !rest.is_empty()
        // `.env.example`, `.env.example.local`, `.env.local.example`.
        && !parts.next().is_some_and(|first| EXAMPLES.contains(&first))
        && !parts.next_back().is_some_and(|last| EXAMPLES.contains(&last))
        // `.env.ts` and `.env.d.ts` are code.
        && !matches!(rest, "ts" | "js" | "d.ts" | "mjs" | "go" | "py" | "rb")
}
