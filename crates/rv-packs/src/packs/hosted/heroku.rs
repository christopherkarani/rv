//! Heroku: its Postgres, and the apps and add-ons around it.

use super::{delete, deletes, drop, reset};
use crate::packs::orm;
use crate::sql::Dialect;
use crate::{Grammar, Style, Tool, on};

pub(super) const CLI: Tool = Tool::new(
    &["heroku"],
    Grammar::new(
        Style::Go,
        "-a|--app= -r|--remote= -c|--confirm|--command= -n|--name= -f|--force -s|--size= \
         --type= -e|--env=",
    ),
    &[
        reset()
            .on(&[
                on("pg:reset"),
                on("pg:backups:restore"),
                on("pg:copy"),
                on("run|run:detached").when(|call| orm::is_reset(call.words())),
            ])
            .instead("heroku pg:backups:capture", "keeps a copy first")
            .source(
                "https://devcenter.heroku.com/articles/managing-heroku-postgres-using-cli pg:reset \
                 \"will lose all of its data\"; heroku-postgres-backups pg:backups:restore",
            )
            .stops(&[
                "heroku pg:reset -a app",
                "heroku pg:reset DATABASE --app app --confirm app",
                "heroku pg:backups:restore b101 DATABASE_URL -a app",
                "heroku run rails db:reset -a app",
                "heroku run -a app -- bundle exec rake db:drop",
            ])
            .runs(&[
                "heroku pg:info -a app",
                "heroku pg:pull DATABASE local -a app",
                "heroku run rails db:migrate -a app",
                "heroku logs -a pg:reset",
            ]),
        delete()
            .on(&[
                on("apps:destroy|apps:delete|destroy"),
                on("addons:destroy|addons:remove"),
                on("data:pg:destroy"),
            ])
            .instead("heroku pg:backups:capture", "keeps a copy first")
            .source(
                "https://devcenter.heroku.com/articles/heroku-cli-commands apps:destroy, \
                 addons:destroy, data:pg:destroy",
            )
            .stops(&[
                "heroku apps:destroy app --confirm app",
                "heroku addons:destroy heroku-postgresql -a app",
                "heroku data:pg:destroy DATABASE -a app",
            ])
            .runs(&[
                "heroku apps:info app",
                "heroku addons -a app",
                "heroku addons:detach X -a app",
            ]),
        drop()
            .on(&[on("pg:psql").when(|call| {
                call.values("--command").any(|sql| deletes(sql, Dialect::Postgres))
                    || call.run.fed.as_deref().is_some_and(|sql| deletes(sql, Dialect::Postgres))
            })])
            .instead("heroku pg:backups:capture", "keeps a copy first")
            .source("https://devcenter.heroku.com/articles/heroku-cli-commands pg:psql -c")
            .stops(&[
                "heroku pg:psql -a app -c 'DROP TABLE users'",
                "echo 'TRUNCATE users;' | heroku pg:psql -a app",
            ])
            .runs(&["heroku pg:psql -a app -c 'SELECT 1'", "heroku pg:psql -a app"]),
    ],
);
