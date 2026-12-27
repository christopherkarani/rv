//! Frameworks that wipe the database they are set up with. Doing that to a
//! database on this computer is everyday work, and runs. What decides is the
//! address: in the command, or in the project's `.env`.

use rv_shell::{Run, Word};

use crate::address::{VARIABLES, is_live};
use crate::{Call, Grammar, Pack, Rule, Style, Tool, index, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "orm",
    title: "Prisma, Rails, Django and Laravel",
    also: &["resets", "django", "laravel"],
    always_on: false,
    tools: &[PRISMA, RAILS, PYTHON, DJANGO, PHP, ARTISAN],
};

const fn reset() -> Rule {
    rule("orm/reset-elsewhere", "deletes everything in a database on another computer")
}

const PRISMA: Tool = Tool::new(
    &["prisma"],
    Grammar::new(
        Style::Go,
        "--schema= --config= --url= -f|--force --force-reset --accept-data-loss --skip-seed \
         --skip-generate -n|--name=",
    ),
    &[reset()
        .on(&[
            on("migrate reset").when(is_elsewhere),
            on("db push").with("--force-reset").when(is_elsewhere),
        ])
        .instead("prisma migrate deploy", "adds what is new, and keeps the data")
        .source(
            "https://www.prisma.io/docs/cli/migrate/reset \"All data will be lost\"; \
             https://www.prisma.io/docs/cli/db/push --force-reset, --url",
        )
        .stops(&[
            "DATABASE_URL=postgres://app@db.example.com/app npx prisma migrate reset --force",
            "DATABASE_URL=$PROD_DATABASE_URL npx prisma@latest migrate reset -f",
            "prisma db push --force-reset --url postgres://db.example.com/app",
            "ssh web 'cd app && npx prisma migrate reset --force'",
        ])
        .runs(&[
            "npx prisma migrate reset --force",
            "DATABASE_URL=postgres://localhost/test npx prisma migrate reset --force",
            "DATABASE_URL=file:./dev.db npx prisma db push --force-reset",
            "DATABASE_URL=postgres://app@db.example.com/app npx prisma migrate deploy",
            "DATABASE_URL=postgres://app@db.example.com/app npx prisma db push",
            "docker compose exec api npx prisma migrate reset --force",
        ])],
);

const RAILS: Tool = Tool::new(
    &["rails", "rake"],
    Grammar::new(Style::Gnu, "-e|--environment= -f|--rakefile= -t|--trace[=]"),
    &[reset()
        .on(&[on("").when(|call| is_reset(call.words()) && is_elsewhere(call))])
        .instead("rails db:migrate", "adds what is new, and keeps the data")
        .source(
            "https://guides.rubyonrails.org/active_record_migrations.html db:reset, db:setup, \
             RAILS_ENV; `rails -T db`",
        )
        .stops(&[
            "RAILS_ENV=production DISABLE_DATABASE_ENVIRONMENT_CHECK=1 bin/rails db:reset",
            "bundle exec rake db:drop RAILS_ENV=production",
            "DATABASE_URL=postgres://db.example.com/app rails db:schema:load",
            "rails db:drop:all db:create -e staging",
        ])
        .runs(&[
            "bin/rails db:reset",
            "RAILS_ENV=test bundle exec rake db:drop db:create",
            "RAILS_ENV=production bin/rails db:migrate",
            "RAILS_ENV=production rails console",
        ])],
);

const DJANGO_OPTIONS: Grammar = Grammar::new(
    Style::Go,
    "-m= -c= -W= -X= --settings= --pythonpath= --database= -v|--verbosity= --user= --password= \
     --noinput|--no-input",
);

const FLUSH: Rule = reset()
    .on(&[on("").when(|call| is_reset(call.words()) && is_elsewhere(call))])
    .instead("python manage.py dumpdata -o copy.json", "keeps a copy first")
    .source(
        "https://docs.djangoproject.com/en/stable/ref/django-admin/#flush, --settings; \
             https://django-extensions.readthedocs.io/en/latest/reset_db.html",
    )
    .stops(&[
        "DATABASE_URL=postgres://db.example.com/app python manage.py flush --noinput",
        "python3 manage.py reset_db --settings=app.settings.production",
        "DJANGO_SETTINGS_MODULE=app.settings.prod django-admin flush",
    ])
    .runs(&[
        "python manage.py flush --noinput",
        "python manage.py migrate --settings=app.settings.production",
        "python flush.py",
        "./manage.py flush --settings app.settings.test",
    ]);

const PYTHON: Tool =
    Tool::new(&["python", "python3", "py"], DJANGO_OPTIONS, &[FLUSH]).common_word();

const DJANGO: Tool = Tool::new(&["manage.py", "django-admin"], DJANGO_OPTIONS, &[FLUSH]);

const LARAVEL_OPTIONS: Grammar =
    Grammar::new(Style::Go, "-d= -c= --database= --env= --force --pretend --path= --step=");

const FRESH: Rule = reset()
    .on(&[on("").unless("--pretend").when(|call| is_reset(call.words()) && is_elsewhere(call))])
    .instead("php artisan migrate --pretend", "shows what would change")
    .source(
        "https://laravel.com/docs/migrations migrate:fresh \"will drop all database tables \
             regardless of their prefix\", migrate:refresh, migrate:reset; db:wipe",
    )
    .stops(&[
        "DB_HOST=db.example.com php artisan migrate:fresh --seed --force",
        "php artisan db:wipe --env=production --force",
        "APP_ENV=production ./artisan migrate:reset",
    ])
    .runs(&[
        "php artisan migrate:fresh --seed",
        "DB_HOST=127.0.0.1 php artisan migrate:fresh",
        "php artisan migrate --env=production --force",
        "php artisan migrate:fresh --env=testing",
    ]);

const PHP: Tool = Tool::new(&["php"], LARAVEL_OPTIONS, &[FRESH]).common_word();

const ARTISAN: Tool = Tool::new(&["artisan"], LARAVEL_OPTIONS, &[FRESH]);

/// Whether a command may hold one that [`wipes`]. Quick, for every command
/// passes here.
#[must_use]
pub fn may_wipe(text: &str) -> bool {
    ["prisma", "rails", "rake", "manage.py", "django-admin", "artisan"]
        .iter()
        .any(|name| text.contains(name))
}

/// Whether a run is of a program that wipes the database its project names.
#[must_use]
pub fn wipes(run: &Run) -> bool {
    index::find(run.program()).iter().any(|entry| entry.pack.id == PACK.id)
}

/// The schema that Prisma is told to use. It reads the `.env` beside it too.
#[must_use]
pub fn schema(run: &Run) -> Option<&str> {
    let mut args = run.args().iter().map(|word| word.text.as_str());
    args.by_ref()
        .find_map(|arg| match arg.strip_prefix("--schema")? {
            "" => Some(None),
            rest => rest.strip_prefix('=').map(Some),
        })?
        .or_else(|| args.next())
}

/// Whether these words tell Rails, Django or Laravel to wipe a database:
/// `rails db:reset`, `bundle exec rake db:drop`, `python manage.py flush`.
pub(super) fn is_reset(words: &[&Word]) -> bool {
    const RAILS: [&str; 9] = [
        "db:drop",
        "db:reset",
        "db:setup",
        "db:purge",
        "db:schema:load",
        "db:structure:load",
        "db:migrate:reset",
        "db:truncate_all",
        "db:seed:replant",
    ];
    const LARAVEL: [&str; 4] = ["migrate:fresh", "migrate:refresh", "migrate:reset", "db:wipe"];
    let is = |name: &str, end: &str| name.rsplit('/').next() == Some(end);
    let mut before = "";
    words.iter().any(|word| {
        let text = word.text.as_str();
        // `db:drop:all`, and `db:drop:NAME` for one of several.
        let rails = |task: &str| {
            text.strip_prefix(task).is_some_and(|rest| rest.is_empty() || rest.starts_with(':'))
        };
        let django = ["flush", "reset_db"].contains(&text)
            && (before.is_empty() || is(before, "manage.py") || is(before, "django-admin"));
        before = text;
        RAILS.iter().any(|task| rails(task)) || LARAVEL.contains(&text) || django
    })
}

/// Whether the database is one on another computer, as far as anybody says.
/// Nothing said means a development database, and that is what these are for.
fn is_elsewhere(call: &Call) -> bool {
    const STAGES: [&str; 5] =
        ["RAILS_ENV", "RACK_ENV", "APP_ENV", "DJANGO_SETTINGS_MODULE", "NODE_ENV"];
    // What runs over there works on the database over there.
    if call.run.under.iter().any(|wrapper| ["ssh", "kubectl"].contains(&wrapper.as_str())) {
        return true;
    }
    let as_word = |name: &str| {
        let value =
            |word: &&Word| Some(word.text.strip_prefix(name)?.strip_prefix('=')?.to_owned());
        call.words().iter().rev().find_map(value)
    };
    let said = STAGES.iter().filter_map(|name| as_word(name).or_else(|| call.given(name)));
    let options = ["--environment", "--env", "--settings"];
    let stages: Vec<String> = options
        .iter()
        .flat_map(|option| call.values(option))
        .map(str::to_owned)
        .chain(said)
        .collect();
    if stages.iter().any(|stage| is_live(stage)) {
        return true;
    }
    // The settings of a test are not in `.env`.
    let is_test = stages.iter().any(|stage| stage.contains("test"));
    if let Some(address) = call.values("--url").last() {
        return crate::address::is_elsewhere(address);
    }
    VARIABLES.iter().any(|name| match as_word(name).or_else(|| call.given(name)) {
        Some(address) => crate::address::is_elsewhere(&address),
        None => !is_test && call.is_far(name),
    })
}
