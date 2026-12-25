//! Clients of databases: what they are told to delete.

mod mongodb;
mod mysql;
mod postgres;
mod redis;
mod sqlite;

use rv_shell::Run;

use crate::{Pack, Rule, rule};

pub(crate) const PACK: Pack = Pack {
    id: "databases",
    title: "PostgreSQL, MySQL, SQLite, MongoDB and Redis",
    also: &["database", "db", "postgres", "postgresql", "sqlite", "mongodb", "redis", "valkey"],
    always_on: false,
    tools: &[
        postgres::PSQL,
        postgres::DROPDB,
        postgres::RESTORE,
        mysql::CLIENT,
        mysql::ADMIN,
        sqlite::CLIENT,
        mongodb::CLIENT,
        mongodb::RESTORE,
        redis::CLIENT,
    ],
};

/// `databases/drop`, for each of the clients.
const fn drop() -> Rule {
    rule("databases/drop", "deletes a database, table or column with the data in it")
}

/// `databases/empty`, for each of the clients.
const fn empty() -> Rule {
    rule("databases/empty", "deletes everything in a table or database")
}

/// `databases/change-every-row`, for each of the clients. An `UPDATE` without
/// any `WHERE` runs, by the owner's choice; `WHERE 1=1` says every row aloud.
const fn change_every_row() -> Rule {
    rule("databases/change-every-row", "writes over a value in every row of a table")
}

/// `databases/restore-over`, for each of the tools.
const fn restore_over() -> Rule {
    rule("databases/restore-over", "deletes the data that is there, to put a backup in its place")
}

/// What a client is told: on the command line, or else on standard input.
fn told<'r>(run: &'r Run, on_the_line: impl Iterator<Item = &'r str>) -> String {
    let line: Vec<_> = on_the_line.collect();
    if line.is_empty() { run.fed.clone().unwrap_or_default() } else { line.join(";\n") }
}
