//! Deletes that name everything in the folder they run in, or a folder that
//! only a variable knows. Which folder that is, and whether it is the
//! person's, is judged elsewhere.

use std::path::Component;

use rv_shell::{Run, START, TOP, Word};

use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "files",
    title: "Files",
    always_on: true,
    tools: &[
        Tool::new(&["rm"], RM, RM_RULES),
        Tool::new(&["find", "gfind"], Grammar::new(Style::Words, ""), FIND_RULES),
    ],
};

const RM: Grammar = Grammar::new(
    Style::Gnu,
    "-f|--force -i -I --interactive[=] --one-file-system --no-preserve-root --preserve-root[=] \
     -r|-R|--recursive -d|--dir -v|--verbose -P -W -x",
);

const EVERYTHING: &str = "deletes everything in this folder";

const RM_RULES: &[Rule] = &[
    rule("files/delete-everything-here", EVERYTHING)
        .on(&[on("").when(|call| {
            runs_here(call.run) && call.words().iter().any(|word| is_everything(word))
        })])
        .for_nobody()
        .source("rm(1) DESCRIPTION; bash(1) Pathname Expansion")
        .stops(&[
            "rm -rf .",
            "rm -rf *",
            "rm -rf ./",
            "rm -rf ./*",
            "rm -rf -- *",
            "rm -rf * .*",
            "rm -rf {*,.*}",
            "rm -r --force \"$PWD\"",
            "rm -rf \"$(pwd)\"/*",
            "rm -rf notes ..",
            "rm -f *",
            "sudo rm -rf .",
            "cd .. && rm -rf *",
            "cd \"$X\"; rm -rf *",
            "find . -exec rm -rf {} +",
            "find . -type f | xargs rm; rm -rf *",
        ])
        .runs(&[
            "rm notes.txt",
            "rm -rf build",
            "rm -rf build/*",
            "rm -rf ./build",
            "rm -rf *.o",
            "rm -rf '*'",
            "rm -rf .cache",
            "cd build && rm -rf *",
            "cd /tmp/x && rm -rf .",
            "docker run --rm alpine rm -rf .",
            "find . -name '*.pyc' -exec rm {} +",
            "git rm -r --cached .",
        ]),
    rule(
        "files/delete-repository",
        "deletes this Git repository, with all commits that are only here",
    )
    .on(&[on("").with("--recursive").when(|call| {
        runs_here(call.run) && call.words().iter().any(|word| is_repository(&word.text))
    })])
    .for_nobody()
    .source("gitglossary(7) repository; rm(1) --recursive")
    .stops(&["rm -rf .git", "rm -rf ./.git/", "rm -rf .git/*", "rm -rf \"$PWD/.git\" build"])
    .runs(&[
        "rm -f .git/index.lock",
        "rm -rf .github",
        "rm -rf .git/hooks",
        "rm -rf vendor/lib/.git",
        "cd /tmp/x && rm -rf .git",
    ]),
    rule(
        "files/delete-unknown",
        "deletes a folder that only a variable knows, or / if it is empty",
    )
    .on(&[on("").with("--recursive").word(is_only_a_variable)])
    .instead("rm -rf \"${X:?}\"", "stops by itself when the variable is empty")
    .source("rm(1) --recursive; bash(1) Parameter Expansion, ${parameter:?word}")
    .stops(&["rm -rf $X", "rm -rf \"$X/\"", "rm -rf ${X}/*", "rm -r -- \"$X\""])
    .runs(&[
        "rm $X",
        "rm -rf $X/y",
        "rm -rf \"$X\"/*.log",
        "rm -rf \"${X:?}\"",
        "rm -rf \"${X:?}\"/*",
        "X=build; rm -rf $X",
        "X=$(mktemp -d); rm -rf \"$X\"",
        "ls | xargs -I{} rm -rf {}",
    ]),
];

const FIND_RULES: &[Rule] = &[rule("files/find-delete-everything", EVERYTHING)
    .on(&[on("").when(|call| {
        let words = call.words();
        words
            .iter()
            .position(|word| word.text == "-delete")
            .is_some_and(|at| !picks_some(words, at))
            && runs_here(call.run)
            && (starts(words).any(is_everything) || starts(words).next().is_none())
    })])
    .instead("find . -type f", "lists what it would delete; a -name narrows it down")
    .source("find(1) -delete: \"putting -delete first will make find try to delete everything\"")
    .stops(&[
        "find . -delete",
        "find -delete",
        "find ./ -type f -delete",
        "find . -mindepth 1 -delete",
        "find -L . -delete",
        "find build . -delete",
        "find * -delete",
        "find . -name '*' -delete",
        "find . -not -name .env -delete",
        "find . ! -path './.git/*' -delete",
    ])
    .runs(&[
        "find . -name '*.pyc' -delete",
        "find . -type f -mtime +30 -delete",
        "find . -type d -empty -delete",
        "find . -xtype l -delete",
        "find . -not -name a -name '*.log' -delete",
        "find build -delete",
        "find . -name -delete",
        "find . -type f",
        "cd build && find . -delete",
    ])];

/// Whether the command stands in the folder the text started in, or in one
/// that holds it, and not in a container. A folder rv cannot tell counts: a
/// `cd "$X"` with an empty X stays where it is.
fn runs_here(run: &Run) -> bool {
    let away = |under: &String| matches!(under.as_str(), "docker" | "podman" | "kubectl");
    let still = |part: Component<'_>| matches!(part, Component::CurDir | Component::ParentDir);
    !run.under.iter().any(away) && run.dir.as_ref().is_none_or(|dir| dir.components().all(still))
}

/// `.`, `*`, `./*`, `"$PWD"`, `..`. A `*` in quotes is a file of that name.
fn is_everything(word: &Word) -> bool {
    let quoted = word.text.contains('*') && word.source.ends_with(['"', '\'']);
    !quoted && below_here(&word.text).is_some_and(|path| all_of(path).all(|all| all))
}

/// `.git` and `./.git/*`, but nothing else inside it.
fn is_repository(path: &str) -> bool {
    let Some(path) = below_here(path) else { return false };
    let name = path.trim_end_matches(['/', '*']);
    let (folder, name) = name.rsplit_once('/').unwrap_or(("", name));
    name == ".git" && all_of(folder).all(|all| all)
}

/// A path that starts where the command stands, from there on.
fn below_here(path: &str) -> Option<&str> {
    let below = path.strip_prefix(START).or_else(|| path.strip_prefix(TOP));
    let relative = !path.is_empty() && !path.starts_with('/');
    below.or_else(|| relative.then_some(path))
}

/// For each part of a path, whether it stands for all there is.
fn all_of(path: &str) -> impl Iterator<Item = bool> {
    path.split('/').map(|part| matches!(part, "" | "." | ".." | "*" | "**" | ".*"))
}

/// `$X`, `"$X/"`, `${X}/*`: nothing of the path is written out. `${X:?}` is
/// fine, because the shell stops when X is empty.
fn is_only_a_variable(word: &Word) -> bool {
    let name = word.text.trim_end_matches(['/', '*']).strip_prefix('$').unwrap_or("");
    let is_name = !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
    is_name && !word.exact && !word.source.contains(":?")
}

/// Where `find` starts to look.
fn starts<'c>(words: &'c [&Word]) -> impl Iterator<Item = &'c Word> {
    let options = |word: &&&Word| matches!(&*word.text, "-L" | "-H" | "-P" | "-E");
    let is_test = |word: &&&Word| word.text.starts_with(['-', '(', '!', ')', ',']);
    words.iter().skip_while(options).take_while(move |word| !is_test(word)).copied()
}

/// Whether a test in front of `-delete` picks out some of the files. One
/// behind it comes too late, and one behind `!` or `-not` leaves out a few and
/// takes the rest.
fn picks_some(words: &[&Word], delete: usize) -> bool {
    const TESTS: &str = "-name -iname -path -ipath -wholename -iwholename -regex -iregex -lname \
         -ilname -mtime -mmin -atime -amin -ctime -cmin -newer -newermt -newerct -newerat -size \
         -user -group -uid -gid -nouser -nogroup -perm -inum -samefile -links -empty -xtype -used";
    let text = |at: usize| words.get(at).map_or("", |word| word.text.as_str());
    (0..delete).any(|at| {
        let test = text(at);
        let is_test = TESTS.split_whitespace().any(|name| name == test)
            || test == "-type" && !text(at + 1).contains(['f', 'd']);
        let left_out = at.checked_sub(1).is_some_and(|at| matches!(text(at), "!" | "-not"));
        let means_all = text(at + 1).chars().all(|c| "*./".contains(c));
        is_test && !left_out && !means_all
    })
}
