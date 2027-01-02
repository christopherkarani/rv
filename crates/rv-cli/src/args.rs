//! What can be typed after `rv`.

use std::ffi::OsString;
use std::path::PathBuf;

use clap::{Args, Parser, Subcommand, ValueEnum};

/// Guards the coding agents on this computer.
#[derive(Debug, Parser)]
#[command(name = rv_core::paths::COMMAND_NAME, version, disable_help_subcommand = true)]
pub(crate) struct Rv {
    #[command(subcommand)]
    pub(crate) command: Option<Command>,
}

/// The five everyday words come first.
#[derive(Debug, Subcommand)]
pub(crate) enum Command {
    /// Start Claude in its own box, on a copy of this project
    Claude(Agent),
    /// Start Codex in its own box
    Codex(Agent),
    /// Start OpenCode in its own box
    Opencode(Agent),
    /// Start Pi in its own box
    Pi(Agent),
    /// Start Antigravity in its own box
    Agy(Agent),
    /// Put back what the last command took away
    Undo {
        /// Which copy, from `rv undo --list`
        id: Option<String>,
        /// Show what can be put back
        #[arg(long)]
        list: bool,
        /// One JSON object per copy. Nothing is put back
        #[arg(long)]
        json: bool,
    },
    /// Why a command was stopped, or was not
    Why {
        /// Which one, from `rv log`. The last stop when left out
        id: Option<String>,
        /// Answer in JSON
        #[arg(long)]
        json: bool,
    },
    /// Keys an agent can use without seeing them
    Keys {
        #[command(subcommand)]
        action: Option<Keys>,
        /// One JSON object per key, never its value
        #[arg(long)]
        json: bool,
    },
    /// Servers every agent can use, such as Linear or Playwright
    Mcp {
        #[command(subcommand)]
        action: Option<Mcp>,
        /// One JSON object per server, never its key
        #[arg(long)]
        json: bool,
    },
    /// Watch the browser of the box in this folder, or take over
    Browser {
        #[command(subcommand)]
        action: Option<Browser>,
    },
    /// Set rv up, or repair it
    Setup {
        /// What install.sh says: it printed the first lines of the screen
        #[arg(long, hide = true)]
        installed: bool,
        /// Take what rv suggests, and ask nothing
        #[arg(long, short)]
        yes: bool,
        /// Gets the box in the background, for setup itself
        #[arg(long, hide = true)]
        get_box: bool,
    },
    /// Check that everything works
    Doctor {
        /// Answer in JSON
        #[arg(long)]
        json: bool,
    },
    /// Choose what else rv stops, such as Terraform or Kubernetes
    Protect {
        /// Names of rule packs to turn on, and `off` behind them to turn them
        /// off
        packs: Vec<String>,
        /// Turn them off instead
        #[arg(long)]
        off: bool,
    },
    /// What agents did, newest first
    Log {
        /// How many lines
        #[arg(short, default_value_t = 20)]
        n: usize,
        /// Every command on a line of its own
        #[arg(long)]
        all: bool,
        /// Only what was stopped
        #[arg(long)]
        stopped: bool,
        /// One JSON object per line
        #[arg(long)]
        json: bool,
    },
    /// Watch every agent at work in one window
    Term,
    /// What rv's Mac app asks of rv
    #[command(hide = true)]
    App {
        #[command(subcommand)]
        action: App,
    },
    /// Files from a box that rv kept aside
    Held {
        /// One JSON object per file. Nothing moves
        #[arg(long)]
        json: bool,
    },
    /// Every open box, and closing them
    #[command(name = "box", alias = "boxes")]
    Boxes {
        #[command(subcommand)]
        action: Option<Boxes>,
        /// One JSON object per box
        #[arg(long)]
        json: bool,
    },
    /// Ask rv about a command without running it
    Test {
        /// The command, in quotes
        command: String,
        /// Answer in JSON
        #[arg(long)]
        json: bool,
    },
    /// Run a program with your keys, without showing it their values
    Run {
        /// The program and its arguments
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        program: Vec<OsString>,
    },
    /// The anonymous counts that rv sends to its makers
    Analytics {
        /// on or off. Whether they are sent when left out
        #[arg(value_enum)]
        turn: Option<Turn>,
    },
    /// Get the newest rv, or go back to the one before
    #[command(alias = "update")]
    Upgrade {
        /// Go back to the version before this one
        #[arg(long, conflicts_with = "list")]
        undo: bool,
        /// The versions on this computer
        #[arg(long)]
        list: bool,
        /// What an rv asks another version of itself
        #[command(subcommand)]
        inner: Option<Inner>,
    },
    /// Take rv off this computer
    Uninstall,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub(crate) enum Turn {
    On,
    Off,
}

/// Between two versions of rv. A released rv speaks these to every later one,
/// so they only grow.
#[derive(Debug, Subcommand)]
pub(crate) enum Inner {
    /// Answers the calls on standard input, one JSON object a line, as this
    /// rv would with the settings in this folder
    #[command(hide = true)]
    Rehearse { root: PathBuf },
    /// Writes the hooks of these agents as this rv does, and asks each
    #[command(hide = true)]
    Settle { hosts: Vec<String> },
}

#[derive(Debug, Args)]
pub(crate) struct Agent {
    /// Passed on to the agent
    #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
    pub(crate) arguments: Vec<OsString>,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Keys {
    /// Add a key. rv asks for the value; it is never typed on the command line
    Add {
        /// stripe, ACME_API_KEY or .env. rv asks when it is left out
        name: Option<String>,
        /// Where it may go, such as api.stripe.com. Known names fill this in
        #[arg(long = "for")]
        site: Option<String>,
    },
    /// Put a new value in the place of a key
    #[command(aliases = ["set", "update", "rotate", "replace"])]
    Swap {
        /// Its name
        name: String,
    },
    /// Put a key on the clipboard for a minute
    Copy {
        /// Its name
        name: String,
    },
    /// Remove a key
    #[command(aliases = ["forget", "rm", "delete"])]
    Remove {
        /// Its name
        name: String,
    },
    /// The same as `rv keys`
    #[command(hide = true, alias = "ls")]
    List {
        /// One JSON object per key, never its value
        #[arg(long)]
        json: bool,
    },
    /// `STRIPE_SECRET_KEY`, or `stripe`: one key's page
    #[command(external_subcommand)]
    One(Vec<String>),
}

#[derive(Debug, Subcommand)]
pub(crate) enum Mcp {
    /// Add a server: its name, its address, or the command that starts it
    Add {
        /// What to call it
        #[arg(long)]
        name: Option<String>,
        /// linear, https://mcp.acme.com/mcp, or npx -y acme-mcp. More names add
        /// more servers. A list to pick from when left out
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        what: Vec<String>,
    },
    /// Take a server away from every agent
    #[command(aliases = ["rm", "delete", "forget"])]
    Remove {
        /// Its name
        name: Option<String>,
    },
    /// Sign in again, or repair what does not work
    #[command(aliases = ["connect", "login"])]
    Fix {
        /// Its name. Every server when left out
        name: Option<String>,
    },
    /// The same as `rv mcp`
    #[command(hide = true, alias = "ls")]
    List {
        /// One JSON object per server, never its key
        #[arg(long)]
        json: bool,
    },
    /// What an app starts to reach every server
    #[command(hide = true)]
    Serve { app: String },
    /// `linear`, `linear tools`, `linear agents`, `linear off codex`
    #[command(external_subcommand)]
    One(Vec<String>),
}

#[derive(Debug, Subcommand)]
pub(crate) enum Boxes {
    /// Close the box of this folder, or of the folder named
    #[command(aliases = ["end", "stop"])]
    Close {
        /// A project folder, such as ~/shop. This one when left out
        folder: Option<PathBuf>,
        /// Every open box
        #[arg(long, conflicts_with = "folder")]
        all: bool,
    },
    /// The same as `rv box`
    #[command(hide = true, alias = "ls")]
    List {
        /// One JSON object per box
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
pub(crate) enum App {
    /// What every agent does, one JSON line each time it changes
    Feed,
    /// The address of the browser of this project's box, for the app's window
    Browser,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Browser {
    /// Sign in to a website by hand, for the agents of this project
    Share {
        /// Its name, such as staging.shop.com
        site: Option<String>,
    },
    /// Sign out of a website, and delete the sign-in
    #[command(aliases = ["remove", "rm", "delete"])]
    Forget {
        /// Its name
        site: Option<String>,
    },
}

#[cfg(test)]
mod tests {
    use clap::CommandFactory as _;

    #[test]
    fn the_command_line_is_consistent() {
        super::Rv::command().debug_assert();
    }
}
