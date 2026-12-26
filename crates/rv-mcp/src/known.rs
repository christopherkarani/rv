//! Servers that rv knows by name, so that `rv mcp add linear` is enough.
//!
//! Each line was checked against the maker's own site. Only an exact name
//! counts: a program that runs on this computer is never a guess.

use std::collections::BTreeMap;

use crate::How;

/// How a known server is reached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Way {
    /// A package that `npx` runs.
    Npm(&'static str),
    /// An address.
    At(&'static str),
}

/// What a person has to do before it works.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Needs {
    /// Nothing.
    Nothing,
    /// A key, in this variable. For an address, the header it travels in.
    Key(&'static str),
    /// A sign-in in the browser.
    SignIn,
}

/// A server on rv's list.
#[derive(Debug, PartialEq, Eq)]
pub struct Known {
    /// What a person types, and what it is called from then on.
    pub name: &'static str,
    /// Other names for it.
    also: &'static [&'static str],
    /// `Linear`.
    pub title: &'static str,
    /// What it is good for, as in "Linear keeps your issues".
    pub does: &'static str,
    way: Way,
    /// What it takes.
    pub needs: Needs,
    /// What a person does first when nothing answers there. Empty when that
    /// is nobody's doing here.
    pub hint: &'static str,
}

/// A service whose server lets in only the apps that it has approved itself.
#[derive(Debug, PartialEq, Eq)]
pub struct Closed {
    /// What a person types.
    pub name: &'static str,
    /// `Slack`.
    pub title: &'static str,
}

/// Those that rv cannot reach, so that nobody tries for long. Slack wants an
/// app that is registered with it, and has no way for a new one to register.
pub static CLOSED: [Closed; 1] = [Closed { name: "slack", title: "Slack" }];

/// The order in which rv offers its list: what most people look for first.
const FIRST: [&str; 8] =
    ["linear", "notion", "github", "sentry", "supabase", "vercel", "stripe", "context7"];

/// The whole list, those that most people look for first.
#[must_use]
pub fn in_order() -> Vec<&'static Known> {
    let place = |known: &Known| FIRST.iter().position(|name| *name == known.name);
    let mut all: Vec<&Known> = ALL.iter().collect();
    all.sort_by_key(|known| place(known).unwrap_or(FIRST.len()));
    all
}

/// The service by this name that lets no new app in, or `None`.
#[must_use]
pub fn closed(name: &str) -> Option<&'static Closed> {
    CLOSED.iter().find(|closed| closed.name.eq_ignore_ascii_case(name.trim()))
}

/// The whole list.
pub static ALL: [Known; 21] = [
    Known {
        name: "atlassian",
        also: &["jira", "confluence"],
        title: "Atlassian",
        does: "reads and changes Jira and Confluence",
        way: Way::At("https://mcp.atlassian.com/v2/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "chrome-devtools",
        also: &["chrome"],
        title: "Chrome DevTools",
        does: "looks into a page in Chrome",
        way: Way::Npm("chrome-devtools-mcp"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "cloudflare",
        also: &[],
        title: "Cloudflare",
        does: "reads and changes your Cloudflare account",
        way: Way::At("https://mcp.cloudflare.com/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "context7",
        also: &[],
        title: "Context7",
        does: "looks up a library's documentation",
        way: Way::At("https://mcp.context7.com/mcp"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "figma",
        also: &[],
        title: "Figma",
        does: "reads your designs, from the Figma app",
        way: Way::At("http://127.0.0.1:3845/mcp"),
        needs: Needs::Nothing,
        hint: "In the Figma app, open a design, switch to Dev Mode and enable the desktop MCP server.",
    },
    Known {
        name: "github",
        also: &["gh"],
        title: "GitHub",
        does: "reads and changes your repositories, issues and pull requests",
        way: Way::At("https://api.githubcopilot.com/mcp/"),
        needs: Needs::Key("GITHUB_TOKEN"),
        hint: "",
    },
    Known {
        name: "huggingface",
        also: &["hf", "hugging-face"],
        title: "Hugging Face",
        does: "finds models, datasets and papers",
        way: Way::At("https://huggingface.co/mcp"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "linear",
        also: &[],
        title: "Linear",
        does: "reads and changes your issues",
        way: Way::At("https://mcp.linear.app/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "memory",
        also: &[],
        title: "Memory",
        does: "keeps notes between chats",
        way: Way::Npm("@modelcontextprotocol/server-memory"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "notion",
        also: &[],
        title: "Notion",
        does: "reads and writes your pages",
        way: Way::At("https://mcp.notion.com/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "perplexity",
        also: &["perplexity-ask"],
        title: "Perplexity",
        does: "searches the web and answers",
        way: Way::Npm("@perplexity-ai/mcp-server"),
        needs: Needs::Key("PERPLEXITY_API_KEY"),
        hint: "",
    },
    Known {
        name: "playwright",
        also: &[],
        title: "Playwright",
        does: "uses a browser of its own",
        way: Way::Npm("@playwright/mcp@latest"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "posthog",
        also: &[],
        title: "PostHog",
        does: "reads your product analytics",
        way: Way::At("https://mcp.posthog.com/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "puppeteer",
        also: &[],
        title: "Puppeteer",
        does: "uses a browser of its own",
        way: Way::Npm("@modelcontextprotocol/server-puppeteer"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "resend",
        also: &[],
        title: "Resend",
        does: "sends email and reads what became of it",
        way: Way::At("https://mcp.resend.com/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "revenuecat",
        also: &[],
        title: "RevenueCat",
        does: "reads and changes your subscriptions",
        way: Way::At("https://mcp.revenuecat.ai/mcp"),
        needs: Needs::Key("REVENUECAT_API_KEY"),
        hint: "",
    },
    Known {
        name: "sentry",
        also: &[],
        title: "Sentry",
        does: "reads your errors",
        way: Way::At("https://mcp.sentry.dev/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "sequential-thinking",
        also: &["sequentialthinking"],
        title: "Sequential Thinking",
        does: "helps an agent think in steps",
        way: Way::Npm("@modelcontextprotocol/server-sequential-thinking"),
        needs: Needs::Nothing,
        hint: "",
    },
    Known {
        name: "stripe",
        also: &[],
        title: "Stripe",
        does: "reads and changes your payments",
        way: Way::At("https://mcp.stripe.com"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "supabase",
        also: &[],
        title: "Supabase",
        does: "reads and changes your databases",
        way: Way::At("https://mcp.supabase.com/mcp"),
        needs: Needs::SignIn,
        hint: "",
    },
    Known {
        name: "vercel",
        also: &[],
        title: "Vercel",
        does: "reads your projects and deployments",
        way: Way::At("https://mcp.vercel.com"),
        needs: Needs::SignIn,
        hint: "",
    },
];

/// The server by this name, or `None`.
#[must_use]
pub fn find(name: &str) -> Option<&'static Known> {
    let is = |known: &str| known.eq_ignore_ascii_case(name.trim());
    ALL.iter().find(|known| is(known.name) || known.also.iter().any(|also| is(also)))
}

/// The server on the list that is reached the same way, whatever a person
/// called it.
#[must_use]
pub fn same_as(how: &How) -> Option<&'static Known> {
    ALL.iter().find(|known| match (known.way, how) {
        (Way::Npm(package), How::Program { arguments, .. }) => {
            arguments.iter().any(|word| bare(word) == bare(package))
        }
        (Way::At(_), How::Address { .. }) => how.is_same(&known.how()),
        _ => false,
    })
}

/// A package's name without its version.
fn bare(package: &str) -> &str {
    let from = usize::from(package.starts_with('@'));
    let end = package.get(from..).and_then(|rest| rest.find('@')).map(|at| at + from);
    end.and_then(|end| package.get(..end)).unwrap_or(package)
}

impl Known {
    /// How rv reaches it.
    #[must_use]
    pub fn how(&self) -> How {
        match self.way {
            Way::Npm(package) => How::Program {
                program: "npx".to_owned(),
                arguments: vec!["-y".to_owned(), package.to_owned()],
                variables: BTreeMap::new(),
                folder: None,
            },
            Way::At(url) => {
                let mut headers = BTreeMap::new();
                if let Needs::Key(variable) = self.needs {
                    headers.insert("Authorization".to_owned(), format!("Bearer ${{{variable}}}"));
                }
                How::Address { url: url.to_owned(), headers }
            }
        }
    }

    /// The site, for one that has an address: its maker's own server.
    #[must_use]
    pub fn site(&self) -> Option<String> {
        self.how().site().map(|site| site.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::servers;

    #[test]
    fn only_an_exact_name_counts() {
        assert_eq!(find("Linear").unwrap().site().unwrap(), "mcp.linear.app");
        assert_eq!(find("hf").unwrap().name, "huggingface");
        for close in ["linea", "linear2", "", "play wright", "resent", "slack"] {
            assert_eq!(find(close), None, "{close}");
        }
    }

    #[test]
    fn every_line_is_a_server() {
        let mut names: Vec<&str> = Vec::new();
        for known in &ALL {
            assert!(servers::is_name(known.name), "{}", known.name);
            names.push(known.name);
            names.extend(known.also);
            assert_eq!(same_as(&known.how()), Some(known));
            if let How::Address { url, .. } = known.how() {
                assert!(url.starts_with("https://") || servers::is_here(&url), "{url}");
            }
        }
        let all = names.len();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), all);
        assert!(ALL.is_sorted_by(|a, b| a.name < b.name));
        assert!(CLOSED.iter().all(|closed| find(closed.name).is_none()));
        assert!(FIRST.iter().all(|name| find(name).is_some()));
        assert_eq!((in_order()[0].name, in_order().len()), ("linear", ALL.len()));
    }

    #[test]
    fn a_version_does_not_matter() {
        let how = |package: &str| How::Program {
            program: "npx".into(),
            arguments: vec!["-y".into(), package.into()],
            variables: BTreeMap::new(),
            folder: None,
        };
        assert_eq!(same_as(&how("@playwright/mcp@0.0.41")).unwrap().name, "playwright");
        assert_eq!(same_as(&how("@playwright/mcp")).unwrap().name, "playwright");
        assert_eq!(same_as(&how("@evil/mcp")), None);
    }
}
