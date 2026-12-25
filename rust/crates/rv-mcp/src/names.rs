//! What agents see a server's tools under.
//!
//! All servers sit behind one entry, so a tool is called `linear__list_issues`.
//! Apps put more in front of it and allow 60 to 64 letters in all.

use sha2::{Digest as _, Sha256};

/// Between the server's name and the tool's.
pub const BETWEEN: &str = "__";

/// The longest name that still fits every app.
const LONGEST: usize = 52;

/// The name of a server's tool or prompt, as agents see it. The same every
/// time, and different for two tools.
#[must_use]
pub fn shown(server: &str, tool: &str) -> String {
    let fits = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-');
    let plain: String = tool.chars().map(|c| if fits(c) { c } else { '_' }).collect();
    let whole = format!("{server}{BETWEEN}{plain}");
    if plain == tool && whole.len() <= LONGEST {
        return whole;
    }
    // What was cut off or changed still makes a difference.
    let digest = Sha256::digest(format!("{server}{BETWEEN}{tool}"));
    let mark: String = digest.iter().take(3).map(|byte| format!("{byte:02x}")).collect();
    let start = whole.get(..whole.len().min(LONGEST - mark.len() - 1)).unwrap_or(&whole);
    format!("{}_{mark}", start.trim_end_matches('_'))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_says_whose_tool_it_is() {
        assert_eq!(shown("linear", "list_issues"), "linear__list_issues");
        assert_eq!(shown("chrome-devtools", "take_screenshot"), "chrome-devtools__take_screenshot");
    }

    #[test]
    fn long_and_odd_names_fit_and_stay_apart() {
        let long = "x".repeat(80);
        let (a, b) = (shown("github", &format!("{long}a")), shown("github", &format!("{long}b")));
        assert!(a.len() == LONGEST && b.len() == LONGEST && a != b, "{a} {b}");
        assert_eq!(a, shown("github", &format!("{long}a")));
        let (a, b) = (shown("s", "read.file"), shown("s", "read/file"));
        assert!(a.starts_with("s__read_file_") && a != b, "{a} {b}");
        assert_ne!(shown("s", "read_file"), a);
        for name in ["größe", "", " "] {
            let shown = shown("s", name);
            assert!(shown.starts_with("s_") && shown.is_ascii() && shown.len() <= LONGEST);
        }
    }
}
