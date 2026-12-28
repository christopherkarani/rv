//! Turso: its databases and groups of them.

use super::delete;
use crate::{Grammar, Style, Tool, on};

pub(super) const CLI: Tool = Tool::new(
    &["turso"],
    Grammar::new(Style::Go, "-y|--yes"),
    &[delete()
        .on(&[on("db destroy"), on("group destroy"), on("org destroy")])
        .instead("turso db shell NAME .dump", "prints all that is in it")
        .source("https://docs.turso.tech/cli/db/destroy, group/destroy, org/destroy")
        .stops(&["turso db destroy app -y", "turso group destroy default"])
        .runs(&["turso db list", "turso db create destroy", "turso db shell app"])],
);
