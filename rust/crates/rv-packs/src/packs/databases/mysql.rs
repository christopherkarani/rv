//! MySQL and MariaDB: the client and `mysqladmin`.

use super::{change_every_row, drop, empty, told};
use crate::sql::{Dialect, Loss, loses};
use crate::{Call, Grammar, Rule, Style, Tool, on};

pub(super) const CLIENT: Tool = Tool::new(&["mysql", "mariadb"], GRAMMAR, RULES);

const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "-D|--database= -e|--execute= -h|--host= -p|--password[=] -P|--port= -S|--socket= \
     -u|--user= -U|--safe-updates|--i-am-a-dummy --defaults-file= --defaults-extra-file= \
     --defaults-group-suffix= --default-character-set= --delimiter= --init-command= \
     --login-path= --protocol= --ssl-mode= --ssl-ca= --connect-timeout= --tee= --prompt=",
);

fn does(call: &Call, loss: Loss) -> bool {
    loses(&told(call.run, call.values("--execute")), Dialect::Mysql, loss)
}

const RULES: &[Rule] = &[
    drop()
        .on(&[on("").when(|call| does(call, Loss::Whole))])
        .instead("mysqldump DATABASE TABLE", "writes a copy first")
        .source(
            "mysql(1) --execute; https://dev.mysql.com/doc/refman/8.4/en/drop-table.html \
             \"Be careful with this statement!\", drop-database.html",
        )
        .stops(&[
            "mysql -e 'DROP TABLE users' app",
            "mysql -uroot -psecret -h db -e 'drop database app'",
            "echo 'DROP DATABASE app;' | mysql",
            "mariadb app <<'EOF'\nDROP TABLE users;\nEOF",
        ])
        .runs(&[
            "mysql -e 'SHOW TABLES' app",
            "mysql app < drop.sql",
            "mysql -e 'DROP TEMPORARY TABLE t' app",
            "mysql -p drop",
        ]),
    empty()
        .on(&[on("").unless("--safe-updates").when(|call| does(call, Loss::Rows))])
        .instead("mysql --safe-updates", "refuses a DELETE that names no rows")
        .source(
            "https://dev.mysql.com/doc/refman/8.4/en/truncate-table.html, delete.html \"With no \
             WHERE clause, all rows are deleted\"",
        )
        .stops(&["mysql app -e 'TRUNCATE TABLE users'", "mysql app --execute='DELETE FROM users'"])
        .runs(&["mysql app -e 'DELETE FROM users WHERE id = 1'", "mysql -U -e 'DELETE FROM t'"]),
    change_every_row()
        .on(&[on("").unless("--safe-updates").when(|call| does(call, Loss::Values))])
        .source("https://dev.mysql.com/doc/refman/8.4/en/update.html")
        .stops(&["mysql app -e 'UPDATE users SET admin = 1 WHERE 1=1'"])
        .runs(&[
            "mysql app -e 'UPDATE users SET admin = 1 WHERE id = 1'",
            "mysql app -e 'UPDATE users SET admin = 1'",
        ]),
];

pub(super) const ADMIN: Tool = Tool::new(
    &["mysqladmin", "mariadb-admin"],
    Grammar::new(
        Style::Gnu,
        "-f|--force -h|--host= -p|--password[=] -P|--port= -S|--socket= -u|--user= \
         --defaults-file= --defaults-extra-file= --login-path= --protocol= --ssl-mode= \
         -i|--sleep= -c|--count= -w|--wait[=] --connect-timeout=",
    )
    .beginnings(),
    &[drop()
        .on(&[on("drop")])
        .instead("mysqldump DATABASE", "writes a copy first")
        .source("mysqladmin(1) \"Delete the database named db_name and all its tables\"")
        .stops(&["mysqladmin drop app", "mysqladmin -u root -f drop app"])
        .runs(&["mysqladmin status", "mysqladmin create drop", "mysqladmin -u drop ping"])],
);
