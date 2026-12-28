//! Frameworks that wipe a database: the project's settings say which one.

#![allow(clippy::unwrap_used)]

mod common;

use std::path::{Path, PathBuf};

use rv_guard::{judge, settings_files};

const APP: &str = "/Users/ann/work/app";

/// Whether it stops, when the `.env` of this folder names a far database.
fn stops(command: &str, folder: &str) -> bool {
    let mut around = common::around(common::every_pack());
    around.far_databases = vec![(PathBuf::from(folder), "DATABASE_URL")];
    judge(&common::call(command), &around).stops()
}

#[test]
fn the_settings_of_the_project_say_where_its_database_is() {
    for command in [
        "npx prisma migrate reset --force",
        "pnpm exec prisma db push --force-reset",
        "bin/rails db:reset",
        "python manage.py flush --noinput",
        "php artisan migrate:fresh --force",
    ] {
        assert!(stops(command, APP), "{command}");
        assert!(!stops(command, "/Users/ann/work/other"), "{command}");
        let inside = format!("cd packages/db && {command}");
        assert!(!stops(&inside, APP) && stops(&inside, &format!("{APP}/packages/db")), "{inside}");
    }
}

#[test]
fn what_the_command_says_counts_before_the_settings() {
    for command in [
        "DATABASE_URL=postgres://localhost/test npx prisma migrate reset --force",
        "export DATABASE_URL=postgres://localhost/test; npx prisma migrate reset --force",
        "RAILS_ENV=test bin/rails db:reset",
        "php artisan migrate:fresh --env=testing",
        "docker compose exec api npx prisma migrate reset --force",
        "npx prisma migrate deploy",
        "bin/rails db:migrate",
    ] {
        assert!(!stops(command, APP), "{command}");
    }
    for command in [
        "export DATABASE_URL=postgres://db.example.com/app; npx prisma migrate reset --force",
        "export RAILS_ENV=production && bin/rails db:drop",
    ] {
        assert!(stops(command, "/nowhere"), "{command}");
    }
}

#[test]
fn only_a_framework_has_settings_that_are_looked_up() {
    let files = |command: &str| -> Vec<PathBuf> {
        let files = settings_files(&common::call(command), Path::new("/Users/ann"));
        files.into_iter().map(|(_, file)| file).collect()
    };
    assert!(files("ls").is_empty() && files("echo prisma").is_empty());
    let app = Path::new(APP);
    assert_eq!(
        files("npx prisma migrate reset --schema=db/schema.prisma"),
        [app.join(".env"), app.join("prisma/.env"), app.join("db/.env")]
    );
    assert_eq!(files("cd ~/x && rake db:drop").first().unwrap(), Path::new("/Users/ann/x/.env"));
}
