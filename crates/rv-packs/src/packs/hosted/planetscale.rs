//! PlanetScale: its databases and their branches.

use super::delete;
use crate::{Grammar, Style, Tool, on};

pub(super) const CLI: Tool = Tool::new(
    &["pscale"],
    Grammar::new(
        Style::Go,
        "--org= --api-token= --api-url= --config= -f|--format= --service-token= \
         --service-token-id=",
    ),
    &[delete()
        .on(&[on("database delete"), on("branch delete")])
        .instead("pscale backup create DATABASE BRANCH", "keeps a copy first")
        .source("https://planetscale.com/docs/cli/database delete, branch delete")
        .stops(&["pscale database delete app --force", "pscale branch delete app dev --org acme"])
        .runs(&["pscale branch list app", "pscale branch create app delete"])],
);
