//! Neon: its projects, branches and databases.

use super::{delete, reset};
use crate::{Grammar, Style, Tool, on};

pub(super) const CLI: Tool = Tool::new(
    &["neon", "neonctl"],
    Grammar::new(
        Style::Go,
        "--project-id= --branch= --parent --preserve-under-name= --api-key= --config-dir= \
         --context-file= -o|--output= --profile=",
    ),
    &[
        reset()
            .on(&[on("branches|branch reset|restore").unless("--preserve-under-name")])
            .instead(
                "neon branches reset NAME --parent --preserve-under-name OLD",
                "keeps what is there as a branch",
            )
            .source("https://neon.com/docs/reference/cli-branches reset, restore")
            .stops(&["neon branches reset dev --parent", "neonctl branches restore main dev"])
            .runs(&["neon branches create --name dev", "neon branches list"]),
        delete()
            .on(&[
                on("projects|project delete"),
                on("branches|branch delete"),
                on("databases|database|db delete"),
                on("postgres|pg|lakebase databases|database|db delete"),
            ])
            .instead("neon branches create --name copy", "keeps a copy of a branch")
            .source(
                "https://neon.com/docs/reference/cli-projects delete, cli-branches, cli-databases",
            )
            .stops(&[
                "neonctl projects delete cool-sun-1",
                "npx neonctl branches delete dev",
                "neon databases delete app --branch main",
            ])
            .runs(&["neon projects list", "neon roles list", "neon databases create --name app"]),
    ],
);
