//! Cloudflare: its database D1, and its store of keys, KV. A bucket must be
//! empty before it can be deleted.

use super::{delete, deletes, drop};
use crate::sql::Dialect;
use crate::{Call, Grammar, Style, Tool, on};

pub(super) const WRANGLER: Tool = Tool::new(
    &["wrangler"],
    Grammar::new(
        Style::Go,
        "-c|--config= -e|--env= --cwd= --env-file= --profile= --command= --file= --persist-to= \
         --binding= --namespace-id= --local --remote --preview --json \
         -y|--yes|--skip-confirmation",
    ),
    &[
        delete()
            .on(&[on("d1 delete"), on("kv namespace delete"), on("kv:namespace delete")])
            .instead("wrangler d1 export NAME --remote --output copy.sql", "keeps a copy first")
            .source(
                "https://developers.cloudflare.com/workers/wrangler/commands/d1/ delete; \
                 https://developers.cloudflare.com/kv/reference/kv-commands/ namespace delete",
            )
            .stops(&[
                "wrangler d1 delete app",
                "npx wrangler d1 delete app -y",
                "wrangler kv namespace delete --namespace-id 12ab",
            ])
            .runs(&[
                "wrangler d1 list",
                "wrangler kv key delete old --binding CACHE",
                "wrangler r2 bucket delete empty",
                "wrangler deploy",
            ]),
        drop()
            .on(&[on("d1 execute").with("--remote").when(|call: &Call| {
                call.values("--command").any(|sql| deletes(sql, Dialect::Sqlite))
            })])
            .instead("wrangler d1 export NAME --remote --output copy.sql", "keeps a copy first")
            .source(
                "https://developers.cloudflare.com/workers/wrangler/commands/d1/ execute: --local \
                 is the default",
            )
            .stops(&["wrangler d1 execute app --remote --command 'DROP TABLE users'"])
            .runs(&[
                "wrangler d1 execute app --command 'DROP TABLE users'",
                "wrangler d1 execute app --local --command 'DELETE FROM users'",
                "wrangler d1 execute app --remote --command 'SELECT * FROM users'",
            ]),
    ],
);
