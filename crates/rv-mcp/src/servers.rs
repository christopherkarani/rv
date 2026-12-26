//! `mcp/servers.json`: the servers every agent shares.
//!
//! The file says how to reach each server and which of rv's keys it uses, by
//! name. It never holds a key, a sign-in or anything else that is secret:
//! those are in the [`Vault`](crate::Vault).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use rv_core::{App, Error, Result};
use serde::{Deserialize, Serialize};

use crate::{Reach, files};

/// How a server is reached.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum How {
    /// A program on this computer that speaks over its input and output.
    Program {
        /// Its name, or its whole path.
        program: String,
        /// What it is started with.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        arguments: Vec<String>,
        /// Variables that are not secret.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        variables: BTreeMap<String, String>,
        /// The folder it starts in. The app's own when there is none.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        folder: Option<PathBuf>,
    },
    /// A server on the internet, or one that already runs on this computer.
    Address {
        /// `https://mcp.linear.app/mcp`
        url: String,
        /// What every request carries. `${NAME}` stands for a key.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        headers: BTreeMap<String, String>,
    },
}

impl How {
    /// The server's address, for one that has an address.
    #[must_use]
    pub fn url(&self) -> Option<&str> {
        match self {
            Self::Address { url, .. } => Some(url),
            Self::Program { .. } => None,
        }
    }

    /// The host and port of an address: what a key or a sign-in may go to.
    #[must_use]
    pub fn site(&self) -> Option<rv_keys::Site> {
        site(self.url()?)
    }

    /// Whether both reach the same server.
    #[must_use]
    pub fn is_same(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Address { url: a, .. }, Self::Address { url: b, .. }) => {
                a.trim_end_matches('/') == b.trim_end_matches('/')
            }
            (
                Self::Program { program: a, arguments: with, .. },
                Self::Program { program: b, arguments: other, .. },
            ) => a == b && with == other,
            _ => false,
        }
    }

    /// Both as one, with the settings of both. `None` when they are different
    /// servers, or when one setting has two values: `PROFILE=work` in one app
    /// and `PROFILE=home` in another are two.
    #[must_use]
    pub fn joined(&self, other: &Self) -> Option<Self> {
        if !self.is_same(other) {
            return None;
        }
        let mut both = self.clone();
        match (&mut both, other) {
            (Self::Address { headers, .. }, Self::Address { headers: more, .. }) => {
                take_all(headers, more)?;
            }
            (
                Self::Program { variables, folder, .. },
                Self::Program { variables: more, folder: other, .. },
            ) => {
                take_all(variables, more)?;
                if folder != other {
                    return None;
                }
            }
            _ => return None,
        }
        Some(both)
    }
}

/// Adds what is missing. `None` when a name has another value.
fn take_all(ours: &mut BTreeMap<String, String>, more: &BTreeMap<String, String>) -> Option<()> {
    more.iter().try_for_each(|(name, value)| {
        let kept = ours.entry(name.clone()).or_insert_with(|| value.clone());
        (kept == value).then_some(())
    })
}

/// The host and port in an address.
pub(crate) fn site(url: &str) -> Option<rv_keys::Site> {
    let (kind, rest) = url.split_once("://")?;
    let port = if kind.eq_ignore_ascii_case("https") { 443 } else { 80 };
    let place = rest.split(['/', '?', '#']).next().filter(|place| !place.contains('@'))?;
    // `[::1]:3000`
    let split = place.rfind(':').filter(|at| place.rfind(']').is_none_or(|end| end < *at));
    let (host, port) = match split {
        Some(at) => (place.get(..at)?, place.get(at + 1..)?.parse().ok()?),
        None => (place, port),
    };
    (!host.is_empty()).then(|| rv_keys::Site { port, ..rv_keys::Site::new(host) })
}

/// Whether an address is on this computer, so that plain `http` is safe.
#[must_use]
pub fn is_here(url: &str) -> bool {
    site(url).is_some_and(|site| {
        let host = site.host.trim_matches(['[', ']']);
        host == "localhost"
            || host.parse::<std::net::IpAddr>().is_ok_and(|address| address.is_loopback())
    })
}

/// What was in an app's own list, so that it can be put back there.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Before {
    /// Whose list.
    pub app: App,
    /// The file it was in.
    pub file: PathBuf,
    /// Under which name.
    pub name: String,
    /// The app's own words for it, with a mark in the place of each secret.
    /// See [`copied::hide`](crate::copied::hide).
    pub entry: serde_json::Value,
}

/// One server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Server {
    /// What a person types and agents see: `linear`.
    pub name: String,
    /// How it is reached.
    #[serde(flatten)]
    pub how: How,
    /// Whether agents have it.
    #[serde(default = "yes")]
    pub on: bool,
    /// The apps that do not have it although it is on.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub not_in: Vec<App>,
    /// The person's word on it for the boxes of a project. Without one,
    /// [`reach`](crate::reach) decides.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub boxes: BTreeMap<PathBuf, bool>,
    /// Their word on it for every other box.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub other_boxes: Option<bool>,
    /// Keys from `rv keys` that it uses, by their variable. A program gets a
    /// stand-in, and a header the key itself.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub keys: Vec<String>,
    /// Values that rv keeps for this server alone, by their variable. It gets
    /// them as they are, because rv does not know where they are sent.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub own: Vec<String>,
    /// Whether a person signs in to it in the browser.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub signs_in: bool,
    /// When they did so last.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signed_in: Option<Timestamp>,
    /// Where programs were found when it was added. An app started from the
    /// Dock knows fewer places than a terminal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The apps that had it themselves before rv.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub before: Vec<Before>,
    /// When it was added.
    pub added: Timestamp,
}

const fn yes() -> bool {
    true
}

impl Server {
    /// A server that is on for everyone and uses no key.
    #[must_use]
    pub fn new(name: &str, how: How) -> Self {
        Self {
            name: name.to_owned(),
            how,
            on: true,
            not_in: Vec::new(),
            boxes: BTreeMap::new(),
            other_boxes: None,
            keys: Vec::new(),
            own: Vec::new(),
            signs_in: false,
            signed_in: None,
            path: None,
            before: Vec::new(),
            added: Timestamp::now(),
        }
    }

    /// Whether an app has it.
    #[must_use]
    pub fn is_on_for(&self, app: App) -> bool {
        self.on && !self.not_in.contains(&app)
    }

    /// Whether the boxes of a project have it, when it is on.
    #[must_use]
    pub fn is_in_boxes_of(&self, project: &Path, reach: Reach) -> bool {
        self.said_for(project).unwrap_or(reach == Reach::Itself)
    }

    /// What the person said about the boxes of a project, if they did.
    #[must_use]
    pub fn said_for(&self, project: &Path) -> Option<bool> {
        self.boxes.get(project).copied().or(self.other_boxes)
    }
}

/// The file, and what is in it.
#[derive(Debug, Clone)]
pub struct Servers {
    folder: PathBuf,
}

impl Servers {
    /// The servers kept in `folder`, which is `Paths::servers()`.
    #[must_use]
    pub fn at(folder: impl Into<PathBuf>) -> Self {
        Self { folder: folder.into() }
    }

    /// Where they are kept.
    #[must_use]
    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// `servers.json`, which running gateways watch.
    #[must_use]
    pub fn file(&self) -> PathBuf {
        self.folder.join("servers.json")
    }

    /// Every server, by name.
    ///
    /// # Errors
    ///
    /// When the file cannot be read or understood. No file is no servers.
    pub fn all(&self) -> Result<Vec<Server>> {
        let mut all: Vec<Server> = files::read(&self.file())?.unwrap_or_default();
        all.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(all)
    }

    /// One server.
    ///
    /// # Errors
    ///
    /// When there is none by that name, or the file cannot be read.
    pub fn get(&self, name: &str) -> Result<Server> {
        self.all()?.into_iter().find(|server| server.name == name).ok_or_else(|| unknown(name))
    }

    /// Adds a server, or puts it in the place of the one by that name.
    ///
    /// # Errors
    ///
    /// When the file cannot be read or written.
    pub fn put(&self, server: &Server) -> Result<()> {
        self.change(|all| {
            match all.iter_mut().find(|old| old.name == server.name) {
                Some(old) => *old = server.clone(),
                None => all.push(server.clone()),
            }
            Ok(())
        })
    }

    /// Changes one server.
    ///
    /// # Errors
    ///
    /// When there is none by that name, or the file cannot be written.
    pub fn edit(&self, name: &str, with: impl FnOnce(&mut Server)) -> Result<Server> {
        self.change(|all| {
            let server =
                all.iter_mut().find(|server| server.name == name).ok_or_else(|| unknown(name))?;
            with(server);
            Ok(server.clone())
        })
    }

    /// Remembers how a server was reached that is not here any more, or never
    /// came to be, so that its name alone brings it back.
    ///
    /// # Errors
    ///
    /// When the file cannot be read or written.
    pub fn remember(&self, server: &Server) -> Result<()> {
        const MOST: usize = 50;
        let _turn = files::lock(&self.folder.join("servers.lock"))?;
        let mut all = self.remembered()?;
        all.retain(|old| old.name != server.name);
        all.push(Server { on: true, not_in: Vec::new(), before: Vec::new(), ..server.clone() });
        let more = all.len().saturating_sub(MOST);
        all.drain(..more);
        files::write(&self.folder.join("remembered.json"), &all)
    }

    /// A server that was here once, or was nearly added.
    ///
    /// # Errors
    ///
    /// When the file cannot be read or understood.
    pub fn recall(&self, name: &str) -> Result<Option<Server>> {
        Ok(self.remembered()?.into_iter().find(|server| server.name == name))
    }

    fn remembered(&self) -> Result<Vec<Server>> {
        Ok(files::read(&self.folder.join("remembered.json"))?.unwrap_or_default())
    }

    /// Takes a server out, and what rv knows about its tools. Its sign-in is
    /// the [`Vault`](crate::Vault)'s to forget.
    ///
    /// # Errors
    ///
    /// When there is none by that name, or the file cannot be written.
    pub fn remove(&self, name: &str) -> Result<Server> {
        let gone = self.change(|all| {
            let at = all.iter().position(|server| server.name == name);
            Ok(all.remove(at.ok_or_else(|| unknown(name))?))
        })?;
        crate::offer::forget(&self.folder, name)?;
        crate::activity::forget(&self.folder, name)?;
        Ok(gone)
    }

    /// Two rv commands at the same moment take turns.
    fn change<T>(&self, with: impl FnOnce(&mut Vec<Server>) -> Result<T>) -> Result<T> {
        let _turn = files::lock(&self.folder.join("servers.lock"))?;
        let mut all = self.all()?;
        let answer = with(&mut all)?;
        files::write(&self.file(), &all)?;
        Ok(answer)
    }
}

/// There is no server by that name.
#[must_use]
pub fn unknown(name: &str) -> Error {
    let name = name.replace(char::is_control, "?");
    Error::NotFound { what: format!("rv has no server called {name}."), try_this: Some("rv mcp") }
}

/// Whether a server can have this name: it becomes a part of its tools'
/// names, which apps allow few letters in, and of a file's name.
#[must_use]
pub fn is_name(name: &str) -> bool {
    (1..=40).contains(&name.len())
        && name.starts_with(|c: char| c.is_ascii_alphanumeric())
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        && !name.contains("__")
        && !name.ends_with('_')
}

/// The nearest name that [`is_name`] accepts, or `None` when nothing is left.
#[must_use]
pub fn tidy_name(name: &str) -> Option<String> {
    let mut tidy = String::new();
    for c in name.trim().chars() {
        let c = if c.is_ascii_alphanumeric() || c == '_' { c.to_ascii_lowercase() } else { '-' };
        if !(tidy.ends_with(['-', '_']) && matches!(c, '-' | '_')) {
            tidy.push(c);
        }
    }
    tidy.truncate(40);
    let tidy = tidy.trim_matches(['-', '_']).to_owned();
    is_name(&tidy).then_some(tidy)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn address(url: &str) -> How {
        How::Address { url: url.into(), headers: BTreeMap::new() }
    }

    #[test]
    fn one_server_in_two_apps_has_the_settings_of_both() {
        let notes = |of: &[(&str, &str)], folder: Option<&str>| How::Program {
            program: "notes".into(),
            arguments: vec!["serve".into()],
            variables: of.iter().map(|(name, value)| ((*name).into(), (*value).into())).collect(),
            folder: folder.map(PathBuf::from),
        };
        let bare = notes(&[], None);
        let loud = notes(&[("LOG", "debug")], None);
        assert_eq!(bare.joined(&loud), Some(loud.clone()));
        assert_eq!(loud.joined(&bare), Some(loud.clone()));
        let work = notes(&[("LOG", "debug"), ("PROFILE", "work")], None);
        assert_eq!(notes(&[("PROFILE", "work")], None).joined(&loud), Some(work.clone()));
        // Each does something else.
        assert_eq!(work.joined(&notes(&[("PROFILE", "home")], None)), None);
        assert_eq!(bare.joined(&notes(&[], Some("/tmp"))), None);
        let at = |headers: &[(&str, &str)]| How::Address {
            url: "https://mcp.example.com/mcp".into(),
            headers: headers.iter().map(|(a, b)| ((*a).into(), (*b).into())).collect(),
        };
        assert_eq!(
            address("https://mcp.example.com/mcp/").joined(&at(&[])).unwrap().url().unwrap(),
            "https://mcp.example.com/mcp/"
        );
        assert_eq!(at(&[("Team", "a")]).joined(&at(&[("Team", "b")])), None);
        assert_eq!(bare.joined(&at(&[])), None);
    }

    #[test]
    fn servers_are_kept_changed_and_removed() {
        let home = tempfile::tempdir().unwrap();
        let servers = Servers::at(home.path().join("mcp"));
        assert!(servers.all().unwrap().is_empty());
        servers.put(&Server::new("tasks", address("http://127.0.0.1:3000/mcp"))).unwrap();
        let program = How::Program {
            program: "npx".into(),
            arguments: vec!["-y".into(), "@playwright/mcp".into()],
            variables: BTreeMap::new(),
            folder: None,
        };
        servers.put(&Server::new("playwright", program.clone())).unwrap();
        let names: Vec<_> = servers.all().unwrap().into_iter().map(|s| s.name).collect();
        assert_eq!(names, ["playwright", "tasks"]);
        assert_eq!(servers.get("playwright").unwrap().how, program);

        let changed = servers.edit("tasks", |tasks| tasks.not_in.push(App::Codex)).unwrap();
        assert!(changed.is_on_for(App::Claude) && !changed.is_on_for(App::Codex));
        assert_eq!(servers.get("tasks").unwrap(), changed);
        let gone = servers.remove("tasks").unwrap();
        assert_eq!(servers.recall("tasks").unwrap(), None);
        servers.remember(&gone).unwrap();
        let back = servers.recall("tasks").unwrap().unwrap();
        assert!(back.how == gone.how && back.is_on_for(App::Codex));
        assert_eq!(servers.get("tasks").unwrap_err().exit_code(), 2);
        assert!(servers.remove("tasks").is_err() && servers.edit("tasks", |_| ()).is_err());
        use std::os::unix::fs::PermissionsExt as _;
        let mode = servers.file().metadata().unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn many_commands_at_once_lose_nothing() {
        let home = tempfile::tempdir().unwrap();
        let servers = Servers::at(home.path());
        std::thread::scope(|scope| {
            for n in 0..16 {
                let servers = &servers;
                scope.spawn(move || {
                    servers.put(&Server::new(&format!("s{n}"), address("https://a.test"))).unwrap();
                });
            }
        });
        assert_eq!(servers.all().unwrap().len(), 16);
        let left: Vec<_> = std::fs::read_dir(home.path()).unwrap().flatten().collect();
        assert_eq!(left.len(), 2, "{left:?}");
    }

    #[test]
    fn a_site_is_the_host_and_the_port() {
        for (url, host, port) in [
            ("https://mcp.linear.app/mcp", "mcp.linear.app", 443),
            ("https://MCP.Stripe.com", "mcp.stripe.com", 443),
            ("http://127.0.0.1:3000/mcp", "127.0.0.1", 3000),
            ("http://[::1]:3000/mcp", "[::1]", 3000),
            ("https://a.test:8443?x=:1", "a.test", 8443),
        ] {
            let site = address(url).site().unwrap();
            assert_eq!((site.host.as_str(), site.port), (host, port), "{url}");
        }
        for wrong in ["mcp.linear.app", "https://me@evil.test/", "https://", "https://a:b/"] {
            assert!(address(wrong).site().is_none(), "{wrong}");
        }
        assert!(is_here("http://localhost:3000") && is_here("http://[::1]/"));
        assert!(!is_here("http://localhost.evil.test") && !is_here("http://127.0.0.1@evil.test"));
    }

    #[test]
    fn names_are_made_to_fit() {
        for (name, tidy) in [
            ("linear", Some("linear")),
            ("Hugging Face", Some("hugging-face")),
            ("MCP_DOCKER", Some("mcp_docker")),
            ("com.acme/thing__x", Some("com-acme-thing_x")),
            ("..", None),
            ("../../etc", Some("etc")),
        ] {
            assert_eq!(tidy_name(name).as_deref(), tidy, "{name}");
        }
        assert!(!is_name("a__b") && !is_name("") && !is_name("a/b") && !is_name("-x"));
    }
}
