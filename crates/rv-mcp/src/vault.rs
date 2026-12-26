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
use rmcp::transport::auth::{
    AuthError, CredentialRefreshGuard, CredentialStore, StoredCredentials,
};
use rv_core::{Error, Paths, Result};
use rv_keys::index::{self, Kept};
use rv_keys::store::{self, Store};
use rv_keys::{Key, KeyKind, Lending, Loan, Site, Value, known};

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
        Self { keys, servers, may_ask, project: None, open: Arc::new(Mutex::new(store)) }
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

    /// Keeps the values a server came with or was given, and writes down in
    /// `server` what it uses. A program gets a key of a service that rv knows
    /// as a stand-in, so that one goes to `rv keys`, and is among those that
    /// come back. Everything else is for this server alone.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn keep(&self, server: &mut Server, values: &[(String, Value)]) -> Result<Vec<Key>> {
        let mut new = Vec::new();
        if values.is_empty() {
            return Ok(new);
        }
        rv_keys::keep_memory_private();
        let store = self.store()?;
        let known = index::load(&self.keys)?;
        let is_program = server.how.url().is_none();
        for (variable, value) in values {
            let service = known::service(variable).filter(|_| {
                is_program
                    && known::check_name(variable).is_ok()
                    && known::kind(variable) == KeyKind::Sent
            });
            let there = self
                .find(&known, variable)
                .or_else(|| new.iter().find(|key: &&Key| key.name == *variable).cloned());
            let is_kept = match (service, &there) {
                // One by that name with another value is not this one.
                (Some(_), Some(key)) => store::lend(&*store, key)
                    .is_ok_and(|loan| loan.value.expose() == value.expose()),
                (Some(service), None) => {
                    let sites = service.hosts.iter().map(|host| Site::new(host)).collect();
                    let key = Key::new(variable, sites, KeyKind::Sent);
                    // One that has no stand-in is given as it is.
                    let is_kept = store::add(&self.keys, &*store, &key, value).is_ok();
                    if is_kept {
                        new.push(key);
                    }
                    is_kept
                }
                (None, _) => false,
            };
            let names = if is_kept { &mut server.keys } else { &mut server.own };
            if !names.contains(variable) {
                names.push(variable.clone());
            }
            if !is_kept {
                self.keep_own(&server.name, &server.how, variable, value)?;
            }
        }
        Ok(new)
    }

    /// Takes keys out of `rv keys` again that a server brought and that
    /// nothing uses, because it was not added after all.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn take_back(&self, keys: &[Key]) -> Result<()> {
        for key in keys {
            store::forget(&self.keys, &*self.store()?, &key.filed())?;
        }
        Ok(())
    }

    /// The key by this name, if rv has it.
    ///
    /// # Errors
    ///
    /// When the list of keys cannot be read.
    pub fn key(&self, name: &str) -> Result<Option<Key>> {
        Ok(self.find(&index::load(&self.keys)?, name))
    }

    /// Its value, for a server that the person gives it to.
    ///
    /// # Errors
    ///
    /// When the store refuses.
    pub fn value(&self, key: &Key) -> Result<Value> {
        Ok(store::lend(&*self.store()?, key)?.value)
    }

    /// What apps had in their own lists before rv had this server, as it was.
    ///
    /// # Errors
    ///
    /// When a value that belongs into it cannot be read.
    pub fn before(&self, server: &Server) -> Result<Vec<Before>> {
        if server.before.is_empty() {
            return Ok(Vec::new());
        }
        let lent = self.lend(server)?;
        let own = lent.own.into_iter();
        let keys = lent.keys.into_iter().map(|loan| (loan.key.name, loan.value));
        let values: Vec<_> = own.chain(keys).collect();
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
        if server.own.is_empty() && !server.signs_in {
            return Ok(());
        }
        let store = self.store()?;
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
        for variable in &server.own {
            let value = self.get(&own_name(&server.name, variable), &server.how)?;
            let value = value.ok_or_else(|| gone(&server.name, variable))?;
            lent.own.insert(variable.clone(), value);
        }
        let known = index::load(&self.keys)?;
        for variable in &server.keys {
            let key = self.find(&known, variable).ok_or_else(|| gone(&server.name, variable))?;
            lent.keys.push(store::lend(&*store, &key)?);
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
}

impl Lent {
    /// Values for the headers and the address of a server at `site`. rv sends
    /// those itself, so keys go in as they are, and only where they belong.
    pub(crate) fn for_site(&self, server: &Server) -> Result<BTreeMap<String, Value>> {
        let mut values = self.own.clone();
        let site = server.how.site();
        for loan in &self.keys {
            let name = &loan.key.name;
            let fits = site.as_ref().is_some_and(|site| loan.key.sites.contains(site));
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

    /// Many servers give a new sign-in for each old one, once. Two apps must
    /// not both hand in the old one.
    async fn acquire_refresh_guard(&self) -> Result<Option<CredentialRefreshGuard>, AuthError> {
        let file = lock_file(&self.vault.servers, &self.server);
        let lock = self.ask(move |_, _, _| files::lock(&file)).await?;
        Ok(Some(CredentialRefreshGuard::new(lock)))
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
        let new = vault.keep(&mut server, &draft.secrets).unwrap();
        assert_eq!((new.len(), new[0].name.as_str()), (1, "STRIPE_SECRET_KEY"));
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
        assert!(vault.keep(&mut second, &draft.secrets).unwrap().is_empty());
        assert_eq!(second.keys, ["STRIPE_SECRET_KEY"]);
        let other = [("STRIPE_SECRET_KEY".to_owned(), Value::new(stripe.replace("51H8", "77Zx")))];
        let mut third = Server::new("third", program);
        assert!(vault.keep(&mut third, &other).unwrap().is_empty());
        assert!(third.keys.is_empty() && third.own == ["STRIPE_SECRET_KEY"]);
        // An address says where a value goes, so it goes only there.
        let mut site = Server::new("site", address("https://mcp.stripe.test"));
        assert!(vault.keep(&mut site, &other).unwrap().is_empty() && site.own.len() == 1);

        vault.take_back(&new).unwrap();
        assert!(vault.key("STRIPE_SECRET_KEY").unwrap().is_none());
        for server in [&server, &second, &third, &site] {
            vault.forget(server).unwrap();
        }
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
        assert!(sign_in.acquire_refresh_guard().await.unwrap().is_some());
        vault.forget(&server).unwrap();
        assert!(sign_in.load().await.unwrap().is_none());
    }
}
