//! Programs of the project itself: `npm start`, `python app.py`, `./serve`.
//!
//! They load `.env` as part of their work. Starting one with the keys in it
//! shows the agent no key, unlike `source .env && env`.

use rv_shell::{RedirectKind, Run, Word};

/// Tools that run, test or build the project whatever their arguments say.
const TOOLS: [&str; 27] = [
    "alembic",
    "ava",
    "celery",
    "flask",
    "gradle",
    "gradlew",
    "gunicorn",
    "hypercorn",
    "jest",
    "mocha",
    "mvn",
    "mvnw",
    "next",
    "nodemon",
    "nuxt",
    "playwright",
    "pytest",
    "rspec",
    "streamlit",
    "tox",
    "tsc",
    "turbo",
    "uvicorn",
    "vite",
    "vitest",
    "webpack",
    "wrangler",
];
/// Languages that take the project's program as a file.
const LANGUAGES: [&str; 9] =
    ["node", "tsx", "ts-node", "python", "python3", "ruby", "php", "bash", "sh"];
/// What each of these does with the project, by its first word.
const VERBS: [(&str, &[&str]); 14] = [
    ("npm", &["start", "test", "t"]),
    ("pnpm", &["start", "test", "dev", "build", "serve"]),
    ("yarn", &["start", "test", "dev", "build", "serve"]),
    ("bun", &["start", "test", "dev", "build"]),
    ("cargo", &["run", "test", "build", "check", "bench", "nextest"]),
    ("go", &["run", "test", "build"]),
    ("swift", &["run", "test", "build"]),
    ("deno", &["test"]),
    ("rails", &["server", "s", "test"]),
    ("docker-compose", &["up", "build", "down", "start", "restart"]),
    ("dotnet", &["run", "test", "build"]),
    ("mix", &["test", "phx.server"]),
    ("vercel", &["dev", "build"]),
    ("prisma", &["generate", "validate"]),
];
/// Names that a script or a target has when it prints what is set.
const PRINTS: [&str; 14] = [
    "env",
    "printenv",
    "config",
    "secrets",
    "debug",
    "vars",
    "environ",
    "print",
    "properties",
    "diffsettings", // and what opens a prompt, or runs a text:
    "shell",
    "shell_plus",
    "console",
    "repl",
];
/// How a program in another language reads what is set.
const READS_ENV: [&str; 5] = ["os.environ", "getenv", "process.env", "ENV[", "/environ"];
/// Options with which a program is told which file of keys to load.
const NAMES_KEYS: [&str; 6] =
    ["--env", "--env-file", "--envfile", "--env-path", "--dotenv", "--dotenv-path"];
/// Wrappers that change nothing about what is shown.
const AROUND: [&str; 17] = [
    "bundle",
    "bunx",
    "caffeinate",
    "command",
    "env",
    "exec",
    "gtimeout",
    "nice",
    "nohup",
    "npm",
    "npx",
    "pnpm",
    "poetry",
    "setsid",
    "time",
    "timeout",
    "uv",
];

/// Whether a command starts a program of the project, and nothing else that
/// could print the keys it is given.
pub(super) fn starts(run: &Run) -> bool {
    run.code.is_none()
        && run.fed.is_none()
        && !run.is_function
        && run.under.iter().all(|wrapper| AROUND.contains(&&**wrapper))
        && starts_words(&run.words)
}

fn starts_words(words: &[Word]) -> bool {
    let Some((program, args)) = words.split_first() else { return false };
    let name = program.text.rsplit('/').next().unwrap_or("");
    let is_path = program.text.contains('/') && !program.text.starts_with(['/', '~', '$']);
    let is_installed = ["node_modules/", "venv/"].iter().any(|at| program.text.contains(at));
    let mut plain = args.iter().map(|word| word.text.as_str()).filter(|w| !w.starts_with('-'));
    let first = plain.next().unwrap_or("");
    let prints =
        |name: &str| name.split([':', '-', '_', '.', '/']).any(|part| PRINTS.contains(&part));
    // `--env .env` names a file and prints nothing.
    let is_file_of_keys = |at: usize| {
        let before = at.checked_sub(1).and_then(|at| args.get(at));
        before.is_some_and(|before| NAMES_KEYS.contains(&&*before.text))
    };
    let mut words = args.iter().enumerate().filter(|(_, word)| !word.text.starts_with('-'));
    if !program.exact || words.any(|(at, word)| prints(&word.text) && !is_file_of_keys(at)) {
        return false;
    }
    if args.iter().any(|word| READS_ENV.iter().any(|read| word.text.contains(read))) {
        return false;
    }
    // The reader also looks at `python manage.py x` as `manage.py x`.
    if (is_path || is_file(name)) && !is_installed {
        return !prints(name);
    }
    if TOOLS.contains(&name) {
        return true;
    }
    if LANGUAGES.contains(&name) {
        let is_module = args.first().is_some_and(|word| word.text == "-m");
        return if is_module {
            TOOLS.contains(&first) || matches!(first, "unittest" | "http.server")
        } else {
            args.first().is_some_and(|word| is_file(&word.text))
        };
    }
    match (name, first) {
        ("npm" | "pnpm" | "yarn" | "bun" | "deno", "run" | "run-script") => {
            plain.next().is_some_and(|script| !script.is_empty())
        }
        ("bun", file) if is_file(file) => true,
        ("make" | "just" | "task", _) => builds_quietly(args),
        ("docker" | "podman", "compose") => {
            plain.next().is_some_and(|verb| matches!(verb, "up" | "build" | "down" | "restart"))
        }
        _ => VERBS.iter().any(|(tool, verbs)| *tool == name && verbs.contains(&first)),
    }
}

/// `make -j4 test`, and not `make -p`, `make --eval='…'` or
/// `just --evaluate`, which print what is set or run a text.
fn builds_quietly(args: &[Word]) -> bool {
    const LONG: [&str; 6] =
        ["--silent", "--quiet", "--keep-going", "--always-make", "--no-print-directory", "--jobs"];
    args.iter().all(|word| {
        let text = word.text.as_str();
        // `make -f <(echo 'x:;env')`
        if word.source.contains("<(") {
            return false;
        }
        let name = text.split('=').next().unwrap_or(text);
        if text.starts_with("--") {
            return text == "--" || LONG.contains(&name);
        }
        let is_plain = || {
            let letters = text.trim_start_matches('-');
            letters.chars().all(|c| "jskBCfw".contains(c) || c.is_ascii_digit())
        };
        if text.starts_with('-') { is_plain() } else { !text.contains([' ', '$', '`', ':']) }
    })
}

fn is_file(word: &str) -> bool {
    const ENDS: [&str; 10] =
        [".js", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".py", ".rb", ".php", ".sh"];
    !word.starts_with('-') && ENDS.iter().any(|end| word.ends_with(end))
}

/// The files of keys that a program of the project is told to load:
/// `npm run dev -- --env .env`.
pub(super) fn told(run: &Run) -> Vec<&str> {
    if !starts(run) {
        return Vec::new();
    }
    let words = || run.args().iter().map(|word| word.text.as_str());
    let glued = words().filter_map(|word| word.split_once('='));
    words()
        .zip(words().skip(1))
        .chain(glued)
        .filter(|(option, _)| NAMES_KEYS.contains(option))
        .map(|(_, file)| file)
        .collect()
}

/// `dotenv -e .env -- npm start`: the files it loads, when what it starts is
/// a program of the project.
pub(super) fn loaded(run: &Run) -> Option<Vec<&str>> {
    if !matches!(run.program(), "dotenv" | "dotenv-cli" | "env-cmd") {
        return None;
    }
    let mut files = Vec::new();
    let mut at = 0;
    while let Some(word) = run.args().get(at) {
        let next = run.args().get(at + 1).map(|word| word.text.as_str());
        match word.text.as_str() {
            "-e" | "-f" | "--file" | "--env-file" => files.extend(next),
            "-o" | "--override" | "--silent" => {
                at += 1;
                continue;
            }
            "--" => {
                at += 1;
                break;
            }
            text if text.starts_with('-') => return None,
            _ => break,
        }
        at += 2;
    }
    let is_quiet = run.under.iter().all(|wrapper| AROUND.contains(&&**wrapper));
    (is_quiet && starts_words(run.args().get(at..)?)).then_some(files)
}

/// Whether nothing in the text can show the keys that the command at `at`
/// loads into the shell, and a program of the project starts with them.
pub(super) fn only_get_them(at: usize, runs: &[Run], text: &str) -> bool {
    let rest = || runs.iter().enumerate().filter(|(other, _)| *other != at).map(|(_, run)| run);
    let is_one = runs.get(at).is_some_and(|run| run.args().len() == 1 && run.under.is_empty());
    is_one
        && rest().all(|run| {
            asks_a_database(run, text)
                || (starts(run) || is_quiet(run)) && names_no_key(run) && !writes_a_program(run)
        })
        && runs
            .get(at + 1..)
            .unwrap_or(&[])
            .iter()
            .any(|run| starts(run) || asks_a_database(run, text))
}

/// `psql "$DATABASE_URL" -c "select 1"`: the address goes to the database, and
/// what comes back is from there. `\getenv` and `\!` in the text would show
/// what is set.
fn asks_a_database(run: &Run, text: &str) -> bool {
    const PLAIN: [&str; 14] = [
        "-A",
        "-t",
        "-q",
        "-X",
        "-x",
        "-At",
        "-tA",
        "-qAt",
        "-Atq",
        "-qtA",
        "-tAq",
        "--csv",
        "--no-psqlrc",
        "--tuples-only",
    ];
    // `./psql` may be anything.
    let is_psql = run.words.first().is_some_and(|word| {
        let folder = word.text.strip_suffix("psql").unwrap_or("?");
        folder.is_empty() || folder.starts_with("/usr/") || folder.starts_with("/opt/")
    });
    if !is_psql
        || run.fed.is_some()
        || run.is_function
        || !run.assigns.is_empty()
        || !run.under.iter().all(|wrapper| AROUND.contains(&&**wrapper))
        || run.redirects.iter().any(|to| !tells_no_key(&to.target))
    {
        return false;
    }
    let is_address = |word: &Word| {
        let source = word.source.trim_matches('"');
        let name = source.strip_prefix('$').unwrap_or("");
        let name = name.strip_prefix('{').and_then(|n| n.strip_suffix('}')).unwrap_or(name);
        // psql shows an address that it can't read, so it must not be a key.
        ["URL", "URI", "DSN"].iter().any(|end| name.ends_with(end))
            && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
            && !is_set_in(text, name)
    };
    let is_question = |word: &Word| {
        // `\dt users` describes a table.
        let text = word.text.strip_prefix("\\d").unwrap_or(&word.text);
        word.exact && !text.contains(['\\', '$', '`']) && !word.source.contains(['$', '`'])
    };
    let (mut addresses, mut questions) = (0, 0);
    let mut args = run.args().iter();
    while let Some(word) = args.next() {
        match word.text.as_str() {
            "-c" | "--command" if args.next().is_some_and(is_question) => questions += 1,
            "-d" | "--dbname" if args.next().is_some_and(is_address) => addresses += 1,
            text if PLAIN.contains(&text) => {}
            _ if is_address(word) => addresses += 1,
            _ => return false,
        }
    }
    addresses == 1 && questions > 0
}

/// Whether the text itself gives this variable a value:
/// `DATABASE_URL=$STRIPE_KEY; psql "$DATABASE_URL" …`.
fn is_set_in(text: &str, name: &str) -> bool {
    text.match_indices(name).any(|(at, _)| {
        let before = text.get(..at).unwrap_or("");
        let after = text.get(at + name.len()..).unwrap_or("");
        let is_part = |c: char| c.is_ascii_alphanumeric() || c == '_';
        if before.ends_with(is_part) || after.starts_with(is_part) || before.ends_with('$') {
            return false;
        }
        if before.ends_with("${") {
            return !after.starts_with('}');
        }
        let last = before.split_whitespace().next_back().unwrap_or("");
        after.starts_with(['=', '+', '[']) || ["for", "select", "read", "-v", "-n"].contains(&last)
    })
}

/// `echo 'console.log(process.env)' > a.js`: what starts then is not a program
/// that was there before.
fn writes_a_program(run: &Run) -> bool {
    const RECIPES: [&str; 6] =
        ["makefile", "gnumakefile", "justfile", "package.json", "taskfile.yml", "taskfile.yaml"];
    let is_program = |word: &Word| {
        let name = word.text.rsplit('/').next().unwrap_or("").to_lowercase();
        is_file(&name) || RECIPES.contains(&&*name)
    };
    let mut written = run.redirects.iter().filter(|to| to.kind != RedirectKind::Read);
    written.any(|to| is_program(&to.target))
        || run.program() == "tee" && run.args().iter().any(is_program)
}

/// Commands that say nothing about what is set.
fn is_quiet(run: &Run) -> bool {
    const QUIET: [&str; 28] = [
        ":", "[", "[[", "cd", "date", "echo", "false", "head", "kill", "lsof", "mkdir", "popd",
        "printf", "pushd", "pwd", "sleep", "sort", "tail", "tee", "test", "true", "uniq", "wait",
        "basename", "dirname", "ls", "readlink", "realpath",
    ];
    // `set -x` prints every line that it runs, with the keys in it, and `set`
    // by itself prints them all.
    let is_calm = || {
        let mut words = run.args().iter().map(|word| word.text.as_str());
        let mut all = !run.args().is_empty();
        while let Some(word) = words.next() {
            all &= match word {
                "-o" => words.next().is_some_and(|name| !matches!(name, "xtrace" | "verbose")),
                _ if word.starts_with('+') => word.len() > 1,
                _ => word.strip_prefix('-').is_some_and(|flags| {
                    let mut flags = flags.chars();
                    flags.all(|flag| matches!(flag, 'a' | 'e' | 'u' | 'E'))
                }),
            };
        }
        all
    };
    // It writes the keys into a file and prints their names at most.
    let fetches = || {
        let mut words = run.args().iter().map(|word| word.text.as_str());
        let is_file = |word: &str| !word.starts_with("/dev/");
        matches!(run.program(), "vercel" | "vc")
            && words.next() == Some("env")
            && words.next() == Some("pull")
            && words.all(is_file)
    };
    run.under.iter().all(|wrapper| AROUND.contains(&&**wrapper))
        && !run.is_function
        && (QUIET.contains(&run.program())
            || run.program() == "set" && is_calm()
            || fetches()
            || run.program() == "git" && run.args().first().is_some_and(|w| w.text == "rev-parse")
            || matches!(run.program(), "source" | ".") && run.args().len() == 1)
}

fn names_no_key(run: &Run) -> bool {
    let targets = run.redirects.iter().map(|to| &to.target);
    run.words.iter().chain(targets).all(tells_no_key)
        && run.assigns.iter().all(|(_, value)| tells_no_key(value))
        && run.fed.as_deref().is_none_or(|fed| !fed.contains('$'))
}

/// Whether a word names no variable that could hold a key.
fn tells_no_key(word: &Word) -> bool {
    // `head /proc/self/environ`
    if word.text.starts_with("/proc") || word.text.contains("/environ") {
        return false;
    }
    const HARMLESS: [&str; 8] = ["?", "!", "PORT", "HOST", "PWD", "HOME", "TMPDIR", "NODE_ENV"];
    let mut parts = word.source.split('$');
    parts.next();
    parts.all(|part| {
        let named = part.strip_prefix('{');
        if named.is_some_and(|name| name.starts_with('!')) {
            // `${!X}` is the variable that X names.
            return false;
        }
        let part = named.unwrap_or(part);
        let end = part.find(|c: char| !c.is_alphanumeric() && c != '_').unwrap_or(part.len());
        let name = part.get(..end.max(1).min(part.len())).unwrap_or("");
        HARMLESS.contains(&name)
    }) && !word.source.contains('`')
}
