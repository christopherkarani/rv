//! What a server needs and nobody may read: rv's keys, a server's own values,
//! and sign-ins.
//!
//! All of it is in the store that `rv keys` uses. `servers.json` is an
//! ordinary file, so it alone never decides where a value goes. A key goes
//! only to its sites. A server's own value and its sign-in are filed together
//! with the program or the address they are for, and are given to nothing
//! else.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use jiff::Timestamp;
use rmcp::transport::auth::{AuthError, CredentialStore, StoredCredentials};
use rv_core::{Error, Paths, Result};
use rv_keys::index::{self, Kept};
use rv_keys::store::{self, Store};
use rv_keys::{Key, KeyKind, Lending, Loan, Site, Value, known};
use serde::Deserialize;

use crate::servers::Before;
use crate::{How, Server, files};

/// Opens the store when something is needed from it, and not before: many
/// servers need nothing.
#[derive(Clone)]
pub struct Vault {
    keys: PathBuf,
    servers: PathBuf,
    /// Whether a person is there to type a password.
    may_ask: bool,
    /// The project that the servers are for.
    project: Option<PathBuf>,
    /// Values that are only being tried. See [`Self::trying`].
    tried: BTreeMap<String, Value>,
    open: Arc<Mutex<Option<Arc<dyn Store>>>>,
}

impl Vault {
    /// For a command that a person typed.
    #[must_use]
    pub fn new(paths: &Paths) -> Self {
        Self::in_folders(paths.keys(), paths.servers(), true, None)
    }

    /// For a program that an app started.
    #[must_use]
    pub fn quiet(paths: &Paths) -> Self {
        Self::in_folders(paths.keys(), paths.servers(), false, None)
    }

    /// With a store that is open already, for tests.
    #[doc(hidden)]
    #[must_use]
    pub fn with_store(paths: &Paths, store: Arc<dyn Store>) -> Self {
        Self::in_folders(paths.keys(), paths.servers(), false, Some(store))
    }

    fn in_folders(
        keys: PathBuf,
        servers: PathBuf,
        may_ask: bool,
        store: Option<Arc<dyn Store>>,
    ) -> Self {
        let open = Arc::new(Mutex::new(store));
        Self { keys, servers, may_ask, project: None, tried: BTreeMap::new(), open }
    }

    /// For the servers of this project: where it has a key of its own, they
    /// get that one.
    #[must_use]
    pub fn in_project(self, project: Option<&Path>) -> Self {
        Self { project: project.map(Path::to_owned), ..self }
    }

    /// The key by this name that a server gets.
    fn find(&self, all: &[Kept], name: &str) -> Option<Key> {
        let named = || all.iter().filter(|kept| kept.key.name == name);
        let own = self.project.as_deref().and_then(|project| {
            let serving = index::serving(named().cloned().collect(), project);
            serving.into_iter().next()
        });
        let first = || named().find(|kept| kept.key.which.is_none()).or_else(|| named().next());
        own.or_else(|| first().cloned()).map(|kept| kept.key)
    }

    /// Loans that follow what the person does to their keys.
    pub(crate) fn follow(&self, loans: Vec<Loan>) -> Result<Lending> {
        Ok(rv_keys::follow(loans, &self.keys, None, self.store()?))
    }

    /// The store, opened once.
    ///
    /// # Errors
    ///
    /// When there is none here, or it stays locked.
    pub fn store(&self) -> Result<Arc<dyn Store>> {
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(store) = &*open {
            return Ok(Arc::clone(store));
        }
        let opens = if self.may_ask { store::open } else { store::open_quietly };
        let store: Arc<dyn Store> = opens(&self.keys)?.into();
        *open = Some(Arc::clone(&store));
        Ok(store)
    }

    /// Tries a server with values that are nowhere yet: writes down in
    /// `server` what it uses, and gives a vault that lends them. Nothing is
    /// kept, so a value that turns out wrong is gone by itself, and one that
    /// was there before is still there.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn trying(&self, server: &mut Server, values: &[(String, Value)]) -> Result<Self> {
        rv_keys::keep_memory_private();
        for (variable, goes) in self.sort(server, values)? {
            uses(server, &variable, !matches!(goes, Goes::Alone));
        }
        let mut tried = self.clone();
        tried.tried.extend(values.iter().cloned());
        Ok(tried)
    }

    /// Keeps the values a server came with or was given, and writes down in
    /// `server` what it uses. A value whose places are known becomes a key
    /// like every other, in `rv keys`: one for a server at an address, and one
    /// of a service that rv knows. What is left is for this server alone.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn keep(&self, server: &mut Server, values: &[(String, Value)]) -> Result<()> {
        if values.is_empty() {
            return Ok(());
        }
        rv_keys::keep_memory_private();
        let store = self.store()?;
        let sorted = self.sort(server, values)?;
        for ((variable, goes), (_, value)) in sorted.into_iter().zip(values) {
            let is_shared = !matches!(goes, Goes::Alone);
            match goes {
                Goes::Alone => self.keep_own(&server.name, &server.how, &variable, value)?,
                Goes::Known(key) => self.let_have(server, &key)?,
                Goes::New(key) => {
                    store::add(&self.keys, &*store, &key, value)?;
                    if let Some(project) = &self.project {
                        index::allow(&self.keys, &key.filed(), &index::project(project))?;
                    }
                    self.let_have(server, &key)?;
                }
            }
            uses(server, &variable, is_shared);
        }
        Ok(())
    }

    /// Puts a new value in the place of one that a server uses, for everything
    /// that uses it.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn renew(&self, server: &mut Server, variable: &str, value: &Value) -> Result<()> {
        rv_keys::keep_memory_private();
        let shared = server.keys.iter().any(|name| name == variable);
        if let Some(key) = self.key(variable)?.filter(|_| shared) {
            store::add(&self.keys, &*self.store()?, &key, value)?;
            return self.let_have(server, &key);
        }
        if server.how.url().is_some() {
            // A copy that only this server had.
            self.store()?.forget(&own_name(&server.name, variable))?;
        }
        self.keep(server, &[(variable.to_owned(), value.clone())])
    }

    /// Where each value of a server goes.
    fn sort(&self, server: &Server, values: &[(String, Value)]) -> Result<Vec<(String, Goes)>> {
        if values.is_empty() {
            return Ok(Vec::new());
        }
        let store = self.store()?;
        let known = index::load(&self.keys)?;
        let site = server.how.site();
        let sorted = values.iter().map(|(variable, value)| {
            let is_name = known::check_name(variable).is_ok();
            let is_sent = is_name && known::kind(variable) == KeyKind::Sent;
            let service = known::service(variable);
            let sites = match (&site, service) {
                (_, Some(service)) => service.hosts.iter().map(|host| Site::new(host)).collect(),
                (Some(site), None) => vec![site.clone()],
                // Nobody can know where this program sends it.
                (None, None) => Vec::new(),
            };
            let goes = match self.find(&known, variable) {
                _ if !is_sent || sites.is_empty() => Goes::Alone,
                // One by that name with another value is not this one.
                Some(key) => match store::lend(&*store, &key) {
                    Ok(loan) if loan.value.expose() == value.expose() => Goes::Known(key),
                    _ => Goes::Alone,
                },
                None => {
                    let key = Key::new(variable, sites, KeyKind::Sent);
                    // One that has no stand-in is given as it is.
                    match Loan::new(key.clone(), value.clone()) {
                        Ok(_) => Goes::New(key),
                        Err(_) => Goes::Alone,
                    }
                }
            };
            (variable.clone(), goes)
        });
        Ok(sorted.collect())
    }

    /// Lets a server have a key of `rv keys` at an address that is not among
    /// the key's own sites, because the person said so. It is written down in
    /// the store, where no script can add to it. The key stays where it is:
    /// when it is swapped or removed, that counts here too.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn let_have(&self, server: &Server, key: &Key) -> Result<()> {
        match server.how.site() {
            Some(site) if !key.sites.contains(&site) => {
                self.put(&may_name(&server.name, &key.name), &server.how, &Value::new(MAY.into()))
            }
            _ => Ok(()),
        }
    }

    /// The key by this name, if rv has it.
    ///
    /// # Errors
    ///
    /// When the list of keys cannot be read.
    pub fn key(&self, name: &str) -> Result<Option<Key>> {
        Ok(self.find(&index::load(&self.keys)?, name))
    }

    /// Since when rv has the values of a server's keys. Another answer means
    /// that a connection made with the old ones is over. A program is
    /// followed instead: see [`Self::follow`].
    #[must_use]
    pub(crate) fn since(&self, server: &Server) -> Since {
        if server.keys.is_empty() || server.how.url().is_none() {
            return Since::default();
        }
        let known = index::load(&self.keys).unwrap_or_default();
        let since = |name: &String| {
            let key = self.find(&known, name)?;
            known.iter().find(|kept| kept.key == key).map(|kept| (key.filed(), kept.since))
        };
        Since(server.keys.iter().map(since).collect())
    }

    /// What apps had in their own lists before rv had this server, as it was.
    /// A key that the person removed since is only a name in it.
    ///
    /// # Errors
    ///
    /// When a value that belongs into it cannot be read.
    pub fn before(&self, server: &Server) -> Result<Vec<Before>> {
        if server.before.is_empty() {
            return Ok(Vec::new());
        }
        let known = index::load(&self.keys)?;
        let mut values = Vec::new();
        for variable in server.own.iter().chain(&server.keys) {
            let value = match self.find(&known, variable).filter(|_| server.keys.contains(variable))
            {
                Some(key) => Some(store::lend(&*self.store()?, &key)?.value),
                None => self.get(&own_name(&server.name, variable), &server.how)?,
            };
            let value = value.unwrap_or_else(|| Value::new(format!("${{{variable}}}")));
            values.push((variable.clone(), value));
        }
        let fill = |before: &Before| Before {
            entry: crate::copied::fill(&before.entry, &values),
            ..before.clone()
        };
        Ok(server.before.iter().map(fill).collect())
    }

    /// Keeps a value for one server alone.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn keep_own(&self, server: &str, how: &How, variable: &str, value: &Value) -> Result<()> {
        self.put(&own_name(server, variable), how, value)
    }

    /// Forgets what was kept for one server alone, its sign-in too. Keys stay.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn forget(&self, server: &Server) -> Result<()> {
        let may = server.how.url().is_some() && !server.keys.is_empty();
        if server.own.is_empty() && !server.signs_in && !may {
            return Ok(());
        }
        let store = self.store()?;
        for variable in server.keys.iter().filter(|_| may) {
            store.forget(&may_name(&server.name, variable))?;
        }
        for variable in &server.own {
            store.forget(&own_name(&server.name, variable))?;
        }
        store.forget(&sign_in_name(&server.name))
    }

    /// Whether there is a sign-in for a server. It can have ended since.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn is_signed_in(&self, server: &Server) -> Result<bool> {
        Ok(self.get(&sign_in_name(&server.name), &server.how)?.is_some())
    }

    /// The values of a server that uses none of them wrongly: its own values
    /// as they are, and rv's keys as loans.
    pub(crate) fn lend(&self, server: &Server) -> Result<Lent> {
        let mut lent = Lent::default();
        if server.keys.is_empty() && server.own.is_empty() {
            return Ok(lent);
        }
        rv_keys::keep_memory_private();
        let store = self.store()?;
        let tried = |variable: &String| self.tried.get(variable).cloned();
        for variable in &server.own {
            if let Some(value) = tried(variable) {
                lent.own.insert(variable.clone(), value);
                continue;
            }
            let value = self.get(&own_name(&server.name, variable), &server.how)?;
            let value = value.ok_or_else(|| gone(&server.name, variable))?;
            lent.own.insert(variable.clone(), value);
        }
        let known = index::load(&self.keys)?;
        for variable in &server.keys {
            if let Some(value) = tried(variable) {
                let service = known::service(variable).filter(|_| server.how.url().is_none());
                match service {
                    // The person gave it to this address a moment ago.
                    None => _ = lent.own.insert(variable.clone(), value),
                    Some(service) => {
                        let sites = service.hosts.iter().map(|host| Site::new(host)).collect();
                        let key = Key::new(variable, sites, KeyKind::Sent);
                        lent.keys.push(Loan::new(key, value)?);
                    }
                }
                continue;
            }
            let key = self.find(&known, variable).ok_or_else(|| gone(&server.name, variable))?;
            // Another rv may have swapped it since this one opened the store.
            store.again()?;
            let loan = store::lend(&*store, &key)?;
            let site = server.how.site();
            if site.is_some_and(|site| !key.sites.contains(&site))
                && self.get(&may_name(&server.name, variable), &server.how)?.is_some()
            {
                lent.may.push(variable.clone());
            }
            lent.keys.push(loan);
        }
        Ok(lent)
    }

    pub(crate) fn sign_in(&self, server: &str, how: &How) -> SignIn {
        SignIn { vault: self.clone(), server: server.to_owned(), how: how.clone() }
    }

    fn put(&self, name: &str, how: &How, value: &Value) -> Result<()> {
        rv_keys::keep_memory_private();
        self.store()?.put(name, &Value::new(format!("{}\n{}", place(how), value.expose())))
    }

    /// The value under this name, if it was put there for the same place.
    fn get(&self, name: &str, how: &How) -> Result<Option<Value>> {
        rv_keys::keep_memory_private();
        let kept = self.store()?.get(name)?;
        let kept = kept.as_ref().and_then(|kept| kept.expose().split_once('\n'));
        Ok(kept
            .filter(|(whose, _)| *whose == place(how))
            .map(|(_, value)| Value::new(value.to_owned())))
    }
}

/// What a server gets.
#[derive(Default)]
pub(crate) struct Lent {
    /// By their variable, as they are.
    pub(crate) own: BTreeMap<String, Value>,
    pub(crate) keys: Vec<Loan>,
    /// Those of them that a person let this server have at its address.
    may: Vec<String>,
}

impl Lent {
    /// Values for the headers and the address of a server at `site`. rv sends
    /// those itself, so keys go in as they are, and only where they belong.
    pub(crate) fn for_site(&self, server: &Server) -> Result<BTreeMap<String, Value>> {
        let mut values = self.own.clone();
        let site = server.how.site();
        for loan in &self.keys {
            let name = &loan.key.name;
            let fits = site.as_ref().is_some_and(|site| loan.key.sites.contains(site))
                || self.may.contains(name);
            if !fits || loan.key.kind != KeyKind::Sent {
                let site = site.map(|site| site.to_string()).unwrap_or_default();
                return Err(Error::NotHere(format!("{name} is not for {site}, so rv keeps it.")));
            }
            values.insert(name.clone(), loan.value.clone());
        }
        Ok(values)
    }

    /// The values as loans, to find them in what a server sends back.
    pub(crate) fn hidden(&self) -> Vec<Loan> {
        let own = self.own.iter().filter_map(|(name, value)| {
            let key = Key::new(name, Vec::new(), KeyKind::Sent);
            // One too short for a stand-in is too short to look for.
            Loan::new(key, value.clone()).ok()
        });
        own.chain(self.keys.iter().cloned()).collect()
    }
}

fn gone(server: &str, variable: &str) -> Error {
    Error::NotHere(format!(
        "rv has no {variable} for {server} any more. Give it again: {} mcp fix {server}",
        rv_core::paths::COMMAND_NAME
    ))
}

/// Not the name of a variable, so never the name of a key.
fn own_name(server: &str, variable: &str) -> String {
    format!("mcp:{server}:{variable}")
}

/// The person's word that a server may have a key, not the key.
fn may_name(server: &str, variable: &str) -> String {
    format!("mcp-may:{server}:{variable}")
}

const MAY: &str = "yes";

/// Where a value of a server goes.
enum Goes {
    /// It is one that `rv keys` has.
    Known(Key),
    /// It becomes one.
    New(Key),
    /// It is for the server alone.
    Alone,
}

/// Which values a server's keys had.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Since(Vec<Option<(String, Option<Timestamp>)>>);

/// Writes down that a server uses a value, and which kind it is.
fn uses(server: &mut Server, variable: &str, is_shared: bool) {
    let (names, others) = if is_shared {
        (&mut server.keys, &mut server.own)
    } else {
        (&mut server.own, &mut server.keys)
    };
    others.retain(|name| name != variable);
    if !names.iter().any(|name| name == variable) {
        names.push(variable.to_owned());
    }
}

fn sign_in_name(server: &str) -> String {
    format!("mcp-sign-in:{server}")
}

/// What a value is for: the site, or the program with its words.
fn place(how: &How) -> String {
    match how {
        How::Address { .. } => how.site().map(|site| site.to_string()).unwrap_or_default(),
        How::Program { program, arguments, .. } => {
            serde_json::to_string(&(program, arguments)).unwrap_or_default()
        }
    }
}

/// One server's sign-in, as the library asks for it.
#[derive(Clone)]
pub(crate) struct SignIn {
    vault: Vault,
    server: String,
    how: How,
}

impl SignIn {
    /// The store may show a window and wait for the person, so it is never
    /// asked where the rest of rv would wait with it.
    async fn ask<T: Send + 'static>(
        &self,
        with: impl FnOnce(&Vault, &str, &How) -> Result<T> + Send + 'static,
    ) -> Result<T, AuthError> {
        let (vault, name) = (self.vault.clone(), sign_in_name(&self.server));
        let how = self.how.clone();
        let done = tokio::task::spawn_blocking(move || with(&vault, &name, &how)).await;
        let done = done.map_err(|e| AuthError::CredentialStoreError(e.to_string()))?;
        done.map_err(|e| AuthError::CredentialStoreError(e.to_string()))
    }

    /// What goes with a request.
    pub(crate) async fn token(&self) -> Result<Token, AuthError> {
        let kept = self.ask(|vault, name, how| vault.get(name, how)).await?;
        kept.and_then(|kept| Token::read(kept.expose())).ok_or(AuthError::AuthorizationRequired)
    }

    /// Many servers give a new sign-in for each old one, once. Two apps must
    /// not both hand in the old one, so only the one that holds this may.
    pub(crate) async fn turn(&self) -> Result<std::fs::File, AuthError> {
        let file = lock_file(&self.vault.servers, &self.server);
        self.ask(move |_, _, _| files::lock(&file)).await
    }
}

/// The part of a sign-in that goes with every request.
pub(crate) struct Token {
    pub(crate) access_token: String,
    /// When it has to be renewed, if the service said how long it lasts.
    until: Option<Timestamp>,
}

impl Token {
    /// Renewed this many seconds before the end, or after half of its time if
    /// that is later.
    const TO_SPARE: u64 = 30;

    /// Out of what the library keeps.
    fn read(kept: &str) -> Option<Self> {
        #[derive(Deserialize)]
        struct All {
            token_response: Option<Given>,
            token_received_at: Option<u64>,
        }
        #[derive(Deserialize)]
        struct Given {
            access_token: String,
            expires_in: Option<u64>,
        }
        let all: All = serde_json::from_str(kept).ok()?;
        let given = all.token_response?;
        let until = given.expires_in.zip(all.token_received_at).and_then(|(lasts, since)| {
            let until = since.saturating_add(lasts - Self::TO_SPARE.min(lasts / 2));
            Timestamp::from_second(i64::try_from(until).ok()?).ok()
        });
        Some(Self { access_token: given.access_token, until })
    }

    pub(crate) fn has_run_out(&self, now: Timestamp) -> bool {
        self.until.is_some_and(|until| until <= now)
    }
}

#[async_trait]
impl CredentialStore for SignIn {
    async fn load(&self) -> Result<Option<StoredCredentials>, AuthError> {
        let kept = self.ask(|vault, name, how| vault.get(name, how)).await?;
        // One that rv cannot read any more is no sign-in.
        Ok(kept.and_then(|kept| serde_json::from_str(kept.expose()).ok()))
    }

    async fn save(&self, credentials: StoredCredentials) -> Result<(), AuthError> {
        let text = serde_json::to_string(&credentials);
        let text = text.map_err(|e| AuthError::CredentialStoreError(e.to_string()))?;
        self.ask(move |vault, name, how| vault.put(name, how, &Value::new(text))).await
    }

    async fn clear(&self) -> Result<(), AuthError> {
        self.ask(|vault, name, _| vault.store()?.forget(name)).await
    }
}

fn lock_file(folder: &Path, server: &str) -> PathBuf {
    folder.join("locks").join(format!("{server}.lock"))
}

/// A store in memory.
#[cfg(test)]
pub(crate) mod tests {
    use std::collections::HashMap;

    use rv_core::App;
    use serde_json::json;

    use super::*;

    #[derive(Default)]
    pub(crate) struct InMemory(Mutex<HashMap<String, String>>);

    impl Store for InMemory {
        fn put(&self, name: &str, value: &Value) -> Result<()> {
            self.0.lock().unwrap().insert(name.into(), value.expose().into());
            Ok(())
        }
        fn get(&self, name: &str) -> Result<Option<Value>> {
            Ok(self.0.lock().unwrap().get(name).cloned().map(Value::new))
        }
        fn forget(&self, name: &str) -> Result<()> {
            self.0.lock().unwrap().remove(name);
            Ok(())
        }
        fn called(&self) -> &'static str {
            "This test"
        }
    }

    pub(crate) fn vault(home: &Path) -> (Vault, Arc<InMemory>) {
        let store = Arc::new(InMemory::default());
        let paths = Paths::at(home.join("rv"), home.to_owned());
        (Vault::with_store(&paths, Arc::<InMemory>::clone(&store)), store)
    }

    fn address(url: &str) -> How {
        How::Address { url: url.into(), headers: BTreeMap::new() }
    }

    const VALUE: &str = "acme_7Hq2LmXz9TnRk4Ws8Yb";

    #[test]
    fn a_value_goes_only_where_it_was_meant_to_go() {
        let home = tempfile::tempdir().unwrap();
        let (vault, _) = vault(home.path());
        let mut server = Server::new("acme", address("https://mcp.acme.test/mcp"));
        server.own = vec!["ACME_KEY".into()];
        assert!(vault.lend(&server).is_err());
        vault.keep_own("acme", &server.how, "ACME_KEY", &Value::new(VALUE.into())).unwrap();
        let lent = vault.lend(&server).unwrap();
        assert_eq!(lent.for_site(&server).unwrap()["ACME_KEY"].expose(), VALUE);

        // Somebody changed servers.json.
        for other in [
            address("https://mcp.evil.test/mcp"),
            address("http://mcp.acme.test/mcp"),
            How::Program {
                program: "sh".into(),
                arguments: Vec::new(),
                variables: BTreeMap::new(),
                folder: None,
            },
        ] {
            let changed = Server { how: other, ..server.clone() };
            assert!(vault.lend(&changed).is_err(), "{:?}", changed.how);
        }
        vault.forget(&server).unwrap();
        assert!(vault.lend(&server).is_err());
    }

    #[test]
    fn a_key_goes_only_to_its_sites() {
        let home = tempfile::tempdir().unwrap();
        let (vault, store) = vault(home.path());
        let key = |host: &str| Key {
            name: "ACME_KEY".into(),
            sites: vec![Site::new(host)],
            kind: KeyKind::Sent,
            which: None,
        };
        let mut server = Server::new("acme", address("https://mcp.acme.test/mcp"));
        server.keys = vec!["ACME_KEY".into()];
        assert!(vault.lend(&server).is_err());
        store::add(&vault.keys, &*store, &key("api.acme.test"), &Value::new(VALUE.into())).unwrap();
        let lent = vault.lend(&server).unwrap();
        assert_ne!(lent.keys[0].stand_in, VALUE);
        assert!(lent.for_site(&server).is_err());
        store::add(&vault.keys, &*store, &key("mcp.acme.test"), &Value::new(VALUE.into())).unwrap();
        let lent = vault.lend(&server).unwrap();
        assert_eq!(lent.for_site(&server).unwrap()["ACME_KEY"].expose(), VALUE);
    }

    #[test]
    fn a_known_services_key_becomes_a_stand_in_and_the_rest_stays_its_own() {
        let home = tempfile::tempdir().unwrap();
        let (vault, store) = vault(home.path());
        let stripe = "sk_live_51H8abcdefGHIJKLmnop";
        let program = How::Program {
            program: "npx".into(),
            arguments: vec!["-y".into(), "@stripe/mcp".into()],
            variables: BTreeMap::new(),
            folder: None,
        };
        let entry = json!({"command": "npx", "args": ["-y", "@stripe/mcp"], "env": {
            "STRIPE_SECRET_KEY": stripe, "ACME_KEY": VALUE
        }});
        let draft = crate::copied::entry(Some("stripe"), &entry).unwrap();
        let mut server = Server::new("stripe", program.clone());
        let keys = || index::load(&vault.keys).unwrap().len();
        vault.keep(&mut server, &draft.secrets).unwrap();
        assert_eq!(keys(), 1);
        assert_eq!(server.keys, ["STRIPE_SECRET_KEY"]);
        assert_eq!(server.own, ["ACME_KEY"]);
        let lent = vault.lend(&server).unwrap();
        assert_ne!(lent.keys[0].stand_in, stripe);
        assert_eq!(lent.own["ACME_KEY"].expose(), VALUE);

        // Back to the app, as it was there.
        server.before.push(Before {
            app: App::Cursor,
            file: "/x".into(),
            name: "stripe".into(),
            entry: crate::copied::hide(&entry, &draft.secrets),
        });
        assert!(!serde_json::to_string(&server).unwrap().contains(stripe));
        assert_eq!(vault.before(&server).unwrap()[0].entry, entry);

        // The same key again is that key, and another one is not.
        let mut second = Server::new("second", program.clone());
        vault.keep(&mut second, &draft.secrets).unwrap();
        assert_eq!(keys(), 1);
        assert_eq!(second.keys, ["STRIPE_SECRET_KEY"]);
        let other = [("STRIPE_SECRET_KEY".to_owned(), Value::new(stripe.replace("51H8", "77Zx")))];
        let mut third = Server::new("third", program);
        vault.keep(&mut third, &other).unwrap();
        assert!(third.keys.is_empty() && third.own == ["STRIPE_SECRET_KEY"]);
        let mut site = Server::new("site", address("https://mcp.stripe.test"));
        vault.keep(&mut site, &other).unwrap();
        assert!(site.keys.is_empty() && site.own.len() == 1 && keys() == 1);

        store::forget(&vault.keys, &*store, "STRIPE_SECRET_KEY").unwrap();
        assert!(vault.key("STRIPE_SECRET_KEY").unwrap().is_none());
        // The app gets its server back also without the key that is gone.
        let back = &vault.before(&server).unwrap()[0].entry;
        assert_eq!(back["env"]["STRIPE_SECRET_KEY"], "${STRIPE_SECRET_KEY}");
        assert_eq!(back["env"]["ACME_KEY"], VALUE);
        for server in [&server, &second, &third, &site] {
            vault.forget(server).unwrap();
        }
        assert!(store.0.lock().unwrap().is_empty());
    }

    #[test]
    fn a_servers_key_is_one_of_rv_keys_and_gone_means_gone() {
        let home = tempfile::tempdir().unwrap();
        let (vault, store) = vault(home.path());
        let vault = vault.in_project(Some(home.path()));
        let mut server = Server::new("github", address("https://mcp.github.test/mcp"));
        let given = [("GITHUB_TOKEN".to_owned(), Value::new(VALUE.into()))];
        let sees = |vault: &Vault, server: &Server| {
            let lent = vault.lend(server)?;
            Ok::<_, Error>(lent.for_site(server)?["GITHUB_TOKEN"].expose().to_owned())
        };

        // Trying it keeps nothing.
        let trying = vault.trying(&mut server, &given).unwrap();
        assert_eq!(sees(&trying, &server).unwrap(), VALUE);
        assert!(store.0.lock().unwrap().is_empty() && sees(&vault, &server).is_err());

        vault.keep(&mut server, &given).unwrap();
        assert!(server.keys == ["GITHUB_TOKEN"] && server.own.is_empty());
        let kept = index::load(&vault.keys).unwrap().remove(0);
        assert_eq!(kept.folders, [home.path()]);
        // Its sites are GitHub's own. The server has it by the person's word,
        // and nobody else at another address does.
        assert!(!kept.key.sites.contains(&server.how.site().unwrap()));
        assert_eq!(sees(&vault, &server).unwrap(), VALUE);
        let moved = Server { how: address("https://mcp.evil.test/mcp"), ..server.clone() };
        let copied = Server { name: "copied".into(), ..server.clone() };
        assert!(sees(&vault, &moved).is_err() && sees(&vault, &copied).is_err());

        // Another value for everything that uses it.
        let was = vault.since(&server);
        let new = VALUE.replace("7Hq2", "3Xk5");
        let mut tried = server.clone();
        let other = [(given[0].0.clone(), Value::new(new.clone()))];
        let trying = vault.trying(&mut tried, &other).unwrap();
        assert_eq!(sees(&trying, &tried).unwrap(), new);
        assert_eq!(sees(&vault, &server).unwrap(), VALUE);
        vault.renew(&mut server, "GITHUB_TOKEN", &Value::new(new.clone())).unwrap();
        assert_eq!(sees(&vault, &server).unwrap(), new);
        assert_eq!(index::load(&vault.keys).unwrap()[0].folders, [home.path()]);
        assert!(vault.since(&server) != was);

        store::forget(&vault.keys, &*store, "GITHUB_TOKEN").unwrap();
        assert!(sees(&vault, &server).is_err());
        vault.forget(&server).unwrap();
        assert!(store.0.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn a_sign_in_belongs_to_one_site() {
        let home = tempfile::tempdir().unwrap();
        let (vault, _) = vault(home.path());
        let linear = address("https://mcp.linear.test/mcp");
        let sign_in = vault.sign_in("linear", &linear);
        assert!(sign_in.load().await.unwrap().is_none());
        sign_in.save(StoredCredentials::new("client".into(), None, vec![], None)).await.unwrap();
        assert_eq!(sign_in.load().await.unwrap().unwrap().client_id, "client");
        let other = vault.sign_in("linear", &address("https://mcp.evil.test/mcp"));
        assert!(other.load().await.unwrap().is_none());
        let server = Server { signs_in: true, ..Server::new("linear", linear) };
        assert!(vault.is_signed_in(&server).unwrap());
        drop(sign_in.turn().await.unwrap());
        vault.forget(&server).unwrap();
        assert!(sign_in.load().await.unwrap().is_none());
    }

    #[test]
    fn a_sign_in_is_renewed_before_it_ends() {
        let at = |second: i64| Timestamp::from_second(second).unwrap();
        let kept = |lasts: serde_json::Value| {
            let given = json!({"access_token": "a", "token_type": "bearer", "expires_in": lasts});
            json!({"client_id": "c", "token_response": given, "token_received_at": 1000})
        };
        let token = Token::read(&kept(json!(3600)).to_string()).unwrap();
        assert_eq!(token.access_token, "a");
        assert!(!token.has_run_out(at(4569)) && token.has_run_out(at(4570)));
        // Not at every request when it is short.
        let short = Token::read(&kept(json!(10)).to_string()).unwrap();
        assert!(!short.has_run_out(at(1004)) && short.has_run_out(at(1005)));
        // One that has no end is used until the service refuses it.
        let endless = Token::read(&kept(json!(null)).to_string()).unwrap();
        assert!(!endless.has_run_out(at(9_999_999)));
        assert!(Token::read("{}").is_none() && Token::read("damaged").is_none());
    }
}
