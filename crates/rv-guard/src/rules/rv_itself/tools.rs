//! What is known about single programs.

use super::touch::{How, Touches};
use super::{mentions, replaces, words};

/// Programs that only use the name, or show the file to the person and not
/// to the agent.
pub(super) const LOOKS: [&str; 49] = [
    ":", "[", "basename", "cd", "code", "command", "cursor", "df", "dirname", "du", "echo", "exa",
    "export", "eza", "file", "idea", "la", "ll", "ls", "lsd", "lsof", "man", "mdfind", "mdls",
    "mkdir", "nano", "open", "pgrep", "pico", "pidof", "popd", "printf", "ps", "pushd", "pwd",
    "readlink", "realpath", "ssh-add", "stat", "subl", "test", "tree", "true", "type", "unset",
    "wc", "whereis", "which", "xdg-open",
];

/// Programs that read every file they are given and change none.
pub(super) const READS: [&str; 72] = [
    ".",
    "ajv",
    "cat",
    "bat",
    "batcat",
    "b2sum",
    "cksum",
    "cmp",
    "colordiff",
    "column",
    "comm",
    "cut",
    "delta",
    "diff",
    "difft",
    "expand",
    "fold",
    "gron",
    "head",
    "hexdump",
    "jless",
    "jsonlint",
    "less",
    "md5",
    "md5sum",
    "more",
    "most",
    "nl",
    "od",
    "paste",
    "rev",
    "sha1sum",
    "sha256sum",
    "sha512sum",
    "shasum",
    "source",
    "strings",
    "tac",
    "tail",
    "tokei",
    "tr",
    "xmllint",
    "zcat",
    "zless",
    "zmore",
    "bash",
    "sh",
    "zsh",
    "dash",
    "ksh",
    "fish",
    "wl-copy",
    "pbcopy",
    "dwarfdump",
    "ldd",
    "lipo",
    "nm",
    "objdump",
    "otool",
    "readelf",
    "size",
    "spctl",
    "vtool",
    "pkgutil",
    "cloc",
    "scc",
    "hexyl",
    "ccat",
    "glow",
    "mdcat",
    "pygmentize",
    "highlight",
];

/// Search programs: the first plain word is what to look for.
pub(super) const SEARCHES: [&str; 10] =
    ["ack", "ag", "egrep", "fgrep", "grep", "rg", "ripgrep", "ug", "ugrep", "zgrep"];

/// Pagers and editors that do nothing with a file but show it.
pub(super) fn prints_only(program: &str) -> bool {
    let name = words::base(program.split_whitespace().next().unwrap_or(""));
    let options_only = program.split_whitespace().skip(1).all(|word| word.starts_with('-'));
    options_only
        && (name.is_empty()
            || matches!(name, "cat" | "less" | "more" | "most" | "bat" | "delta" | "true" | ":"))
}

/// Languages whose programs are written on the command line or fed in.
pub(super) fn is_language(program: &str) -> bool {
    let name = program.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    matches!(
        name,
        "python"
            | "pypy"
            | "node"
            | "bun"
            | "deno"
            | "ruby"
            | "perl"
            | "php"
            | "lua"
            | "awk"
            | "gawk"
            | "mawk"
            | "nawk"
            | "osascript"
            | "tsx"
            | "swift"
    )
}

/// The string literals in a program.
pub(super) fn strings(code: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut chars = code.chars();
    while let Some(quote) = chars.next() {
        if !matches!(quote, '\'' | '"' | '`') {
            continue;
        }
        let mut text = String::new();
        while let Some(c) = chars.next() {
            match c {
                '\\' => text.extend(chars.next()),
                c if c == quote => break,
                c => text.push(c),
            }
        }
        found.push(text);
    }
    found
}

/// The strings of a program that starts others, each one shell text.
pub(super) fn called(program: &str, code: &str) -> Vec<String> {
    const CALLS: [&str; 8] =
        ["system", "popen", "subprocess", "exec", "spawn", "child_process", "check_", "os.execute"];
    // `rm -rf x` in backticks starts it in these, and is a text in JavaScript.
    let ticks = ["ruby", "perl", "php"].iter().any(|name| program.starts_with(name));
    if !CALLS.iter().any(|call| code.contains(call)) && !(ticks && code.contains('`')) {
        return Vec::new();
    }
    let strings = strings(code);
    let joined = strings.join(" ");
    strings.into_iter().chain([joined]).collect()
}

/// Whether a program in another language has a word in it with which such
/// programs write, or starts another one.
pub(super) fn may_write(program: &str, code: &str) -> bool {
    const WRITES: [&str; 33] = [
        "write", "'w'", "\"w\"", "'a'", "\"a\"", "'wb'", "\"wb\"", "'w+", "\"w+", "'r+", "\"r+",
        "'x'", "\"x\"", "unlink", "remove", "rename", "rmtree", "rmSync", "rm(", "delete", "copy",
        "move", "truncate", "chmod", "link", "dump(", "touch", "'>", "\">", "> \"", ">\"", "> '",
        "inplace",
    ];
    WRITES.iter().any(|word| code.contains(word))
        || replaces::may_move(program, code)
        || !called(program, code).is_empty()
}

/// A path without a last part such as `.*?`. In a shell that is every hidden
/// file. A string in a program is no file name pattern unless something in it
/// looks for files, and `re.sub(".*?", …)` opens none.
fn without_pattern(text: &str) -> &str {
    let (folder, last) = text.rsplit_once('/').unwrap_or(("", text));
    let is_pattern = [".*", ".+", ".?"].iter().any(|start| last.starts_with(start));
    if is_pattern { folder } else { text }
}

/// What a program in another language does with the paths written in it.
///
/// rv does not understand the language. It takes every string that could be
/// a path, and the strings put together, but for those that the program only
/// compares or shows. A program that writes counts as reading and writing
/// each of them.
pub(super) fn code(program: &str, code: &str, found: &mut Touches) {
    const HOMES: [&str; 6] = ["HOME", "expanduser", "homedir", "Path.home", "Dir.home", "userInfo"];
    const SHELLS: [&str; 6] = ["$`", "execa", "zx", "shell", "Popen", "run("];
    let writes = may_write(program, code);
    let at_home = HOMES.iter().any(|word| code.contains(word));
    // Only what goes to a shell, or to something like it, is a command line.
    let is_command = !matches!(
        program.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.'),
        "python" | "node" | "bun" | "deno"
    ) || !called(program, code).is_empty()
        || SHELLS.iter().any(|word| code.contains(word));
    let strings: Vec<String> = mentions::used(program, code, is_command)
        .unwrap_or_else(|| strings(code))
        .into_iter()
        .filter(|text| text.contains(['.', '/', '~']) && text.len() < 400)
        .collect();
    let parts: Vec<&str> =
        strings.iter().map(|text| text.trim_matches('/')).filter(|t| !t.contains(' ')).collect();
    let joined = parts.join("/");
    let lists = ["glob", "Glob", "Dir["].iter().any(|word| code.contains(word));
    // `"cat .env"` is no path, unlike `"My Files/.env"`.
    let is_said = |text: &str| {
        let (first, second) = text.split_once(' ').unwrap_or((text, ""));
        !is_command
            && first.chars().all(|c| c.is_alphanumeric() || c == '-')
            && second.starts_with(['.', '/', '~', '$', '-'])
    };
    let mut add = |text: &str| {
        if is_said(text) {
            return;
        }
        let text = if lists { text } else { without_pattern(text) };
        found.add(text, How::Reads, false);
        if writes {
            found.add(text, How::Writes, false);
        }
    };
    for text in strings.iter().map(String::as_str).chain([joined.as_str()]) {
        let text = text.trim_start_matches(['<', '>', '|', ' ']);
        add(text);
        if at_home {
            add(&format!("~/{}", text.trim_start_matches(['~', '/'])));
        }
        // Words inside a longer string: `"cat .env"`, `getline < ".env"`.
        let words = text.split([' ', ',', ';', '(', ')', '=']).filter(|_| is_command);
        for word in words.filter(|word| word.len() < text.len()) {
            if word.contains(['.', '/']) {
                add(word);
            }
        }
    }
}
