//! Supabase: its projects, and their databases.

use super::{delete, deletes, drop, reset};
use crate::address::is_here;
use crate::sql::Dialect;
use crate::{Call, Grammar, Style, Tool, on};

pub(super) const CLI: Tool = Tool::new(
    &["supabase"],
    Grammar::new(
        Style::Go,
        "--remote[=] --linked --local --db-url= --project-ref= --last= --version= --sql-paths= \
         --stack= -p|--password= -f|--file= --read-only --agent= --dns-resolver= --network-id= \
         -o|--output= --output-format= --profile= --workdir=",
    ),
    &[
        reset()
            .on(&[on("db reset").when(is_hosted), on("migration down").when(is_hosted)])
            .instead("supabase db push --dry-run", "shows what a migration would change there")
            .source(
                "https://supabase.com/docs/reference/cli/supabase-db-reset: --remote, and --linked \
                 and --db-url before it; supabase-migration-down",
            )
            .stops(&[
                "supabase db reset --linked",
                "npx supabase@latest db reset --linked --yes",
                "supabase db reset --remote",
                "supabase db reset --remote=abcdefghijklmnopqrst",
                "supabase db reset --db-url postgres://postgres@db.example.supabase.co/postgres",
                "supabase migration down --last 3 --linked",
            ])
            .runs(&[
                "supabase db reset",
                "supabase db reset --local --no-seed",
                "supabase db reset --linked=false",
                "supabase db reset --db-url postgres://postgres@localhost:54322/postgres",
                "supabase migration down",
                "supabase migration new reset",
                "supabase db push",
            ]),
        delete()
            .on(&[on("projects delete"), on("branches delete")])
            .instead("supabase db dump -f copy.sql", "keeps a copy first")
            .source("https://supabase.com/docs/reference/cli/supabase-projects-delete")
            .stops(&["supabase projects delete abcdefghijklmnopqrst", "supabase branches delete x"])
            .runs(&["supabase projects list", "supabase stop"]),
        drop()
            .on(&[on("db query").unless("--read-only").when(|call| {
                let sql = call.words().first().map_or("", |word| word.text.as_str());
                is_hosted(call) && deletes(sql, Dialect::Postgres)
            })])
            .source("https://supabase.com/docs/reference/cli/supabase-db-query")
            .stops(&["supabase db query --linked 'DROP TABLE users'"])
            .runs(&[
                "supabase db query 'DROP TABLE users'",
                "supabase db query --linked 'SELECT * FROM users'",
            ]),
    ],
);

/// Whether it works on more than the stack on this computer, which is what it
/// does when nothing else is said.
fn is_hosted(call: &Call) -> bool {
    call.has("--remote|--linked|--project-ref")
        || call.values("--db-url").any(|address| !is_here(address))
}
