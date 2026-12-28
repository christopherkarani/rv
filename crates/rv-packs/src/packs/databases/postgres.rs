//! PostgreSQL: `psql`, `dropdb` and `pg_restore`.

use super::{change_every_row, drop, empty, restore_over, told};
use crate::sql::{Dialect, Loss, loses};
use crate::{Call, Grammar, Rule, Style, Tool, on};

pub(super) const PSQL: Tool = Tool::new(&["psql"], GRAMMAR, RULES);

const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "-c|--command= -d|--dbname= -f|--file= -F|--field-separator= -h|--host= -L|--log-file= \
     -o|--output= -p|--port= -P|--pset= -R|--record-separator= -T|--table-attr= -U|--username= \
     -v|--set|--variable=",
);

fn does(call: &Call, loss: Loss) -> bool {
    let reads_a_file = call.values("--file").any(|file| file != "-");
    let sql = told(call.run, call.values("--command"));
    !(reads_a_file && !call.has("--command")) && loses(&sql, Dialect::Postgres, loss)
}

const RULES: &[Rule] = &[
    drop()
        .on(&[on("").when(|call| does(call, Loss::Whole))])
        .instead("pg_dump -t TABLE -f copy.sql DATABASE", "keeps a copy first")
        .source(
            "psql(1) -c; https://www.postgresql.org/docs/current/sql-droptable.html, \
             sql-dropdatabase.html \"cannot be undone\", sql-altertable.html DROP COLUMN",
        )
        .stops(&[
            "psql -c 'DROP TABLE users'",
            "psql -h db -U app -Atc 'drop database if exists app' postgres",
            "psql postgres://db/app --command='SELECT 1; DROP SCHEMA public CASCADE'",
            "echo 'DROP TABLE users;' | psql app",
            "psql app <<'EOF'\nALTER TABLE users DROP COLUMN email;\nEOF",
        ])
        .runs(&[
            "psql -c 'SELECT * FROM users'",
            "psql -c \"SELECT 'DROP TABLE users'\"",
            "psql app -f drop.sql",
            "psql -c 'CREATE TEMP TABLE t (id int); DROP TABLE t'",
            "psql app -c '\\dt'",
            "echo 'DROP TABLE users;'",
        ]),
    empty()
        .on(&[on("").when(|call| does(call, Loss::Rows))])
        .instead("psql -c 'BEGIN; DELETE FROM TABLE WHERE …; ROLLBACK'", "tries it, and undoes it")
        .source(
            "https://www.postgresql.org/docs/current/sql-truncate.html, sql-delete.html \"If the \
             WHERE clause is absent, the effect is to delete all rows in the table\"",
        )
        .stops(&["psql -c 'TRUNCATE users CASCADE'", "psql -c 'DELETE FROM users'"])
        .runs(&[
            "psql -c 'DELETE FROM users WHERE id = 1'",
            "psql -c 'BEGIN; DELETE FROM users; ROLLBACK;'",
            "psql -c BEGIN -c 'DELETE FROM users' -c ROLLBACK",
        ]),
    change_every_row()
        .on(&[on("").when(|call| does(call, Loss::Values))])
        .source("https://www.postgresql.org/docs/current/sql-update.html")
        .stops(&["psql -c 'UPDATE users SET admin = true WHERE 1=1'"])
        .runs(&[
            "psql -c 'UPDATE users SET admin = true WHERE id = 1'",
            "psql -c 'UPDATE users SET admin = true'",
        ]),
];

pub(super) const DROPDB: Tool = Tool::new(
    &["dropdb"],
    Grammar::new(
        Style::Gnu,
        "-h|--host= -p|--port= -U|--username= --maintenance-db= -e|--echo -f|--force \
         -i|--interactive --if-exists",
    ),
    &[drop()
        .on(&[on("").word(|_| true).unless("--interactive")])
        .instead("pg_dump -f copy.sql DATABASE", "keeps a copy first")
        .source("dropdb(1) \"destroys an existing PostgreSQL database\"")
        .stops(&["dropdb app", "dropdb -U postgres --if-exists -f app"])
        .runs(&["createdb app", "dropdb --help"])],
);

pub(super) const RESTORE: Tool = Tool::new(
    &["pg_restore"],
    Grammar::new(
        Style::Gnu,
        "-c|--clean -C|--create -d|--dbname= -f|--file= -F|--format= -h|--host= -I|--index= \
         -j|--jobs= -l|--list -L|--use-list= -n|--schema= -N|--exclude-schema= -p|--port= \
         -P|--function= --role= --section= -S|--superuser= -t|--table= -T|--trigger= \
         -U|--username= --if-exists",
    ),
    &[restore_over()
        .on(&[on("").with("--clean --dbname").unless("--list")])
        .instead("createdb NEW && pg_restore -d NEW FILE", "restores next to what is there")
        .source("pg_restore(1) --clean \"issue commands to DROP all the objects\"")
        .stops(&["pg_restore -d app -c backup.dump", "pg_restore --clean --if-exists -d app b"])
        .runs(&["pg_restore -d app backup.dump", "pg_restore --clean -f script.sql backup.dump"])],
);
