//! `SQLite`: its command line.

use super::{change_every_row, drop, empty, told};
use crate::sql::{Dialect, Loss, loses};
use crate::{Call, Grammar, Rule, Style, Tool, on};

pub(super) const CLIENT: Tool = Tool::new(&["sqlite3"], GRAMMAR, RULES);

const GRAMMAR: Grammar = Grammar::new(
    Style::OneDash,
    "-cmd= -init= -separator= -newline= -nullvalue= -maxsize= -mmap= -vfs= -heap= -readonly",
);

fn does(call: &Call, loss: Loss) -> bool {
    let mut words = call.words().iter().map(|word| word.text.as_str());
    let file = words.next().unwrap_or("");
    let sql = || told(call.run, call.values("-cmd").chain(words));
    !["", ":memory:"].contains(&file) && loses(&sql(), Dialect::Sqlite, loss)
}

const RULES: &[Rule] = &[
    drop()
        .on(&[on("").unless("-readonly").when(|call| does(call, Loss::Whole))])
        .instead("sqlite3 FILE '.backup copy.db'", "keeps a copy first")
        .source(
            "https://sqlite.org/cli.html, lang_droptable.html \"The table can not be recovered\"",
        )
        .stops(&[
            "sqlite3 app.db 'DROP TABLE users'",
            "sqlite3 -batch -cmd '.timeout 100' app.db 'drop table if exists users;'",
            "echo 'DROP TABLE users;' | sqlite3 app.db",
        ])
        .runs(&[
            "sqlite3 app.db .tables",
            "sqlite3 app.db 'SELECT * FROM users'",
            "sqlite3 :memory: 'DROP TABLE users'",
            "sqlite3 -readonly app.db 'DROP TABLE users'",
            "sqlite3 app.db 'DROP INDEX by_name'",
            "sqlite3 app.db < drop.sql",
        ]),
    empty()
        .on(&[on("").unless("-readonly").when(|call| does(call, Loss::Rows))])
        .instead("sqlite3 FILE '.backup copy.db'", "keeps a copy first")
        .source(
            "https://sqlite.org/lang_delete.html \"If the WHERE clause is not present, all \
             records in the table are deleted\"",
        )
        .stops(&["sqlite3 app.db 'DELETE FROM users'"])
        .runs(&[
            "sqlite3 app.db 'DELETE FROM users WHERE id = 1'",
            "sqlite3 app.db 'BEGIN; DELETE FROM users; ROLLBACK;'",
        ]),
    change_every_row()
        .on(&[on("").unless("-readonly").when(|call| does(call, Loss::Values))])
        .source("https://sqlite.org/lang_update.html")
        .stops(&["sqlite3 app.db 'UPDATE users SET admin = 1 WHERE 1=1'"])
        .runs(&[
            "sqlite3 app.db 'UPDATE users SET admin = 1 WHERE id = 1'",
            "sqlite3 app.db 'UPDATE users SET admin = 1'",
        ]),
];
