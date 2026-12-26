//! Turns `services.json` into a table in the program, so that `rv keys add`
//! needs no file.

#![allow(clippy::unwrap_used, clippy::panic, missing_docs)]

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use serde::Deserialize;

#[derive(Deserialize)]
struct Service {
    id: String,
    name: String,
    endpoints: Vec<Endpoint>,
    keys: Vec<Key>,
    /// How its keys start, when no other service's start so.
    #[serde(default)]
    starts: Vec<String>,
    /// Where a person makes and deletes its keys.
    #[serde(default)]
    page: String,
    /// Other keys with its name in theirs go somewhere else.
    #[serde(default)]
    exact: bool,
}

#[derive(Deserialize)]
struct Endpoint {
    name: String,
    upstream: String,
}

#[derive(Deserialize)]
struct Key {
    variable: String,
    /// The variable that moves a tool to another address.
    base: String,
    endpoint: String,
}

fn main() {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("services.json");
    println!("cargo::rerun-if-changed={}", file.display());
    println!("cargo::rerun-if-changed=build.rs");
    let text = std::fs::read_to_string(&file)
        .unwrap_or_else(|e| panic!("no services at {}: {e}", file.display()));
    let table: Vec<Service> = serde_json::from_str(&text).unwrap();

    let mut out = String::from("pub(crate) static SERVICES: &[Service] = &[\n");
    for service in &table {
        let without_https = |endpoint: &Endpoint| {
            let rest = endpoint.upstream.strip_prefix("https://");
            rest.unwrap_or_else(|| panic!("{} is not https", endpoint.upstream)).to_owned()
        };
        let mut hosts: Vec<String> = Vec::new();
        for endpoint in &service.endpoints {
            let host = without_https(endpoint).split('/').next().unwrap().to_owned();
            if !hosts.contains(&host) {
                hosts.push(host);
            }
        }
        for key in &service.keys {
            let endpoint = service.endpoints.iter().find(|e| e.name == key.endpoint);
            let mut base = without_https(endpoint.unwrap());
            // twine and uv post to this address exactly as it stands, and
            // PyPI only listens at the one that ends in a slash.
            if service.id == "pypi" {
                base.push('/');
            }
            writeln!(
                out,
                "Service {{ id: {:?}, name: {:?}, variable: {:?}, hosts: &{hosts:?}, \
                 base_variable: {:?}, base: {base:?}, starts: &{:?}, page: {:?}, \
                 exact: {} }},",
                service.id,
                service.name,
                key.variable,
                key.base,
                service.starts,
                service.page,
                service.exact,
            )
            .unwrap();
        }
    }
    out.push_str("];\n");
    let to = PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("services.rs");
    std::fs::write(to, out).unwrap();
}
