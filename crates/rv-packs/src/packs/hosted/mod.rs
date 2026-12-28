//! Databases that a company runs for you, through its own command line.
//!
//! What these delete is on another computer, where rv keeps no copy. The same
//! commands on a local stack run.

mod cloudflare;
mod heroku;
mod neon;
mod planetscale;
mod supabase;
mod turso;

use crate::sql::{Dialect, Loss, loses};
use crate::{Pack, Rule, rule};

pub(crate) const PACK: Pack = Pack {
    id: "hosted",
    title: "Supabase, Neon, Heroku, Cloudflare D1, PlanetScale and Turso",
    also: &["hosted-databases", "cloudflare", "d1", "planetscale"],
    always_on: false,
    tools: &[
        supabase::CLI,
        neon::CLI,
        heroku::CLI,
        cloudflare::WRANGLER,
        planetscale::CLI,
        turso::CLI,
    ],
};

/// `hosted/reset`, for each of the companies.
const fn reset() -> Rule {
    rule("hosted/reset", "deletes everything in a hosted database, to start anew")
}

/// `hosted/delete`, for each of the companies.
const fn delete() -> Rule {
    rule("hosted/delete", "deletes a hosted database, with all the data in it")
}

/// `hosted/drop`, for each of those that take SQL.
const fn drop() -> Rule {
    rule("hosted/drop", "deletes a table, a column or all rows in a hosted database")
}

/// Whether SQL deletes a table, a column or all rows.
fn deletes(sql: &str, dialect: Dialect) -> bool {
    loses(sql, dialect, Loss::Whole) || loses(sql, dialect, Loss::Rows)
}
