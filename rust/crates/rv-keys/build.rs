//! Turns the Swift rv's table of services into a Rust one, so that both
//! versions of rv know the same keys and `rv keys add` needs no file.

#![allow(clippy::unwrap_used, clippy::panic, missing_docs)]

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use serde::Deserialize;

#[derive(Deserialize)]
struct Table {
    providers: Vec<Provider>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Provider {
    id: String,
    display_name: String,
    endpoints: Vec<Endpoint>,
    credentials: Vec<Credential>,
}

#[derive(Deserialize)]
struct Endpoint {
    name: String,
    upstream: String,
}

#[derive(Deserialize)]
struct Credential {
    variable: String,
    #[serde(rename = "baseURLEnv")]
    base_variable: String,
    endpoint: String,
}

fn main() {
    let file = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/RVIsolation/Resources/providers/providers.json");
    println!("cargo::rerun-if-changed={}", file.display());
    println!("cargo::rerun-if-changed=build.rs");
    let text = std::fs::read_to_string(&file)
        .unwrap_or_else(|e| panic!("no services at {}: {e}", file.display()));
    let table: Table = serde_json::from_str(&text).unwrap();

    let mut out = String::from("pub(crate) static SERVICES: &[Service] = &[\n");
    for provider in &table.providers {
        let without_https = |endpoint: &Endpoint| {
            let rest = endpoint.upstream.strip_prefix("https://");
            rest.unwrap_or_else(|| panic!("{} is not https", endpoint.upstream)).to_owned()
        };
        let mut hosts: Vec<String> = Vec::new();
        for endpoint in &provider.endpoints {
            let host = without_https(endpoint).split('/').next().unwrap().to_owned();
            if !hosts.contains(&host) {
                hosts.push(host);
            }
        }
        for credential in &provider.credentials {
            let endpoint = provider.endpoints.iter().find(|e| e.name == credential.endpoint);
            let mut base = without_https(endpoint.unwrap());
            // twine and uv post to this address exactly as it stands, and
            // PyPI only listens at the one that ends in a slash.
            if provider.id == "pypi" {
                base.push('/');
            }
            writeln!(
                out,
                "Service {{ id: {:?}, name: {:?}, variable: {:?}, hosts: &{hosts:?}, \
                 base_variable: {:?}, base: {base:?} }},",
                provider.id, provider.display_name, credential.variable, credential.base_variable,
            )
            .unwrap();
        }
    }
    out.push_str("];\n");
    let to = PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("services.rs");
    std::fs::write(to, out).unwrap();
}
