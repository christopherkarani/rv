//! Which words of a command are files, program by program.

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::{Run, Word};

use super::tools::{self, LOOKS, READS, SEARCHES};
use super::touch::{Args, How, Touches};
use super::words;
use crate::{Around, places};

/// Commands coreutils installs with a `g` in front on a Mac.
const GNU: [&str; 18] = [
    "awk", "cat", "chmod", "chown", "cp", "dd", "find", "grep", "head", "install", "ln", "mv",
    "rm", "sed", "sort", "tail", "tar", "truncate",
];

pub(super) fn touches(run: &Run, call: &ToolCall, around: &Around, found: &mut Touches) {
    let name = run.program().to_ascii_lowercase();
    let program = name.strip_prefix('g').filter(|rest| GNU.contains(rest)).unwrap_or(&name);
    let words = run.args();
    let texts = || words.iter().map(|w| w.text.as_str());
    match program {
        "chmod" | "chown" | "chgrp" | "chflags" | "chattr" | "xattr" | "setfacl" | "touch"
        | "ssh-keygen" => {
            let args = Args::read(words, &["-f"]);
            let deep = args.has(&["-R", "--recursive"]);
            let files = args.plain.iter().chain(args.valued.iter().map(|(_, value)| value));
            files.for_each(|word| found.add(word, How::Marks, deep));
        }
        "wc" | "du" => {
            // It says the lines of this file as names that it did not find.
            let args = Args::read(words, &["--files0-from"]);
            found.all(args.values(&["--files0-from"]), How::Reads);
            found.all(texts(), How::Looks);
        }
        _ if LOOKS.contains(&program) => found.all(texts(), How::Looks),
        _ if SEARCHES.contains(&program) => search(program, words, found),
        _ if READS.contains(&program) => reader(program, words, found),
        "jq" | "yq" => jq(words, found),
        "sed" => sed(words, found),
        "rm" | "rmdir" | "unlink" | "shred" | "srm" | "trash" => {
            found.deep(Args::read(words, &["-n"]).plain, How::Removes);
        }
        "mv" => {
            let args = Args::read(words, &["-t", "--target-directory", "-S", "--suffix"]);
            into_place(&args, How::Removes, true, run, call, around, found);
        }
        "cp" | "install" | "ditto" | "rsync" | "scp" | "ln" => {
            copy(program, words, run, call, around, found);
        }
        "tee" => {
            let args = Args::read(words, &[]);
            let how = if args.has(&["-a", "--append"]) { How::Adds } else { How::Writes };
            found.all(args.plain, how);
        }
        "sponge" => found.all(Args::read(words, &[]).plain, How::Writes),
        "truncate" => found.all(Args::read(words, &["-s", "--size", "-r"]).plain, How::Writes),
        "dd" => {
            for (name, value) in texts().filter_map(|word| word.split_once('=')) {
                match name {
                    "if" => found.add(value, How::Reads, false),
                    "of" => found.add(value, How::Writes, false),
                    _ => {}
                }
            }
        }
        "sort" => {
            let args = Args::read(words, &["-o", "--output", "-k", "-t", "-S", "-T"]);
            found.all(args.values(&["-o", "--output"]), How::Writes);
            found.all(args.plain, How::Reads);
        }
        "uniq" | "xxd" => {
            let args = Args::read(words, &["-l", "-s", "-c", "-g", "-o", "-f", "-w"]);
            let mut plain = args.plain.into_iter();
            found.all(plain.next(), How::Reads);
            found.all(plain, How::Writes);
        }
        "base64" | "base32" | "gzip" | "gunzip" | "bzip2" | "xz" | "zstd" | "openssl" | "age"
        | "gpg" => {
            let args = Args::read(words, &["-o", "--output", "-out", "-O", "-i", "-in", "--in"]);
            found.all(args.values(&["-o", "--output", "-out", "-O"]), How::Writes);
            found.all(args.values(&["-i", "-in", "--in"]), How::Reads);
            found.all(args.plain, How::Reads);
        }
        "tar" | "bsdtar" => tar(words, found),
        "zip" | "unzip" => zip(program, words, found),
        "curl" | "wget" | "http" | "https" | "xh" => web(program, words, found),
        "find" | "fd" | "fdfind" => find(words, found),
        "git" => git(words, found),
        "ssh" | "sftp" | "ssh-copy-id" => {
            // `-i key` uses a key without showing it.
            let args = Args::read(words, &["-i", "-F", "-o", "-p", "-l", "-L", "-R", "-D", "-J"]);
            found.all(args.values(&["-i"]), How::Looks);
            found.all(args.values(&["-F"]), How::Reads);
        }
        "docker" | "podman" | "docker-compose" | "nerdctl" => container(words, found),
        "vercel" | "vc" if texts().take(2).eq(["env", "pull"]) => {
            let args = Args::read(words, &["-t", "--token", "-S", "--scope", "--git-branch"]);
            let to = args.plain.get(2).copied().unwrap_or(".env.local");
            // On the screen instead of in a file, the keys are read out.
            let is_shown = matches!(to, "/dev/stdout" | "/dev/stderr" | "/dev/tty")
                || to.starts_with("/dev/fd/")
                || to.starts_with("/proc/self/fd/");
            let (to, how) = if is_shown { (".env", How::Reads) } else { (to, How::Fetches) };
            found.add(to, how, false);
        }
        "codesign" => {
            let signs = texts().any(|w| matches!(w, "-s" | "--sign" | "--remove-signature"));
            let how = if signs { How::Writes } else { How::Reads };
            found.all(texts().filter(|word| !word.starts_with('-')), how);
        }
        "plutil" | "defaults" => {
            let reads = words.first().is_some_and(|w| matches!(&*w.text, "-p" | "-lint" | "read"));
            let how = if reads { How::Reads } else { How::Unknown };
            found.all(texts().skip(1).filter(|word| !word.starts_with('-')), how);
        }
        _ if tools::is_language(program) => language(run, found),
        _ if words::names_rv(program) => {}
        _ => unknown(words, How::Unknown, found),
    }
    // `echo .mcp.json | python3 edit.py`: a program rv does not know is
    // handed the name itself.
    if let Some(fed) = &run.fed
        && words::starts_others(program)
        && !READS.contains(&program)
        && !LOOKS.contains(&program)
        && run.code.is_none()
    {
        let names = fed.lines().map(str::trim).take(16);
        found.all(names.filter(|line| !line.contains(char::is_whitespace)), How::Unknown);
    }
}

/// Every word, and every place in a word, where a file name can stand.
fn unknown(words: &[Word], how: How, found: &mut Touches) {
    let mut own_env_file = false;
    for word in words.iter().map(|w| w.text.as_str()) {
        // Programs load `.env` themselves; naming it shows the agent nothing.
        if own_env_file || word.starts_with("--env-file") {
            let value = word.split_once('=').map_or(word, |(_, value)| value);
            found.add(value, How::Looks, false);
            own_env_file = !own_env_file && !word.contains('=');
            continue;
        }
        if let Some((_, value)) = word.split_once('=') {
            found.add(value, how, false);
        }
        if let Some((_, value)) = word.split_once('@') {
            found.add(value, how, false);
        }
        if word.starts_with('-') {
            if !word.starts_with("--") {
                found.add(word.get(2..).unwrap_or(""), how, false);
            }
        } else {
            found.add(word, how, false);
        }
    }
}

fn reader(program: &str, words: &[Word], found: &mut Touches) {
    // `less -o log`, `less '+!cmd'`, `bat --pager='cmd'` do more than read.
    let more = matches!(program, "less" | "more" | "bat" | "batcat");
    let args = Args::read(words, &["-o", "-O", "--log-file", "--output", "--lesskey-src"]);
    if more && matches!(program, "less") {
        found.all(args.values(&["-o", "-O", "--log-file"]), How::Writes);
    }
    let runs = more
        && words.iter().any(|w| {
            w.text.starts_with("+!")
                || w.text.starts_with("--lesskey")
                || w.text == "-k"
                || (w.text.strip_prefix("--pager"))
                    .is_some_and(|value| !tools::prints_only(value.trim_start_matches('=')))
        });
    let how = if runs { How::Unknown } else { How::Reads };
    if matches!(program, "diff" | "colordiff" | "difft") {
        let args = Args::read(words, &["-x", "--exclude", "-X", "-U", "-C", "-W"]);
        let deep = args.has(&["-r", "--recursive"]);
        args.plain.iter().for_each(|word| found.add(word, How::Reads, deep));
        return;
    }
    for word in words.iter().map(|w| w.text.as_str()) {
        match word.strip_prefix('-') {
            Some(option) => {
                found.all(option.split_once('=').map(|(_, value)| value), how);
            }
            None => found.add(word, how, false),
        }
    }
}

fn search(program: &str, words: &[Word], found: &mut Touches) {
    const TAKES: [&str; 32] = [
        "-e",
        "--regexp",
        "-f",
        "--file",
        "-g",
        "--glob",
        "--iglob",
        "--include",
        "--exclude",
        "--exclude-dir",
        "--exclude-from",
        "--ignore",
        "--ignore-dir",
        "-A",
        "-B",
        "-C",
        "-m",
        "-t",
        "-T",
        "-d",
        "-D",
        "-j",
        "-M",
        "-r",
        "--type",
        "--type-not",
        "--replace",
        "--max-count",
        "--context",
        "--pager",
        "--pre",
        "--sort",
    ];
    // `-r` is "replace" for `rg` and "recursive" for `grep`; read it as the
    // one that hides no word.
    let takes: Vec<&'static str> = TAKES.into_iter().filter(|name| *name != "-r").collect();
    let args = Args::read(words, &takes);
    let runs = args.values(&["--pager", "--pre"]).any(|value| !tools::prints_only(value));
    // `grep -c`, `rg -q`: a number, a yes or no, or a file's name. But in
    // `rg -rl`, the `l` is what the lines are shown with.
    let letters =
        if matches!(program, "rg" | "ripgrep") { "cqlLiFPsvwxnaoHh" } else { "cqlLiFEPsvwxnaorHh" };
    let counts = args.bare.iter().any(|word| {
        matches!(*word, "--count" | "--quiet" | "--silent" | "--files-with-matches")
            || word.strip_prefix('-').is_some_and(|given| {
                given.contains(['c', 'q', 'l']) && given.chars().all(|c| letters.contains(c))
            })
    }) && !args.has(&["--json"]);
    // `grep -l KEY .env | xargs cat` opens what it names.
    let lists = args.bare.iter().any(|word| {
        *word == "--files-with-matches" || !word.starts_with("--") && word.contains('l')
    });
    let how = match (runs, counts, counts && lists) {
        (true, ..) => How::Unknown,
        (_, _, true) => How::Lists,
        (_, true, _) => How::Looks,
        _ => How::Reads,
    };
    found.all(args.values(&["-f", "--file", "--exclude-from"]), How::Reads);
    let picks = args.values(&["-g", "--glob", "--iglob", "--include"]);
    found.all(picks.filter(|glob| !glob.starts_with('!')), how);
    let has_pattern =
        args.values(&["-e", "--regexp", "-f", "--file"]).next().is_some() || args.has(&["--files"]);
    let files = args.plain.into_iter().skip(usize::from(!has_pattern));
    found.deep(files, how);
    for word in args.bare.iter().filter_map(|word| word.split_once('=')) {
        found.add(word.1, how, false);
    }
}

fn jq(words: &[Word], found: &mut Touches) {
    let mut words = words.iter().map(|w| w.text.as_str());
    let mut filter = false;
    let mut files = Vec::new();
    let mut how = How::Reads;
    while let Some(word) = words.next() {
        match word {
            "-i" | "--in-place" | "--inplace" => how = How::Writes,
            "--rawfile" | "--slurpfile" => {
                words.next();
                found.all(words.next(), How::Reads);
            }
            "--arg" | "--argjson" => {
                words.next();
                words.next();
            }
            "-f" | "--from-file" | "-L" => {
                filter = true;
                found.all(words.next(), How::Reads);
            }
            "--indent" => {
                words.next();
            }
            word if word.starts_with('-') && word.len() > 1 => {}
            word if filter => files.push(word),
            _ => filter = true,
        }
    }
    found.all(files, how);
}

fn sed(words: &[Word], found: &mut Touches) {
    let args = Args::read(words, &["-e", "--expression", "-f", "--file", "-l"]);
    let own_script = args.values(&["-e", "--expression", "-f", "--file"]).next().is_some();
    let edits = args.bare.iter().any(|word| {
        word.starts_with("--in-place") || !word.starts_with("--") && word.contains(['i', 'I'])
    }) || args.values(&["--in-place"]).next().is_some();
    let mut plain = args.plain.iter().copied();
    // BSD's `sed -i '' script file`: the empty word belongs to `-i`.
    let mut script = if own_script { None } else { plain.next() };
    if script == Some("") {
        script = plain.next();
    }
    for script in args.values(&["-e", "--expression"]).chain(script) {
        // `s/a/b/w file` and `w file` write a file from inside the script.
        for (_, file) in script.lines().filter_map(|line| line.rsplit_once("w ")) {
            found.add(file.trim(), How::Writes, false);
        }
    }
    found.all(args.values(&["-f", "--file"]), How::Reads);
    found.all(plain, if edits { How::Writes } else { How::Reads });
}

fn copy(
    program: &str,
    words: &[Word],
    run: &Run,
    call: &ToolCall,
    around: &Around,
    found: &mut Touches,
) {
    let takes: &[&str] = match program {
        "cp" => &["-t", "--target-directory", "-S", "--suffix"],
        "install" => {
            &["-t", "--target-directory", "-m", "--mode", "-o", "--owner", "-g", "--group", "-S"]
        }
        "rsync" => &[
            "-e",
            "--rsh",
            "--exclude",
            "--include",
            "--exclude-from",
            "--files-from",
            "-f",
            "--filter",
            "--backup-dir",
            "--log-file",
            "-B",
            "-T",
            "--password-file",
        ],
        "scp" => &["-i", "-F", "-o", "-P", "-c", "-l", "-S", "-J"],
        "ln" => &["-t", "--target-directory", "-S", "--suffix"],
        _ => &[],
    };
    let args = Args::read(words, takes);
    if program == "install" && args.has(&["-d", "--directory"]) {
        return found.all(args.plain, How::Looks);
    }
    let deep = args.has(&["-r", "-R", "-a", "--recursive", "--archive"]) || program == "ditto";
    if program == "ln" {
        // A link is another name for the file, and may be written to.
        let sources = args.plain.len().saturating_sub(1).max(1);
        found.all(args.plain.iter().copied().take(sources), How::Marks);
    }
    found.all(args.values(&["--files-from", "--password-file"]), How::Reads);
    found.all(args.values(&["--log-file"]), How::Writes);
    into_place(&args, How::Reads, deep, run, call, around, found);
}

/// `cp a b dir`: what is copied, and where it lands.
fn into_place(
    args: &Args<'_>,
    from: How,
    deep: bool,
    run: &Run,
    call: &ToolCall,
    around: &Around,
    found: &mut Touches,
) {
    let named = args.values(&["-t", "--target-directory"]).next();
    let mut sources = args.plain.clone();
    let Some(to) = named.or_else(|| if sources.len() > 1 { sources.pop() } else { None }) else {
        // `ln -s target` puts the link where the command runs.
        sources.iter().for_each(|word| found.add(word, from, deep));
        return found.all(sources.iter().map(|word| words::base(word)), How::Writes);
    };
    // `host:path` is not on this computer.
    let is_away = |word: &str| word.split('/').next().is_some_and(|first| first.contains(':'));
    for source in sources.iter().filter(|word| !is_away(word)) {
        found.add(source, from, deep);
    }
    if is_away(to) {
        return;
    }
    let is_folder = places::of_word(to, run, call, around).is_some_and(|place| place.is_dir());
    if named.is_none() && !is_folder {
        found.add(to, How::Writes, deep);
    }
    if named.is_some()
        || is_folder
        || sources.len() > 1
        || to.ends_with('/')
        || matches!(words::base(to), "." | ".." | "~")
    {
        for source in &sources {
            // `cp -r new/ folder` puts what is in it into the folder, on some
            // computers. `rsync -a new/ folder` does so on all.
            let spills = source.ends_with('/') || source.ends_with("/.") || *source == ".";
            if deep && spills {
                found.add(to, How::Writes, true);
            }
            if !(deep && spills && run.program() == "rsync") {
                let lands = Path::new(to).join(words::base(source));
                found.add(&lands.to_string_lossy(), How::Writes, deep);
            }
        }
    }
}

fn tar(words: &[Word], found: &mut Touches) {
    // `tar czf x.tgz src`: the first word may be options without a dash.
    let mut words = words.to_vec();
    if let Some(first) = words.first_mut()
        && !first.text.starts_with('-')
        && !first.text.contains(['.', '/'])
    {
        first.text.insert(0, '-');
    }
    let args = Args::read(
        &words,
        &["-f", "--file", "-C", "--directory", "--exclude", "-X", "--exclude-from", "-T"],
    );
    let packs = args.has(&["-c", "--create", "-r", "-u", "--append", "--update"]);
    let unpacks = args.has(&["-x", "--extract", "--get"]);
    found.all(args.values(&["-f", "--file"]), if packs { How::Writes } else { How::Reads });
    found.all(args.values(&["-T", "-X", "--exclude-from"]), How::Reads);
    let into = args.values(&["-C", "--directory"]);
    into.for_each(|to| found.add(to, if unpacks { How::Writes } else { How::Looks }, false));
    if packs {
        // `tar czf x.tgz -C ~ .codex` packs `~/.codex`.
        for folder in args.values(&["-C", "--directory"]) {
            let folder = folder.trim_end_matches('/');
            let named = args.plain.iter().filter(|name| !name.starts_with(['/', '~', '$']));
            named.for_each(|name| found.add(&format!("{folder}/{name}"), How::Reads, true));
        }
        found.deep(args.plain, How::Reads);
    }
}

fn zip(program: &str, words: &[Word], found: &mut Touches) {
    if program == "unzip" {
        let args = Args::read(words, &["-d"]);
        found.all(args.values(&["-d"]), How::Writes);
        return found.all(args.plain.first().copied(), How::Reads);
    }
    let mut leaves_out = false;
    let mut archive = true;
    for word in words.iter().map(|w| w.text.as_str()) {
        if word.starts_with('-') {
            leaves_out = matches!(word, "-x" | "--exclude");
        } else if !leaves_out {
            found.add(word, if archive { How::Writes } else { How::Reads }, true);
            archive = false;
        }
    }
}

fn web(program: &str, words: &[Word], found: &mut Touches) {
    let args = Args::read(
        words,
        if program == "wget" {
            &["-O", "--output-document", "-P", "-i", "-o", "--post-file", "--body-file"]
        } else {
            &[
                "-o",
                "--output",
                "-T",
                "--upload-file",
                "-d",
                "--data",
                "--data-binary",
                "--data-raw",
                "--data-urlencode",
                "--json",
                "-F",
                "--form",
                "-K",
                "--config",
                "-H",
                "--header",
                "-X",
                "--request",
                "-u",
                "--user",
                "-b",
                "--cookie",
                "-c",
                "--cookie-jar",
                "-A",
                "-e",
                "-m",
                "-w",
                "--output-dir",
                "-x",
                "--proxy",
            ]
        },
    );
    let writes = ["-o", "--output", "-O", "--output-document", "-c", "--cookie-jar"];
    found.all(args.values(&writes), How::Writes);
    let reads = ["-T", "--upload-file", "-K", "--config", "-i", "--post-file", "--body-file"];
    found.all(args.values(&reads), How::Reads);
    let datas = ["-d", "--data", "--data-binary", "--data-urlencode", "--json", "-H", "--header"];
    for data in args.values(&datas) {
        found.all(data.split_once('@').map(|(_, file)| file), How::Reads);
    }
    // `-F 'f=@a.txt,b.txt;type=x'`, and httpie's `f@file`.
    let own = !matches!(program, "curl" | "wget");
    let fields = args.values(&["-F", "--form"]);
    for field in fields.chain(args.plain.iter().copied().filter(|_| own)) {
        let file = field.split_once('@').or_else(|| field.split_once("=<")).map(|(_, file)| file);
        let files = file.map(|file| file.split(';').next().unwrap_or(file));
        found.all(files.into_iter().flat_map(|files| files.split(',')), How::Reads);
    }
    for address in args.plain {
        if address.starts_with("file://") {
            found.add(address, How::Reads, false);
        } else if args.bare.iter().any(|word| word.contains('O') || *word == "--remote-name")
            || program == "wget"
        {
            // The file gets the last part of the address as its name.
            let name = address.split(['?', '#']).next().unwrap_or("");
            found.add(words::base(name), How::Writes, false);
        }
    }
}

fn find(words: &[Word], found: &mut Touches) {
    let texts: Vec<&str> = words.iter().map(|w| w.text.as_str()).collect();
    let deletes = texts.contains(&"-delete");
    let runs = ["-exec", "-execdir", "-ok", "-okdir", "-x", "-X", "--exec", "--exec-batch"];
    let at = texts.iter().position(|word| runs.contains(word));
    let started = at.and_then(|at| texts.get(at + 1)).map(|word| words::base(word));
    // `-exec cat {} +` opens what it finds; `-exec ls {} +` does not.
    let opens = at.is_some() && !started.is_some_and(|program| LOOKS.contains(&program));
    let how = match (deletes, opens) {
        (true, _) => How::Removes,
        (_, true) if started.is_some_and(|p| matches!(p, "rm" | "mv" | "shred")) => How::Removes,
        (_, true) if started.is_some_and(|p| SEARCHES.contains(&p) || READS.contains(&p)) => {
            How::Reads
        }
        (_, true) => How::Unknown,
        _ => How::Looks,
    };
    let picked = picked(texts.get(..at.unwrap_or(texts.len())).unwrap_or(&texts));
    let mut starts = texts.iter().take_while(|word| !matches!(**word, "!" | "(")).peekable();
    let mut any = false;
    while let Some(word) = starts.next() {
        if matches!(*word, "-D" | "-f") {
            starts.next();
        } else if word.starts_with('-')
            && !matches!(*word, "-L" | "-H" | "-P" | "-E" | "-s" | "-x" | "-d" | "-X")
            && !word.starts_with("-O")
        {
            break;
        } else if !word.starts_with('-') {
            any = true;
            if picked.is_empty() {
                found.add(word, how, how != How::Looks);
            }
            // A name that is looked for, in the folder it is looked for in.
            for name in &picked {
                found.add(&format!("{}/{name}", word.trim_end_matches('/')), how, true);
            }
        }
    }
    if !any {
        found.all(picked, how);
    }
}

/// The names a `find` picks: after `-name`, unless a `!` or `-prune` turns
/// that around.
fn picked<'w>(texts: &[&'w str]) -> Vec<&'w str> {
    let tests =
        ["-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex"];
    if texts.contains(&"-prune") {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut not = false;
    let mut not_all = false;
    let mut last = "";
    for word in texts {
        if tests.contains(&last) && !not && !not_all {
            out.push(words::base(word));
        }
        match *word {
            "!" | "-not" => not = !not,
            "(" => {
                not_all |= not;
                not = false;
            }
            ")" => not_all = false,
            word if tests.contains(&word) => {}
            _ => not = false,
        }
        last = word;
    }
    out
}

fn git(words: &[Word], found: &mut Touches) {
    let takes = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"];
    let mut at = 0;
    let mut folder = "";
    let mut runs = false;
    while let Some(word) = words.get(at).map(|w| w.text.as_str()).filter(|w| w.starts_with('-')) {
        let value = words.get(at + 1).map_or("", |w| w.text.as_str());
        if word == "-C" {
            folder = value;
        }
        let setting = if word == "-c" { value } else { word };
        // `core.pager`, `diff.external`, `core.sshCommand` start a program.
        let starts = ["pager", "external", "editor", "sshcommand", "textconv", "fsmonitor"];
        runs |= starts.iter().any(|name| setting.to_ascii_lowercase().contains(name))
            && !setting.split_once('=').is_some_and(|(_, value)| tools::prints_only(value))
            && word != "--no-pager";
        at += if takes.contains(&word) { 2 } else { 1 };
    }
    let verb = words.get(at).map_or("", |w| w.text.as_str());
    let args = Args::read(
        words.get(at + 1..).unwrap_or(&[]),
        &["-m", "--message", "-S", "-G", "--output"],
    );
    let inside = |word: &str| match folder {
        "" => word.to_owned(),
        folder => Path::new(folder).join(word).to_string_lossy().into_owned(),
    };
    let shows = args.has(&["-p", "-u", "--patch"]) || args.values(&["-S", "-G"]).next().is_some();
    let how = match verb {
        "diff" | "show" | "blame" | "annotate" | "cat-file" | "grep" | "archive" | "add"
        | "stage" | "apply" | "am" | "hash-object" | "difftool" => How::Reads,
        "log" | "reflog" | "whatchanged" if shows => How::Reads,
        "rm" if args.has(&["--cached"]) => How::Looks,
        "rm" | "mv" | "clean" => How::Removes,
        "restore" if args.has(&["-S", "--staged"]) && !args.has(&["-W", "--worktree"]) => {
            How::Looks
        }
        "checkout" | "restore" | "checkout-index" => How::Writes,
        // The address, then the folder it goes to.
        "clone" | "init" | "worktree" => {
            let to = args.plain.iter().skip(usize::from(verb != "init"));
            return to.for_each(|word| found.add(&inside(word), How::Writes, false));
        }
        _ => How::Looks,
    };
    let opens = args.bare.iter().any(|word| {
        verb == "grep" && word.starts_with("-O") || word.starts_with("--open-files-in-pager")
    }) || args.values(&["--open-files-in-pager"]).next().is_some();
    let how = if (runs || opens) && how != How::Looks { How::Unknown } else { how };
    found.all(args.values(&["--output"]), How::Writes);
    // `git show HEAD:.env`, and the pattern of `git grep`.
    let skip = usize::from(verb == "grep" && args.values(&["-e", "-f"]).next().is_none());
    for word in args.plain.iter().skip(skip) {
        let word = word.split_once(':').map_or(*word, |(_, path)| path);
        found.add(&inside(word), how, how == How::Removes);
    }
}

fn container(words: &[Word], found: &mut Touches) {
    let args = Args::read(
        words,
        &["-v", "--volume", "--mount", "--env-file", "-f", "--file", "-e", "--env", "--name", "-w"],
    );
    for mount in args.values(&["-v", "--volume"]) {
        found.add(mount.split(':').next().unwrap_or(""), How::Unknown, true);
    }
    for mount in args.values(&["--mount"]) {
        let source = |part: &str| {
            part.strip_prefix("source=").or(part.strip_prefix("src=")).map(str::to_owned)
        };
        mount.split(',').filter_map(source).for_each(|src| found.add(&src, How::Unknown, true));
    }
    // Compose reads `.env` by itself; naming it shows the agent nothing.
    found.all(args.values(&["--env-file"]), How::Looks);
    found.all(args.values(&["-f", "--file"]), How::Reads);
    if args.plain.first() == Some(&"cp") {
        for word in args.plain.iter().skip(1).filter(|word| !word.contains(':')) {
            found.add(word, How::Unknown, true);
        }
    }
}

fn language(run: &Run, found: &mut Touches) {
    let words = run.args();
    let text = run.code.and_then(|at| run.words.get(at)).map(|w| w.text.as_str());
    let from_input = text.is_none() && words.iter().all(|w| w.text.starts_with('-'));
    let text = text.or(if from_input { run.fed.as_deref() } else { None });
    if let Some(text) = text {
        tools::code(run.program(), text, found);
        let own = crate::touches::own_options(run);
        let in_place = words.iter().enumerate().any(|(at, w)| {
            matches!(run.program(), "perl" | "ruby")
                && at < own
                && w.text.starts_with('-')
                && !w.text.starts_with("--")
                && w.text.contains('i')
                || w.text == "inplace"
        });
        let how = match (in_place, tools::may_write(run.program(), text)) {
            (true, _) => How::Writes,
            (_, true) => How::Unknown,
            _ => How::Reads,
        };
        let code = run.code.unwrap_or(0);
        for (at, word) in run.words.iter().enumerate().skip(1).filter(|(at, _)| *at != code) {
            if !word.text.starts_with('-') || at > code {
                found.add(&word.text, how, false);
            }
        }
        return;
    }
    let module = words.iter().position(|w| w.text == "-m").and_then(|at| words.get(at + 1));
    if module.is_some_and(|w| w.text == "json.tool") {
        let mut files =
            words.iter().skip(2).map(|w| w.text.as_str()).filter(|w| !w.starts_with('-'));
        found.all(files.next(), How::Reads);
        return found.all(files, How::Writes);
    }
    unknown(words, How::Unknown, found);
}
