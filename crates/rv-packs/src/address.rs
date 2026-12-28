//! Where a database is, by what a command or a settings file says of it.

/// The variables that tell a program where its database is.
pub(crate) const VARIABLES: [&str; 6] =
    ["DATABASE_URL", "DIRECT_URL", "POSTGRES_URL", "POSTGRES_PRISMA_URL", "DB_URL", "DB_HOST"];

/// What is known about a run from outside its own words.
#[derive(Clone, Copy)]
pub struct Facts<'f> {
    /// Whether the person turned on an optional pack.
    pub on: &'f dyn Fn(&str) -> bool,
    /// What the command sets a variable to, in front of the run or before it.
    pub given: &'f dyn Fn(&str) -> Option<String>,
    /// Whether the project's own settings put this variable's database on
    /// another computer.
    pub far: &'f dyn Fn(&str) -> bool,
}

/// The variables in a `.env` that name a database on another computer.
#[must_use]
pub fn far_databases(dotenv: &str) -> Vec<&'static str> {
    let value = |variable: &str| {
        let mut lines = dotenv.lines().filter_map(|line| {
            let line = line.trim();
            let (name, value) = line.strip_prefix("export ").unwrap_or(line).split_once('=')?;
            (name.trim() == variable).then(|| value.trim().trim_matches(['"', '\'']))
        });
        lines.next_back()
    };
    VARIABLES.into_iter().filter(|name| value(name).is_some_and(is_elsewhere)).collect()
}

/// Whether an address, or the variable it is in, is one of another computer.
/// `$URL` says nothing, and `$PROD_URL` says enough.
pub(crate) fn is_elsewhere(address: &str) -> bool {
    match host(address) {
        Some(host) if host.contains('$') => is_live(host),
        Some(host) => !is_this_computer(host),
        None => false,
    }
}

/// Whether an address is surely one of this computer, or of a test.
pub(crate) fn is_here(address: &str) -> bool {
    match host(address) {
        Some(host) if host.contains('$') => {
            let name = host.to_ascii_lowercase();
            ["local", "test", "dev"].iter().any(|word| name.contains(word))
        }
        Some(host) => is_this_computer(host),
        None => true,
    }
}

/// Whether a name is that of what other people use: `production`,
/// `app.settings.prod`, `$STAGING_URL`.
pub(crate) fn is_live(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.contains("prod") || name.contains("staging") || name == "live"
}

/// The computer in `postgres://user:word@host:5432/app`, or a bare name.
/// `None` for a file and for a socket.
fn host(address: &str) -> Option<&str> {
    let rest = match address.split_once("://") {
        Some(("file" | "sqlite" | "sqlite3", _)) => return None,
        Some((_, rest)) => rest,
        None if address.starts_with(['/', '.']) || address.starts_with("file:") => return None,
        None => address,
    };
    let rest = rest.split(['/', '?', '#']).next().unwrap_or("");
    let rest = rest.rsplit('@').next().unwrap_or("");
    let host = match rest.strip_prefix('[') {
        Some(v6) => v6.split(']').next().unwrap_or(""),
        None if rest.starts_with('$') => rest,
        None => rest.split([':', ',']).next().unwrap_or(""),
    };
    (!host.is_empty()).then_some(host)
}

/// A name without a dot is a container's, or one that this computer gave.
fn is_this_computer(host: &str) -> bool {
    const HERE: [&str; 5] = [".localhost", ".local", ".test", "docker.internal", "0.0.0.0"];
    host == "::1"
        || !host.contains(['.', ':'])
        || host.starts_with("127.")
        || HERE.iter().any(|end| host.ends_with(end))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_database_is_here_or_elsewhere() {
        for here in [
            "postgresql://app:word@localhost:5432/app",
            "postgres://127.0.0.1/app",
            "postgres://db:5432/app?schema=public",
            "mysql://root@host.docker.internal/app",
            "prisma+postgres://localhost:51213/?api_key=x",
            "postgres://[::1]:5432/app",
            "postgresql:///app?host=/tmp",
            "file:./dev.db",
            "sqlite:///db.sqlite3",
            "127.0.0.1",
            "mysql",
            "$TEST_DATABASE_URL",
            "",
        ] {
            assert!(is_here(here) && !is_elsewhere(here), "{here}");
        }
        for far in [
            "postgresql://app:w@rd@db.abc.supabase.co:5432/postgres",
            "postgres://ep-cool-1.eu.aws.neon.tech/app",
            "mysql://10.0.0.4/app",
            "prisma+postgres://accelerate.prisma-data.net/?api_key=x",
            "db.example.com",
            "$PROD_DATABASE_URL",
            "postgres://app@$STAGING_HOST:5432/app",
        ] {
            assert!(is_elsewhere(far) && !is_here(far), "{far}");
        }
        assert!(!is_elsewhere("$DATABASE_URL") && !is_here("$DATABASE_URL"));
    }

    #[test]
    fn a_dotenv_tells_which_variables_point_elsewhere() {
        let text = "# DATABASE_URL=postgres://old.example.com/app\n\
                    DATABASE_URL=\"postgres://localhost/app\"\n\
                    export DIRECT_URL='postgres://db.example.com/app'\nNAME=example.com\n";
        assert_eq!(far_databases(text), ["DIRECT_URL"]);
        let again = "DB_HOST=db.example.com\nDB_HOST=127.0.0.1\n";
        assert!(far_databases(again).is_empty());
    }
}
