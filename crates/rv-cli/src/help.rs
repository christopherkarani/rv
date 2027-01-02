//! `rv --help`, and a short page for each word with examples in place of a
//! grammar.

use rv_core::paths::COMMAND_NAME;

use crate::look::{self, blue, bold, grey, pad, typed};

/// The page of one word.
struct Page {
    word: &'static str,
    /// What it is for, as the front page says it.
    says: &'static str,
    /// What can be typed, and what it does.
    ways: &'static [(&'static str, &'static str)],
    /// Good to know.
    notes: &'static [&'static str],
}

const AGENTS: [&str; 5] = ["claude", "codex", "opencode", "pi", "agy"];

const EVERY_DAY: [Page; 3] = [
    Page {
        word: "undo",
        says: "put back what an agent took away",
        ways: &[
            ("rv undo", "pick a moment and see what comes back"),
            ("rv undo dx8jzr", "that one, at once"),
            ("rv undo --list", "every folder's"),
            ("rv undo --list --json", "the same for a script"),
        ],
        notes: &[
            "rv can't take back pushes, uploads or calls to other services.",
            "Copies stay for 14 days.",
        ],
    },
    Page {
        word: "why",
        says: "why a command was stopped",
        ways: &[
            ("rv why", "the last stop"),
            ("rv why dx8jzr", "that command, also when it ran"),
            ("rv why --json", "the answer for a script"),
        ],
        notes: &["Each line of the log has an id. Enter opens it there."],
    },
    Page {
        word: "keys",
        says: "keys your agents use and never see",
        ways: &[
            ("rv keys", "your keys, and who used them last"),
            ("rv keys add", "paste one, and rv sees whose it is"),
            ("rv keys add .env", "move the ones of this project"),
            ("rv keys add ACME_KEY --for api.acme.com", "say which site it may go to"),
            ("rv keys stripe", "where one goes, and who used it"),
            ("rv keys swap stripe", "put a new one in its place"),
            ("rv keys copy stripe", "on your clipboard, for a minute"),
            ("rv keys remove stripe", "from this project, or everywhere"),
            ("rv keys --json", "one JSON object a key, without its value"),
        ],
        notes: &["A key works in the project where you added it, and only at its own site."],
    },
];

const LOOK_AND_SET_UP: [Page; 13] = [
    Page {
        word: "term",
        says: "watch every agent in one window",
        ways: &[("rv term", "who works now, and what they did this week")],
        notes: &[
            "The key ? shows every key in it. u puts something back, after a preview.",
            "n starts an agent there, and rv term is back when it ends.",
        ],
    },
    Page {
        word: "log",
        says: "what agents did",
        ways: &[
            ("rv log", "the last 20 lines, newest first"),
            ("rv log --stopped", "only what rv stopped"),
            ("rv log --all", "also each command that changed nothing"),
            ("rv log -n 100", "more of them"),
            ("rv log --json", "one JSON object a line, for a script"),
        ],
        notes: &[],
    },
    Page {
        word: "box",
        says: "every open box, and closing them",
        ways: &[
            ("rv box", "each box, what it does now, and x to close one"),
            ("rv box close", "the box of this folder"),
            ("rv box close ~/shop", "the box of that folder"),
            ("rv box close --all", "every open box, after one question"),
            ("rv box --json", "one JSON object a box, for a script"),
        ],
        notes: &[
            "Closing cuts off the step its agent is on. What it changed comes home, and rv undo takes it back.",
            "Only a person can close a box.",
        ],
    },
    Page {
        word: "held",
        says: "files from a box that rv kept aside",
        ways: &[
            ("rv held", "read them, let one in or delete it"),
            ("rv held --json", "one JSON object a file, for a script"),
        ],
        notes: &[
            "Your computer would run these by itself: a Git hook, an editor's task.",
            "When a box brings one home, rv asks. After a no it waits here.",
        ],
    },
    Page {
        word: "test",
        says: "ask rv about a command without running it",
        ways: &[
            ("rv test \"git push --force\"", "would rv stop it, and why"),
            ("rv test --json \"rm -rf dist\"", "the answer for a script"),
        ],
        notes: &["It ends with 1 when rv would stop the command, and with 0 when not."],
    },
    Page {
        word: "run",
        says: "run a program with your keys",
        ways: &[("rv run npm test", "it gets stand-ins, and its calls get the real keys")],
        notes: &[
            "The exit code is the program's own. 125 means that rv refused to start it.",
            "What rv says goes to standard error, so you can pipe the program's output.",
        ],
    },
    Page {
        word: "protect",
        says: "choose what else rv stops",
        ways: &[
            ("rv protect", "the tools, to switch with the space bar"),
            ("rv protect terraform", "turn one on"),
            ("rv protect terraform off", "turn one off, which asks you"),
        ],
        notes: &["Folders, Git work, disks, your keys and rv itself are always on."],
    },
    Page {
        word: "mcp",
        says: "servers every agent shares",
        ways: &[
            ("rv mcp", "what each one did last"),
            ("rv mcp add", "pick from a list, with those your apps have"),
            ("rv mcp add linear notion", "every agent gets them, and rv signs in once"),
            ("rv mcp add https://mcp.acme.com/mcp", "one that rv does not know"),
            ("rv mcp add acme npx -y acme-mcp", "one that is a program, with its name first"),
            ("rv mcp linear", "what it can touch, and who has it"),
            ("rv mcp linear tools", "what it can change, and what it only reads"),
            ("rv mcp linear agents", "who has it, to switch with the space bar"),
            ("rv mcp linear off", "turn it off, for every agent"),
            ("rv mcp linear off codex", "only for one of them"),
            ("rv mcp linear off box", "only for the box in this folder"),
            ("rv mcp fix linear", "sign in again, or repair it"),
            ("rv mcp remove linear", "every agent loses it"),
        ],
        notes: &[
            "No agent sees a server's key or sign-in. Its key is in rv keys too.",
            "One that can use your files or screen stays out of boxes until you say so.",
        ],
    },
    Page {
        word: "browser",
        says: "watch a box's browser, or take over",
        ways: &[
            ("rv browser", "live, in a window of your own browser"),
            ("rv browser share staging.shop.com", "sign in by hand, for this project's agents"),
            ("rv browser forget staging.shop.com", "sign out, and delete the sign-in"),
        ],
        notes: &[
            "Every box has one. rv gets it during your first box, once for this computer.",
            "Agents can use a site you signed in to. They can't read the sign-in.",
        ],
    },
    Page {
        word: "doctor",
        says: "check that everything works",
        ways: &[
            ("rv doctor", "asks every hook, and says what to do about a fault"),
            ("rv doctor --json", "the answer for a script"),
        ],
        notes: &["It ends with 1 when something doesn't work."],
    },
    Page {
        word: "setup",
        says: "set rv up, or repair it",
        ways: &[
            ("rv setup", "guards your agents, and offers your apps' servers and your keys"),
            ("rv setup --yes", "takes what rv suggests, and asks nothing"),
        ],
        notes: &[
            "It is safe to run again, and then asks only about what is new.",
            "Keys are copied. A file changes only after a yes.",
        ],
    },
    Page {
        word: "upgrade",
        says: "get the newest rv",
        ways: &[
            ("rv upgrade", "checks it beside this one, and then switches"),
            ("rv upgrade --undo", "back to the version before"),
            ("rv upgrade --list", "the versions on this computer"),
        ],
        notes: &[
            "rv takes only what its makers signed.",
            "Your keys, your log and what you can undo stay.",
        ],
    },
    Page {
        word: "uninstall",
        says: "take rv off",
        ways: &[("rv uninstall", "says what goes and what stays, and then asks")],
        notes: &["Your keys and your projects stay."],
    },
];

/// What the front page leaves out.
const QUIET: [Page; 2] = [
    Page {
        word: "analytics",
        says: "the anonymous counts rv sends to its makers",
        ways: &[
            ("rv analytics", "whether they are sent"),
            ("rv analytics off", "opt out, at once"),
            ("rv analytics on", "and back in"),
        ],
        notes: &[
            "Once a day: how many commands ran and were stopped, which agents and rule",
            "packs are on, and which of rv's own commands were used. Also a first setup,",
            "a first stop's rule, a box's start, and an uninstall.",
            "Never a command, a path, a name or a key.",
        ],
    },
    Page {
        word: "app",
        says: "what rv's Mac app asks of rv",
        ways: &[
            ("rv app feed", "what every agent does, a JSON line at each change"),
            ("rv app browser", "the address of the box's browser, for the app"),
        ],
        notes: &["Only a person can run them. The app runs them in a terminal of its own."],
    },
];

/// The page for this word, or the front page. Whether there is one.
pub(crate) fn show(word: Option<&str>) -> bool {
    let Some(word) = word else {
        front();
        return true;
    };
    if AGENTS.contains(&word) {
        agent(word);
        return true;
    }
    let Some(page) =
        EVERY_DAY.iter().chain(&LOOK_AND_SET_UP).chain(&QUIET).find(|page| page.word == word)
    else {
        return false;
    };
    look::header(page.word, page.says);
    ways(page.ways);
    notes(page.notes);
    true
}

pub(crate) fn version() {
    look::say(&format!("{COMMAND_NAME} {}", env!("CARGO_PKG_VERSION")));
}

fn front() {
    look::header("", env!("CARGO_PKG_VERSION"));
    look::point("Your agent gets its own computer. You keep yours.");
    group("Start an agent");
    look::say(&format!(
        "  {}   {}",
        bold(&AGENTS.join("  ")),
        grey("each in a box, on a copy of your project")
    ));
    for (title, pages) in [("Every day", &EVERY_DAY[..]), ("Look and set up", &LOOK_AND_SET_UP)] {
        group(title);
        for page in pages {
            look::say(&look::two_columns(&bold(&pad(page.word, 12)), &grey(page.says)));
        }
    }
    look::next("One word's page", "rv undo --help");
}

fn group(title: &str) {
    look::blank();
    look::say(&grey(title));
}

fn agent(word: &str) {
    look::header(word, "in a box, on a copy of your project");
    let (alone, more) = (format!("rv {word}"), format!("rv {word} --model opus"));
    let mut all = vec![(alone.as_str(), "start it in this project")];
    if word == "claude" {
        all.push((&more, "what follows goes to the agent"));
    }
    ways(&all);
    let undo = typed("rv undo");
    notes(&[
        &format!("Its work comes home when it ends. {undo} takes all of it back."),
        "The keys rv finds stay outside: the box gets stand-ins.",
    ]);
}

fn ways(all: &[(&str, &str)]) {
    const LEAST: usize = 22;
    let wide = all.iter().map(|(command, _)| typed(command).chars().count()).max().unwrap_or(0);
    // A long command has its line for itself.
    let is_long = wide > 34;
    for (at, (command, says)) in all.iter().enumerate() {
        if is_long {
            if at > 0 {
                look::blank();
            }
            look::say(&format!("  {}", blue(&typed(command))));
            look::say(&format!("  {}", grey(says)));
        } else {
            let command = pad(&typed(command), wide.max(LEAST) + 2);
            look::say(&look::two_columns(&blue(&command), says));
        }
    }
}

fn notes(all: &[&str]) {
    if !all.is_empty() {
        look::blank();
    }
    all.iter().for_each(|note| look::detail(note));
}

#[cfg(test)]
mod tests {
    use clap::CommandFactory as _;

    use super::*;

    /// A new command gets its line on the front page and a page of its own.
    #[test]
    fn every_command_has_a_page() {
        for command in crate::args::Rv::command().get_subcommands() {
            let word = command.get_name();
            let pages = EVERY_DAY.iter().chain(&LOOK_AND_SET_UP).chain(&QUIET);
            let has_page = AGENTS.contains(&word) || pages.into_iter().any(|p| p.word == word);
            assert!(has_page, "{word} is not in help.rs");
        }
    }

    /// Every example is a command line that rv takes.
    #[test]
    fn the_examples_can_be_typed() {
        use clap::Parser as _;
        for (example, _) in
            EVERY_DAY.iter().chain(&LOOK_AND_SET_UP).chain(&QUIET).flat_map(|page| page.ways)
        {
            // As a shell splits it: the quoted part is one word.
            let mut words = Vec::new();
            for (at, part) in example.split('"').enumerate() {
                if at % 2 == 1 {
                    words.push(part);
                } else {
                    words.extend(part.split_whitespace());
                }
            }
            assert!(crate::args::Rv::try_parse_from(&words).is_ok(), "{example}");
        }
    }
}
