//! `replace(` in a program: one word for two things.
//!
//! `os.replace(a, b)` and `Path(a).replace(b)` move a file over another.
//! `text.replace("a", "b")` changes a text, and scripts that only read are
//! full of it.

/// Whether a program may move a file with `replace(`. Only what can be
/// nothing but a text's counts as harmless.
pub(super) fn may_move(program: &str, code: &str) -> bool {
    if !code.contains(CALL) {
        return false;
    }
    let name = program.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    match name {
        // Nothing there moves a file by this name.
        "node" | "bun" | "deno" | "tsx" => false,
        "python" | "pypy" => {
            has_os_at_hand(code)
                || code.match_indices(CALL).any(|(at, _)| {
                    let (before, after) = (code.get(..at), code.get(at + CALL.len()..));
                    !before.zip(after).is_some_and(|(before, after)| is_of_a_text(before, after))
                })
        }
        _ => true,
    }
}

const CALL: &str = "replace(";

/// `line.replace(HOME, "~")`: a method, and two arguments or three. That of a
/// path takes one; `Path.replace(a, b)` names the class.
fn is_of_a_text(before: &str, after: &str) -> bool {
    let Some(owner) = before.strip_suffix('.') else { return false };
    let is_name = |c: char| c.is_alphanumeric() || c == '_';
    let owner = owner.rsplit(|c| !is_name(c)).next().unwrap_or("");
    !owner.starts_with(char::is_uppercase)
        && arguments(after).is_some_and(|all| {
            matches!(all.len(), 2 | 3) && all.iter().all(|one| !one.starts_with('*'))
        })
}

/// The arguments of a call, from behind its bracket. `None` when it does not
/// end.
fn arguments(code: &str) -> Option<Vec<&str>> {
    let (mut all, mut depth, mut from) = (Vec::new(), 0, 0);
    let mut chars = code.char_indices();
    while let Some((at, c)) = chars.next() {
        match c {
            '\'' | '"' => loop {
                match chars.next()?.1 {
                    '\\' => _ = chars.next(),
                    end if end == c => break,
                    _ => {}
                }
            },
            '(' | '[' | '{' => depth += 1,
            ')' if depth == 0 => {
                all.push(code.get(from..at)?.trim());
                all.retain(|one| !one.is_empty());
                return Some(all);
            }
            ')' | ']' | '}' => depth -= 1,
            ',' if depth == 0 => {
                all.push(code.get(from..at)?.trim());
                from = at + 1;
            }
            // A comment may hold anything.
            '#' => return None,
            _ => {}
        }
    }
    None
}

/// Whether the module with the other `replace` may go by another name:
/// `import os as o`, `m = os`, `sys.modules["os"]`.
fn has_os_at_hand(code: &str) -> bool {
    let is_name = |c: char| c.is_alphanumeric() || c == '_';
    ["os", "posix"].iter().any(|module| {
        code.match_indices(module).any(|(at, _)| {
            let before = code.get(..at).unwrap_or("");
            let after = code.get(at + module.len()..).unwrap_or("");
            if before.ends_with(is_name) || after.starts_with(is_name) {
                return false;
            }
            let line = before.rsplit(['\n', ';']).next().unwrap_or("").trim_start();
            let rest = after.split(['\n', ';']).next().unwrap_or("");
            let is_import = (line.starts_with("import ") || line.starts_with("from "))
                && !rest.split_whitespace().any(|word| word == "as");
            let is_part = after
                .strip_prefix('.')
                .is_some_and(|part| part.starts_with(is_name) && !part.starts_with(CALL));
            !is_import && !is_part
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_text_changes_no_file() {
        for code in [
            "import os\nprint(c.replace(os.path.expanduser('~'), '~'))",
            "import json, os, sys\nh = os.environ['HOME']\nprint(c.replace(h, \"~\", 1))",
            "print(open(f).read().replace('\\n', ' ').replace(\"a,b\", \"(\"))",
            "print(x[0].replace(f(a, b), g(c)))",
        ] {
            assert!(!may_move("python3", code), "{code}");
        }
        assert!(!may_move("node", "console.log(a.replace(/x/, ''))"));
        assert!(!may_move("python3", "print(1)"));
    }

    #[test]
    fn whatever_else_it_may_be_counts() {
        for code in [
            "import os; os.replace('a', 'b')",
            "import os as o; o.replace('a', 'b')",
            "import os, sys as s\no = os\no.replace('a', 'b')",
            "from os import replace\nreplace('a', 'b')",
            "from os import *\nreplace('a', 'b')",
            "import sys\nsys.modules['os'].replace('a', 'b')",
            "__import__('os').replace('a', 'b')",
            "import posix; posix.replace('a', 'b')",
            "import shutil; shutil.os.replace('a', 'b')",
            "from pathlib import Path; Path('a').replace('b')",
            "from pathlib import Path; Path.replace(Path('a'), 'b')",
            "import pathlib; pathlib.PosixPath.replace(p, 'b')",
            "p.replace(*('a', 'b'))",
            "p.replace('b',)",
            "p.replace('b' # , 'c')\n)",
            "p.replace('b'",
            "print(x.replace('a', 'b')); p.replace('b')",
        ] {
            assert!(may_move("python3.12", code), "{code}");
        }
        assert!(may_move("ruby", "a.replace('b', 'c')"));
    }
}
