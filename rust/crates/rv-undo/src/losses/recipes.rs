//! What `make` runs for a target. Only plain rules and plain variables are
//! read: a file that needs more is still in doubt when its target cleans up.

use std::collections::HashMap;

/// How many targets are followed, and how often a variable names another.
const MOST: usize = 32;
const DEEPEST: usize = 8;

/// The shell lines of these targets, of the first one when none is named, and
/// of all that they need. Also the names of the targets that were asked for.
pub(super) fn of(makefile: &str, words: &[&str]) -> (String, Vec<String>) {
    // A line that ends in `\\` goes on.
    let text = makefile.replace("\\\n\t", " ").replace("\\\n", " ");
    let mut variables: HashMap<&str, &str> = HashMap::new();
    let mut rules: Vec<(&str, &str, Vec<&str>)> = Vec::new();
    let mut open = false;
    for line in text.lines() {
        if let Some(recipe) = line.strip_prefix('\t') {
            if let Some((_, _, lines)) = rules.last_mut().filter(|_| open) {
                lines.push(recipe);
            }
            continue;
        }
        let line = line.split(" #").next().unwrap_or("").trim_end();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        open = false;
        let assigned = ["::=", ":=", "?=", "="].iter().find_map(|mark| line.split_once(mark));
        if let Some((name, value)) = assigned.filter(|(name, _)| !name.trim().contains([' ', ':']))
        {
            variables.insert(name.trim(), value.trim());
        } else if let Some((targets, needs)) = line.split_once(':') {
            let (needs, first) = needs.split_once(';').unwrap_or((needs, ""));
            rules.push((targets, needs.trim_start_matches(':'), vec![first]));
            open = true;
        }
    }
    // `make OUT=dist clean`
    let mut wanted: Vec<String> = Vec::new();
    for word in words {
        match word.split_once('=') {
            Some((name, value)) => _ = variables.insert(name, value),
            None => wanted.push((*word).to_owned()),
        }
    }
    if wanted.is_empty() {
        let first = rules.iter().flat_map(|(targets, ..)| targets.split_whitespace());
        wanted.extend(first.filter(|name| !name.starts_with('.')).take(1).map(str::to_owned));
    }
    let asked = wanted.clone();
    let mut lines = Vec::new();
    let mut at = 0;
    while let Some(target) = wanted.get(at).cloned().filter(|_| at < MOST) {
        at += 1;
        for (targets, needs, recipe) in &rules {
            let mut own = filled(targets, &variables, &target);
            own.push(' ');
            if !own.split_whitespace().any(|name| name == target) {
                continue;
            }
            for need in filled(needs, &variables, &target).split_whitespace() {
                if !wanted.iter().any(|name| name == need) {
                    wanted.push(need.to_owned());
                }
            }
            lines.extend(recipe.iter().map(|line| {
                let line = line.trim_start().trim_start_matches(['@', '-', '+']);
                filled(line, &variables, &target)
            }));
        }
    }
    (lines.join("\n"), asked)
}

/// A line with `$(NAME)`, `${NAME}` and `$@` filled in. `$$` is the shell's `$`,
/// and what this file does not say stays unknown to the reader too.
fn filled(line: &str, variables: &HashMap<&str, &str>, target: &str) -> String {
    let mut line = line.to_owned();
    for _ in 0..DEEPEST {
        let mut out = String::with_capacity(line.len());
        let mut rest = line.as_str();
        let mut changed = false;
        while let Some((before, after)) = rest.split_once('$') {
            out.push_str(before);
            let named = [('(', ')'), ('{', '}')]
                .into_iter()
                .find_map(|(open, close)| after.strip_prefix(open)?.split_once(close));
            rest = if let Some(after) = after.strip_prefix('$') {
                out.push_str("$$");
                after
            } else if let Some(after) = after.strip_prefix('@') {
                out.push_str(target);
                after
            } else if let Some((value, after)) =
                named.and_then(|(name, after)| Some((*variables.get(name)?, after)))
            {
                out.push_str(value);
                changed = true;
                after
            } else {
                out.push('$');
                after
            };
        }
        out.push_str(rest);
        line = out;
        if !changed {
            break;
        }
    }
    line.replace("$(RM)", "rm -f").replace("$(MAKE)", "make").replace("$$", "$")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_target_runs() {
        let makefile = "\
OUT := build
ALL = $(OUT) dist
all: $(OUT)/app
.PHONY: clean
clean: clean-more # tidy
\t@rm -rf $(ALL) \\
\t  src
\t-$(RM) *.o
clean-more:: ; rm $@.txt
\tfor f in *; do echo $$f; done
$(OUT)/app: main.c
\tcc -o $@ main.c
";
        let lines = |words: &[&str]| of(makefile, words).0.replace("\n\n", "\n");
        let clean = "\nrm -rf build dist    src\nrm -f *.o\nrm clean-more.txt\nfor f in *; do echo $f; done";
        assert_eq!(lines(&["clean"]), clean);
        assert_eq!(of(makefile, &["clean"]).1, ["clean"]);
        assert!(lines(&["clean", "OUT=out"]).contains("rm -rf out dist"));
        assert_eq!(lines(&[]).trim(), "cc -o build/app main.c");
        assert_eq!(lines(&["none"]), "");
        // Two that name each other.
        assert!(of("A = $(B)\nB = $(A)\nx: x\n\trm $(A)\n", &["x"]).0.contains("rm $"));
    }
}
