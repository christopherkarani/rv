//! `find`, and the commands it runs on what it finds.

use crate::Word;

/// Tests that pick out some files. Without one, `find` means everything.
const TESTS: [&str; 34] = [
    "-name",
    "-iname",
    "-path",
    "-ipath",
    "-wholename",
    "-iwholename",
    "-regex",
    "-iregex",
    "-newer",
    "-newermt",
    "-newerct",
    "-newerat",
    "-mtime",
    "-mmin",
    "-atime",
    "-amin",
    "-ctime",
    "-cmin",
    "-size",
    "-empty",
    "-lname",
    "-ilname",
    "-user",
    "-group",
    "-uid",
    "-gid",
    "-nouser",
    "-nogroup",
    "-perm",
    "-inum",
    "-samefile",
    "-links",
    "-xtype",
    "-used",
];

/// What `find` or `fd` finds, as words for the commands that follow: the
/// folders it starts in, or something below them (`build/…`) when a test
/// picks out some files.
#[must_use]
pub fn found(words: &[Word]) -> Vec<Word> {
    let is_fd = words.first().is_some_and(|w| w.text.contains("fd"));
    let args = words.get(1..).unwrap_or(&[]);
    let test_or_end = |w: &Word| w.text.starts_with(['-', '(', '!', ')', ',']);
    let mut starts: Vec<Word>;
    let picks;
    if is_fd {
        let end = args.iter().position(exec_word).unwrap_or(args.len());
        let valued = |w: &Word| {
            matches!(&*w.text, "-t" | "--type" | "-e" | "--extension" | "-E" | "--exclude" | "-d")
        };
        let mut plain = args.iter().take(end).enumerate().filter_map(|(at, w)| {
            let is_value = at.checked_sub(1).and_then(|at| args.get(at)).is_some_and(valued);
            (!is_value && !w.text.starts_with('-')).then_some(w)
        });
        let pattern = plain.next().map_or("", |w| w.text.as_str());
        picks = !matches!(pattern, "" | "." | ".*" | "*");
        starts = plain.cloned().collect();
    } else {
        // `find -L dir`, `find -H dir`.
        let skip =
            args.iter().take_while(|w| matches!(&*w.text, "-L" | "-H" | "-P" | "-E")).count();
        let rest = args.get(skip..).unwrap_or(&[]);
        starts = rest.iter().take_while(|w| !test_or_end(w)).cloned().collect();
        picks = picks_some(rest);
    }
    if starts.is_empty() {
        starts.push(Word::plain("."));
    }
    if picks {
        for start in &mut starts {
            start.text = format!("{}/…", start.text.trim_end_matches('/'));
            start.source.clone_from(&start.text);
        }
    }
    starts
}

/// Whether a test in front of the action picks out some files. One behind it
/// comes too late, and one behind `!` leaves out a few and takes the rest.
fn picks_some(args: &[Word]) -> bool {
    let end = args.iter().position(|w| w.text == "-delete" || exec_word(w)).unwrap_or(args.len());
    let text = |at: usize| args.get(at).map_or("", |w| w.text.as_str());
    (0..end).any(|at| {
        let is_test = TESTS.contains(&text(at))
            || text(at) == "-type" && !text(at + 1).contains(['f', 'd']);
        let left_out = at.checked_sub(1).is_some_and(|at| matches!(text(at), "!" | "-not"));
        let is_all = text(at + 1).chars().all(|c| "*./".contains(c));
        is_test && !left_out && !is_all
    })
}

/// The commands it runs for each match.
pub(crate) fn commands(words: &[Word]) -> Vec<Vec<Word>> {
    let mut commands = Vec::new();
    let mut rest = words;
    while let Some(at) = rest.iter().position(exec_word) {
        let command = rest.get(at + 1..).unwrap_or(&[]);
        let end =
            command.iter().position(|w| matches!(&*w.text, ";" | "+")).unwrap_or(command.len());
        let mut one = command.get(..end).unwrap_or(&[]).to_vec();
        if words.first().is_some_and(|w| w.text.contains("fd"))
            && !one.iter().any(|w| w.text.contains('{'))
        {
            one.push(Word::plain("{}"));
        }
        if !one.is_empty() {
            commands.push(filled_in(&one, "{}", &found(words)));
        }
        rest = command.get(end..).unwrap_or(&[]);
    }
    commands
}

fn exec_word(word: &Word) -> bool {
    matches!(
        &*word.text,
        "-exec" | "-execdir" | "-ok" | "-okdir" | "-x" | "--exec" | "-X" | "--exec-batch"
    )
}

/// The words with `mark` replaced: a word of its own by every value, a mark
/// inside a word by the first one.
pub(crate) fn filled_in(words: &[Word], mark: &str, values: &[Word]) -> Vec<Word> {
    let mut out = Vec::new();
    for word in words {
        if word.text == mark {
            out.extend(values.iter().cloned());
        } else if let Some(value) = values.first().filter(|_| word.text.contains(mark)) {
            let text = word.text.replace(mark, &value.text);
            let exact = word.exact && value.exact;
            out.push(Word { text, source: word.source.clone(), exact });
        } else {
            out.push(word.clone());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found_by(command: &str) -> Vec<String> {
        let words: Vec<Word> = command.split(' ').map(Word::plain).collect();
        found(&words).into_iter().map(|w| w.text).collect()
    }

    #[test]
    fn a_test_narrows_what_is_found() {
        assert_eq!(found_by("find -delete"), ["."]);
        assert_eq!(found_by("find . a -type f -delete"), [".", "a"]);
        assert_eq!(found_by("find . -name * -delete"), ["."]);
        assert_eq!(found_by("find . -delete -name x"), ["."]);
        assert_eq!(found_by("find . -not -name .env -delete"), ["."]);
        assert_eq!(found_by("find . -type d -empty -delete"), ["./…"]);
        assert_eq!(found_by("find . -name -delete -print"), ["./…"]);
        assert_eq!(found_by("find ~/ -name *.log -delete"), ["~/…"]);
        assert_eq!(found_by("fd -t d node_modules -x rm -rf"), ["./…"]);
        assert_eq!(found_by("fd . src -x rm -rf"), ["src"]);
    }

    #[test]
    fn commands_get_what_was_found() {
        let words: Vec<Word> =
            "find a b -exec rm {} ; -exec sh -c {}/x ;".split(' ').map(Word::plain).collect();
        let lines: Vec<String> = commands(&words)
            .iter()
            .map(|c| c.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" "))
            .collect();
        assert_eq!(lines, ["rm a b", "sh -c a/x"]);
    }
}
