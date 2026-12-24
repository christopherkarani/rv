//! Walks the parsed text and writes down one [`Run`] per command.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use brush_parser::ast::{self, CommandPrefixOrSuffixItem as Item};
use brush_parser::{ParserOptions, Token, TokenizerOptions};

use crate::words::{self, Expanded};
use crate::{
    Joint, Limits, Reading, Redirect, RedirectKind, Run, Unread, Word, inline, peel, pieces,
};

/// Values a `for` loop is followed through before the variable is unknown.
const FOLLOWED_VALUES: usize = 16;

pub(crate) struct Reader {
    limits: Limits,
    options: ParserOptions,
    reading: Reading,
    vars: HashMap<String, Option<String>>,
    dir: Option<PathBuf>,
    depth: u8,
}

impl Reader {
    pub(crate) fn new(limits: &Limits) -> Self {
        Self {
            limits: *limits,
            options: ParserOptions::default(),
            reading: Reading::default(),
            vars: HashMap::new(),
            dir: Some(PathBuf::new()),
            depth: 0,
        }
    }

    pub(crate) fn read(mut self, text: &str) -> Reading {
        self.text(text, Joint::First);
        self.reading
    }

    fn unread(&mut self, what: Unread) {
        if !self.reading.unread.contains(&what) {
            self.reading.unread.push(what);
        }
    }

    /// Reads text that stands on its own: the whole input, or the body of a
    /// `$(…)` or `sh -c`.
    fn text(&mut self, text: &str, joint: Joint) {
        if self.reading.gave_up || text.trim().is_empty() {
            return;
        }
        let tokens = brush_parser::uncached_tokenize_str(text, &TokenizerOptions::default()).ok();
        let program = tokens.and_then(|tokens| match nesting(&tokens) {
            Nesting::Deeper(depth) if depth > self.limits.nesting => {
                self.reading.gave_up = true;
                None
            }
            Nesting::Unclosed => None,
            Nesting::Deeper(_) => brush_parser::parse_tokens(&tokens, &self.options).ok(),
        });
        if self.reading.gave_up {
            return;
        }
        if let Some(program) = program {
            for (i, list) in program.complete_commands.iter().enumerate() {
                self.list(list, if i == 0 { joint } else { Joint::Then });
            }
        } else {
            self.unread(Unread::BadSyntax);
            for words in pieces::cut(text) {
                self.finish(Found { words, ..Found::default() }, Joint::Then);
            }
        }
    }

    /// Reads text found inside a word or an argument.
    fn inside(&mut self, text: &str) {
        if self.depth >= self.limits.depth {
            self.reading.gave_up = true;
            return;
        }
        self.depth += 1;
        let dir = self.dir.clone();
        self.text(text, Joint::First);
        self.dir = dir;
        self.depth -= 1;
    }

    fn list(&mut self, list: &ast::CompoundList, first: Joint) {
        let mut joint = first;
        for ast::CompoundListItem(and_or, separator) in &list.0 {
            self.pipeline(&and_or.first, joint);
            for more in &and_or.additional {
                let (pipeline, joint) = match more {
                    ast::AndOr::And(p) => (p, Joint::And),
                    ast::AndOr::Or(p) => (p, Joint::Or),
                };
                self.pipeline(pipeline, joint);
            }
            joint = match separator {
                ast::SeparatorOperator::Async => Joint::Background,
                ast::SeparatorOperator::Sequence => Joint::Then,
            };
        }
    }

    fn pipeline(&mut self, pipeline: &ast::Pipeline, first: Joint) {
        let mut said = None;
        for (i, command) in pipeline.seq.iter().enumerate() {
            let joint = if i == 0 { first } else { Joint::Pipe };
            let before = self.reading.runs.len();
            // Each part of a pipe runs in its own shell: `cd x | y` moves nothing.
            let dir = (pipeline.seq.len() > 1).then(|| self.dir.clone());
            self.command(command, joint, said.take());
            if let Some(dir) = dir {
                self.dir = dir;
            }
            said = self.reading.runs.get(before..).and_then(output_of);
        }
    }

    fn command(&mut self, command: &ast::Command, joint: Joint, fed: Option<String>) {
        match command {
            ast::Command::Simple(simple) => self.simple(simple, joint, fed),
            ast::Command::Compound(compound, redirects) => {
                let before = self.reading.runs.len();
                self.compound(compound, joint, fed);
                if let Some(redirects) = redirects {
                    let found = self.redirects(redirects.0.iter());
                    if let Some(run) =
                        self.reading.runs.get_mut(before..).and_then(|r| r.last_mut())
                    {
                        run.redirects.extend(found.redirects);
                    }
                }
            }
            ast::Command::Function(function) => {
                self.compound(&function.body.0, joint, None);
            }
        }
    }

    fn compound(&mut self, compound: &ast::CompoundCommand, joint: Joint, fed: Option<String>) {
        use ast::CompoundCommand as C;
        match compound {
            C::BraceGroup(group) => self.group(&group.list, joint, fed),
            C::Subshell(shell) => {
                let dir = self.dir.clone();
                self.group(&shell.list, joint, fed);
                self.dir = dir;
            }
            C::ForClause(clause) => {
                let values: Vec<Word> =
                    clause.values.iter().flatten().flat_map(|w| self.word(w)).collect();
                let known = !values.is_empty()
                    && values.len() <= FOLLOWED_VALUES
                    && values.iter().all(|v| v.exact);
                if known {
                    for value in values {
                        self.vars.insert(clause.variable_name.clone(), Some(value.text));
                        self.list(&clause.body.list, joint);
                    }
                } else {
                    self.vars.insert(clause.variable_name.clone(), None);
                    self.list(&clause.body.list, joint);
                }
            }
            C::CaseClause(clause) => {
                self.word(&clause.value);
                for body in clause.cases.iter().filter_map(|case| case.cmd.as_ref()) {
                    self.list(body, Joint::Then);
                }
            }
            C::IfClause(clause) => {
                self.list(&clause.condition, joint);
                self.list(&clause.then, Joint::Then);
                for other in clause.elses.iter().flatten() {
                    if let Some(condition) = &other.condition {
                        self.list(condition, Joint::Then);
                    }
                    self.list(&other.body, Joint::Then);
                }
            }
            C::WhileClause(clause) | C::UntilClause(clause) => {
                self.list(&clause.0, joint);
                self.list(&clause.1.list, Joint::Then);
            }
            C::ArithmeticForClause(clause) => self.list(&clause.body.list, joint),
            C::Coprocess(coprocess) => self.command(&coprocess.body, joint, fed),
            C::Arithmetic(sum) => self.substituted_in(&sum.expr.value),
            C::ExtendedTest(test) => self.substituted_in(&test.to_string()),
        }
    }

    /// `[[ … ]]` and `(( … ))` run nothing but the `$(…)` inside them.
    fn substituted_in(&mut self, text: &str) {
        for body in substitutions(text, &self.options) {
            self.inside(&body);
        }
    }

    /// `{ …; }` and `( … )`. Text piped into the group reaches its first
    /// command.
    fn group(&mut self, list: &ast::CompoundList, joint: Joint, fed: Option<String>) {
        let before = self.reading.runs.len();
        self.list(list, joint);
        if fed.is_some()
            && let Some(run) = self.reading.runs.get_mut(before)
            && run.fed.is_none()
        {
            run.fed = fed;
        }
    }

    fn simple(&mut self, simple: &ast::SimpleCommand, joint: Joint, fed: Option<String>) {
        let mut found = Found { fed, ..Found::default() };
        for item in simple.prefix.iter().flat_map(|p| &p.0) {
            self.item(item, &mut found);
        }
        if let Some(name) = &simple.word_or_name {
            found.words.extend(self.word(name));
        }
        for item in simple.suffix.iter().flat_map(|s| &s.0) {
            self.item(item, &mut found);
        }
        if found.words.is_empty() {
            for (name, value) in &found.assigns {
                self.vars.insert(name.clone(), value.exact.then(|| value.text.clone()));
            }
            if !found.redirects.is_empty() {
                // `> file` on its own empties the file.
                found.words.push(Word::plain(":"));
            }
        }
        self.finish(found, joint);
    }

    fn item(&mut self, item: &Item, found: &mut Found) {
        match item {
            Item::Word(word) => found.words.extend(self.word(word)),
            Item::AssignmentWord(assignment, word) => {
                // In front of the program it is a variable; after it, an
                // argument that happens to hold `=` (`dd of=…`).
                if found.words.is_empty() {
                    let value = match &assignment.value {
                        ast::AssignmentValue::Scalar(value) => self.joined(value),
                        ast::AssignmentValue::Array(_) => {
                            Word { exact: false, ..Word::plain(&word.value) }
                        }
                    };
                    found.assigns.push((assignment.name.to_string(), value));
                } else {
                    found.words.extend(self.word(word));
                }
            }
            Item::IoRedirect(redirect) => {
                let more = self.redirects(std::iter::once(redirect));
                found.redirects.extend(more.redirects);
                found.fed = more.fed.or_else(|| found.fed.take());
            }
            Item::ProcessSubstitution(_, shell) => {
                let from = self.reading.runs.len();
                self.nested_list(&shell.list);
                let said = self.reading.runs.get(from..).and_then(output_of);
                found.words.push(Word { exact: false, ..Word::plain("<(…)") });
                found.substituted = said.or_else(|| found.substituted.take());
            }
        }
    }

    fn nested_list(&mut self, list: &ast::CompoundList) {
        let dir = self.dir.clone();
        self.depth = self.depth.saturating_add(1);
        self.list(list, Joint::First);
        self.depth = self.depth.saturating_sub(1);
        self.dir = dir;
    }

    fn redirects<'r>(&mut self, items: impl Iterator<Item = &'r ast::IoRedirect>) -> Found {
        use ast::IoFileRedirectKind as K;
        let mut found = Found::default();
        for item in items {
            let (kind, target) = match item {
                ast::IoRedirect::File(_, kind, target) => {
                    let kind = match kind {
                        K::Read => RedirectKind::Read,
                        K::Write | K::Clobber => RedirectKind::Overwrite,
                        K::Append => RedirectKind::Append,
                        K::ReadAndWrite => RedirectKind::ReadWrite,
                        K::DuplicateInput | K::DuplicateOutput => continue,
                    };
                    match target {
                        ast::IoFileRedirectTarget::Filename(word) => (kind, word),
                        ast::IoFileRedirectTarget::ProcessSubstitution(_, shell) => {
                            let from = self.reading.runs.len();
                            self.nested_list(&shell.list);
                            found.fed = self.reading.runs.get(from..).and_then(output_of);
                            continue;
                        }
                        _ => continue,
                    }
                }
                ast::IoRedirect::OutputAndError(word, append) => {
                    (if *append { RedirectKind::Append } else { RedirectKind::Overwrite }, word)
                }
                ast::IoRedirect::HereDocument(_, doc) => {
                    if doc.requires_expansion {
                        self.substituted_in(&doc.doc.value);
                    }
                    found.fed = Some(doc.doc.value.clone());
                    continue;
                }
                ast::IoRedirect::HereString(_, word) => {
                    found.fed = Some(self.joined(word).text);
                    continue;
                }
            };
            let target = self.joined(target);
            found.redirects.push(Redirect { kind, target });
        }
        found
    }

    /// A word that is one field no matter what it holds, such as a value.
    fn joined(&mut self, word: &ast::Word) -> Word {
        let words = self.word(word);
        let exact = words.iter().all(|w| w.exact);
        let text = words.into_iter().map(|w| w.text).collect::<Vec<_>>().join(" ");
        Word { text, source: word.value.clone(), exact }
    }

    fn word(&mut self, word: &ast::Word) -> Vec<Word> {
        let vars = &self.vars;
        let lookup = |name: &str| vars.get(name).cloned().flatten();
        let Expanded { words, inner } = words::expand(&word.value, &self.options, &lookup);
        for body in inner {
            self.inside(&body);
        }
        words
    }

    /// Peels wrappers off a command and records what is left.
    fn finish(&mut self, mut found: Found, joint: Joint) {
        if self.reading.runs.len() >= self.limits.runs {
            self.reading.gave_up = true;
        }
        if self.reading.gave_up || found.words.is_empty() {
            return;
        }
        let mut peeled = peel::peel(std::mem::take(&mut found.words), found.fed.as_deref());
        peeled.assigns.splice(0..0, found.assigns);
        if peeled.words.first().is_some_and(|w| !w.exact && w.text.contains('$')) {
            self.unread(Unread::ProgramName);
        }
        for script in std::mem::take(&mut peeled.scripts) {
            self.inside(&script);
        }
        if peeled.reads_script_from_stdin {
            match (&found.fed, &found.substituted) {
                (Some(text), _) | (None, Some(text)) => self.inside(&text.clone()),
                (None, None) => self.unread(Unread::Program),
            }
        }
        for words in std::mem::take(&mut peeled.also) {
            let dir = self.dir.clone();
            self.depth = self.depth.saturating_add(1);
            self.finish(Found { words, ..Found::default() }, Joint::First);
            self.depth = self.depth.saturating_sub(1);
            self.dir = dir;
        }
        let code = inline::program_text(&peeled.words);
        if let Some(text) = code.and_then(|at| peeled.words.get(at)) {
            for called in inline::called_text(&text.text) {
                self.inside(&called);
            }
        }
        let run = Run {
            code,
            words: peeled.words,
            redirects: found.redirects,
            assigns: peeled.assigns,
            fed: found.fed,
            dir: self.dir.clone(),
            under: peeled.under,
            joint,
            depth: self.depth,
        };
        self.follow(&run);
        if !run.words.is_empty() {
            self.reading.runs.push(run);
        }
    }

    /// `cd`, `export` and friends change what the commands after them mean.
    fn follow(&mut self, run: &Run) {
        match run.program() {
            "cd" | "pushd" => {
                self.dir = match run.args().iter().find(|w| !w.text.starts_with('-')) {
                    None => Some(PathBuf::from("~")),
                    Some(to) if to.exact || to.text.starts_with("$HOME") => {
                        moved(self.dir.as_deref(), &to.text.replacen("$HOME", "~", 1))
                    }
                    Some(_) => None,
                };
            }
            "popd" => self.dir = None,
            "export" | "declare" | "local" | "typeset" | "readonly" => {
                for word in run.args() {
                    if let Some((name, value)) = word.text.split_once('=') {
                        let value = word.exact.then(|| value.to_owned());
                        self.vars.insert(name.to_owned(), value);
                    }
                }
            }
            "read" | "mapfile" | "readarray" | "unset" => {
                for word in run.args() {
                    self.vars.insert(word.text.clone(), None);
                }
            }
            _ => {}
        }
    }
}

/// The parts of a command before wrappers are peeled.
#[derive(Default)]
struct Found {
    words: Vec<Word>,
    assigns: Vec<(String, Word)>,
    redirects: Vec<Redirect>,
    fed: Option<String>,
    /// What `<(…)` holds: `bash <(echo 'rm -rf ~')`.
    substituted: Option<String>,
}

/// Where `cd to` leads from `from`. Paths stay relative to the start folder;
/// `~` and absolute paths replace it.
fn moved(from: Option<&Path>, to: &str) -> Option<PathBuf> {
    if to == "-" {
        return None;
    }
    if to.starts_with(['/', '~']) {
        return Some(PathBuf::from(to));
    }
    Some(from?.join(to))
}

/// What the last command of a pipe part prints, when that is written out:
/// `echo`, `printf` and `cat` of a here-document.
fn output_of(runs: &[Run]) -> Option<String> {
    let run = runs.last()?;
    if !run.redirects.is_empty() {
        return None;
    }
    match run.program() {
        "echo" | "printf" => {
            let words: Vec<&str> = run
                .args()
                .iter()
                .map(|w| w.text.as_str())
                .skip_while(|t| matches!(*t, "-n" | "-e" | "-ne" | "-en" | "--"))
                .collect();
            let text = words.join(" ");
            Some(text.replace("\\n", "\n").replace("%s", ""))
        }
        "cat" | "tee" if run.args().iter().all(|w| w.text.starts_with('-')) => run.fed.clone(),
        _ => None,
    }
}

/// The `$(…)` bodies in a here-document whose variables are filled in.
fn substitutions(doc: &str, options: &ParserOptions) -> Vec<String> {
    use brush_parser::word::{WordPiece, parse_heredoc};
    let Ok(pieces) = parse_heredoc(doc, options) else { return Vec::new() };
    let mut found = Vec::new();
    let mut waiting = pieces;
    while let Some(piece) = waiting.pop() {
        match piece.piece {
            WordPiece::CommandSubstitution(body)
            | WordPiece::BackquotedCommandSubstitution(body) => found.push(body),
            WordPiece::DoubleQuotedSequence(inner) => waiting.extend(inner),
            _ => {}
        }
    }
    found
}

enum Nesting {
    /// Balanced, this deep at most.
    Deeper(usize),
    /// A `(` that never closes. The parser takes exponential time on these.
    Unclosed,
}

fn nesting(tokens: &[Token]) -> Nesting {
    let (mut round, mut open, mut most) = (0_usize, 0_usize, 0_usize);
    for token in tokens {
        match token.to_str() {
            "(" => round += 1,
            ")" => round = round.saturating_sub(1),
            "{" | "if" | "for" | "while" | "until" | "case" | "select" | "[[" => open += 1,
            "}" | "fi" | "done" | "esac" | "]]" => open = open.saturating_sub(1),
            _ => {}
        }
        most = most.max(round + open);
    }
    if round > 0 { Nesting::Unclosed } else { Nesting::Deeper(most) }
}
