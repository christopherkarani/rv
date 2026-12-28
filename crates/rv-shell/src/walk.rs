//! Walks the parsed text and writes down one [`Run`] per command.

use std::rc::Rc;

use brush_parser::ast::{self, CommandPrefixOrSuffixItem as Item};
use brush_parser::{ParserOptions, Token, TokenizerOptions};

use crate::scope::Scope;
use crate::words::{self, Expanded, UNKNOWN};
use crate::{
    Joint, Limits, Reading, Redirect, RedirectKind, Run, Set, Unread, Word, inline, peel, pieces,
    programs,
};

/// Values a `for` loop is followed through before the variable is unknown.
const FOLLOWED_VALUES: usize = 16;

/// Commands in front of `xargs` that are remembered.
const FOLLOWED_PIPE: usize = 8;

pub(crate) struct Reader {
    limits: Limits,
    options: ParserOptions,
    reading: Reading,
    scope: Scope,
    depth: u8,
    /// The wrappers around the text being read: `ssh` around its command.
    under: Vec<String>,
    /// What the pipe being read hands to `xargs`, when it is not written out.
    piped: Vec<Word>,
    /// What the text being read finds on its standard input, when that is
    /// written out: a pipe or a here-document in front of a group, a script
    /// or a function.
    stdin: Option<String>,
    /// Whether what is being read runs next to something else: `… &`, `… | …`.
    beside: bool,
    /// Whether the command being read stood among the arguments of another
    /// one. Its own arguments are not searched again.
    in_arguments: bool,
    /// Whether the text being read may just as well be a sentence.
    guessing: bool,
    functions: Vec<Function>,
}

/// A shell function. Its body is read where it is called, with what it is
/// given there; one that nobody calls is read at the end.
struct Function {
    name: String,
    body: Rc<ast::Command>,
    called: bool,
    /// Its body is being read. A function that calls itself is read once.
    open: bool,
    /// How often its body starts it again with nothing to work on, and
    /// whether one of those runs beside the rest.
    again: (usize, bool),
}

impl Reader {
    pub(crate) fn new(limits: &Limits) -> Self {
        Self {
            limits: *limits,
            options: ParserOptions::default(),
            reading: Reading::default(),
            scope: Scope::new(),
            depth: 0,
            under: Vec::new(),
            piped: vec![unknown(UNKNOWN)],
            stdin: None,
            beside: false,
            in_arguments: false,
            guessing: false,
            functions: Vec::new(),
        }
    }

    pub(crate) fn read(mut self, text: &str) -> Reading {
        self.text(text, Joint::First);
        let mut at = 0;
        while let Some(function) = self.functions.get(at) {
            if !function.called {
                self.call(at, None, None);
            }
            at += 1;
        }
        self.reading
    }

    /// Reads a function's body with `$1` and on filled in.
    fn call(&mut self, at: usize, args: Option<Vec<Word>>, fed: Option<String>) {
        if self.depth >= self.limits.depth {
            self.reading.gave_up = true;
            return;
        }
        let Some(function) = self.functions.get_mut(at) else { return };
        function.called = true;
        function.open = true;
        let body = Rc::clone(&function.body);
        let args = std::mem::replace(&mut self.scope.args, args);
        let beside = std::mem::take(&mut self.beside);
        let stdin = std::mem::replace(&mut self.stdin, fed);
        self.depth += 1;
        self.command(&body, Joint::First);
        self.depth -= 1;
        self.stdin = stdin;
        self.beside = beside;
        self.scope.args = args;
        if let Some(function) = self.functions.get_mut(at) {
            function.open = false;
            self.reading.fork_bomb |= matches!(function.again, (2.., true));
        }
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
        let options = TokenizerOptions::default();
        let tokens = brush_parser::uncached_tokenize_str(text, &options).ok();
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
            for (joint, words, redirects) in pieces::cut(text) {
                self.finish(Found { words, redirects, ..Found::default() }, joint);
            }
        }
    }

    /// Reads text found inside a word or an argument. It runs in a shell of
    /// its own, so what it sets is gone after it.
    fn inside(&mut self, text: &str) {
        self.alone(|reader| reader.here(text));
    }

    /// Reads an argument that a program rv does not know may hand to a shell.
    /// It may just as well be a sentence, so what it does not say is no loss.
    /// `asked` is an option in front that speaks for a command.
    fn guess(&mut self, text: &str, asked: bool) {
        self.note_sets();
        let (count, first) = (self.reading.runs.len(), self.reading.sets.len());
        let unread = std::mem::take(&mut self.reading.unread);
        let files = self.scope.files.clone();
        let guessing = std::mem::replace(&mut self.guessing, !asked);
        self.inside(text);
        self.guessing = guessing;
        self.scope.files = files;
        let sense = !self.reading.gave_up && self.reading.unread.is_empty();
        self.reading.gave_up &= asked;
        let known = self.limits.known;
        let mut at = 0;
        let mut gone = Vec::new();
        self.reading.runs.retain(|run| {
            at += 1;
            let stays = at <= count
                || sense
                    && (asked || programs::makes_sense(run, known) && !programs::is_prose(run));
            if !stays {
                gone.push(at - 1);
            }
            stays
        });
        let now = |old: usize| old - gone.partition_point(|gone| *gone < old);
        for set in self.reading.sets.iter_mut().skip(first) {
            (set.from, set.until) = (now(set.from), set.until.map(now));
        }
        self.reading.unread = unread;
    }

    /// The same as [`Self::inside`] for `eval`, which runs its text in this shell.
    fn here(&mut self, text: &str) {
        if self.depth >= self.limits.depth {
            self.reading.gave_up = true;
            return;
        }
        self.depth += 1;
        self.text(text, Joint::First);
        self.depth -= 1;
    }

    /// Reads a part that cannot change this shell: `( … )`, `… | …`. The
    /// files it writes stay.
    fn alone(&mut self, read: impl FnOnce(&mut Self)) {
        self.note_sets();
        let first = self.reading.sets.len();
        let scope = self.scope.clone();
        read(self);
        self.scope.leave_for(scope);
        self.end_sets(first);
    }

    /// Writes down which variables were set, for the commands that follow.
    fn note_sets(&mut self) {
        let from = self.reading.runs.len();
        let news = self.scope.news.drain(..);
        self.reading.sets.extend(news.map(|(name, value)| Set { name, value, from, until: None }));
    }

    /// What a part that cannot change this shell set, from `first` on, ends
    /// with it.
    fn end_sets(&mut self, first: usize) {
        let now = self.reading.runs.len();
        for set in self.reading.sets.iter_mut().skip(first) {
            set.until.get_or_insert(now);
        }
    }

    /// Reads a part that may not run at all.
    fn maybe(&mut self, read: impl FnOnce(&mut Self)) {
        let before = self.scope.clone();
        read(self);
        self.scope.maybe(&before);
    }

    fn list(&mut self, list: &ast::CompoundList, first: Joint) {
        let mut joint = first;
        for ast::CompoundListItem(and_or, separator) in &list.0 {
            let beside = self.beside;
            let before = self.scope.clone();
            self.beside |= matches!(separator, ast::SeparatorOperator::Async);
            self.pipeline(&and_or.first, joint);
            if !and_or.additional.is_empty() {
                self.maybe(|reader| {
                    for more in &and_or.additional {
                        match more {
                            ast::AndOr::And(p) => reader.pipeline(p, Joint::And),
                            ast::AndOr::Or(p) => {
                                // What stands in front of `||` may have ended early.
                                reader.scope.same_home(&before);
                                reader.pipeline(p, Joint::Or);
                            }
                        }
                    }
                });
            }
            self.beside = beside;
            joint = match separator {
                ast::SeparatorOperator::Async => {
                    self.scope.same_home(&before);
                    Joint::Background
                }
                ast::SeparatorOperator::Sequence => Joint::Then,
            };
        }
    }

    fn pipeline(&mut self, pipeline: &ast::Pipeline, first: Joint) {
        let mut said = None;
        let outside = (self.beside, self.piped.clone(), self.stdin.clone());
        self.beside |= pipeline.seq.len() > 1;
        for (i, command) in pipeline.seq.iter().enumerate() {
            let joint = if i == 0 { first } else { Joint::Pipe };
            let before = self.reading.runs.len();
            if i > 0 {
                self.stdin = said.take();
            }
            if pipeline.seq.len() > 1 {
                self.alone(|reader| reader.command(command, joint));
            } else {
                self.command(command, joint);
            }
            let runs = self.reading.runs.get(before..).unwrap_or(&[]);
            said = output_of(runs).or_else(|| self.scope.shown(runs.last()?));
            let has_xargs = |next: &ast::Command| next.to_string().contains("xargs");
            if said.is_none() && pipeline.seq.get(i + 1).is_some_and(has_xargs) {
                let from = i.saturating_sub(FOLLOWED_PIPE);
                self.piped = handed_on(runs, pipeline.seq.get(from..=i).unwrap_or(&[]));
            }
        }
        (self.beside, self.piped, self.stdin) = outside;
    }

    fn command(&mut self, command: &ast::Command, joint: Joint) {
        match command {
            ast::Command::Simple(simple) => self.simple(simple, joint),
            ast::Command::Compound(compound, redirects) => {
                // The shell opens these first, and `$(…)` in them is read
                // where it stands.
                let found = redirects.as_ref().map(|all| self.redirects(all.0.iter()));
                let before = self.reading.runs.len();
                let stdin = self.stdin.clone();
                if let Some(input) = found.as_ref().and_then(|found| found.input.clone()) {
                    self.stdin = input;
                }
                self.compound(compound, joint);
                self.stdin = stdin;
                if let Some(found) = found
                    && let Some(run) =
                        self.reading.runs.get_mut(before..).and_then(|r| r.last_mut())
                {
                    run.redirects.extend(found.redirects);
                }
            }
            ast::Command::Function(function) => {
                let ast::FunctionBody(body, redirects) = function.body.clone();
                self.functions.push(Function {
                    name: function.fname.value.clone(),
                    body: Rc::new(ast::Command::Compound(body, redirects)),
                    called: false,
                    open: false,
                    again: (0, false),
                });
            }
        }
    }

    fn compound(&mut self, compound: &ast::CompoundCommand, joint: Joint) {
        use ast::CompoundCommand as C;
        match compound {
            C::BraceGroup(group) => self.list(&group.list, joint),
            C::Subshell(shell) => self.alone(|reader| reader.list(&shell.list, joint)),
            C::ForClause(clause) => {
                // `for f; do` goes through the arguments.
                let values: Vec<Word> = match &clause.values {
                    Some(values) => values.iter().flat_map(|w| self.word(w)).collect(),
                    None => self.scope.args.clone().unwrap_or_default(),
                };
                let known = !values.is_empty()
                    && values.len() <= FOLLOWED_VALUES
                    && values.iter().all(|v| v.exact);
                if known {
                    for value in values {
                        self.scope.set(&clause.variable_name, Some(value.text));
                        self.list(&clause.body.list, joint);
                    }
                } else {
                    let before = self.scope.clone();
                    self.scope.set(&clause.variable_name, None);
                    self.list(&clause.body.list, joint);
                    self.scope.same_home(&before);
                }
            }
            C::CaseClause(clause) => {
                self.word(&clause.value);
                for case in &clause.cases {
                    for pattern in &case.patterns {
                        self.word(pattern);
                    }
                    if let Some(body) = &case.cmd {
                        self.maybe(|reader| reader.list(body, Joint::Then));
                    }
                }
            }
            C::IfClause(clause) => {
                self.list(&clause.condition, joint);
                self.maybe(|reader| reader.list(&clause.then, Joint::Then));
                for other in clause.elses.iter().flatten() {
                    if let Some(condition) = &other.condition {
                        self.list(condition, Joint::Then);
                    }
                    self.maybe(|reader| reader.list(&other.body, Joint::Then));
                }
            }
            C::WhileClause(clause) | C::UntilClause(clause) => {
                self.list(&clause.0, joint);
                self.maybe(|reader| reader.list(&clause.1.list, Joint::Then));
            }
            C::ArithmeticForClause(clause) => {
                let before = self.scope.clone();
                self.list(&clause.body.list, joint);
                self.scope.same_home(&before);
            }
            C::Coprocess(coprocess) => self.command(&coprocess.body, joint),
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

    fn simple(&mut self, simple: &ast::SimpleCommand, joint: Joint) {
        let mut found = Found { fed: self.stdin.clone(), ..Found::default() };
        let items = simple.prefix.iter().flat_map(|p| &p.0);
        items.for_each(|item| self.item(item, &mut found));
        if let Some(name) = &simple.word_or_name {
            // `!(rm x)` without a space is a pattern to bash and a group to
            // everybody else.
            if let Some(group) = name.value.strip_prefix("!(").and_then(|g| g.strip_suffix(')')) {
                self.inside(group);
            }
            found.words.extend(self.word(name));
        }
        let items = simple.suffix.iter().flat_map(|s| &s.0);
        items.for_each(|item| self.item(item, &mut found));
        if found.words.is_empty() {
            for (name, value, append) in &found.sets {
                self.scope.assign(name, value, *append);
            }
            if !found.redirects.is_empty() {
                // `> file` on its own empties the file.
                found.words.push(Word::plain(":"));
            }
        }
        // zsh reads `${x:-{} <<END }` as one word, so to zsh the text after
        // it is commands.
        let braces =
            |word: &Word| word.source.matches('{').count() > word.source.matches('}').count();
        if let Some(text) = found.fed.as_ref().filter(|_| found.words.iter().any(braces)) {
            self.inside(&text.clone());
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
                        // `HOME=~` means to put the real one back.
                        ast::AssignmentValue::Scalar(value)
                            if value.value == "~" && assignment.name.to_string() == "HOME" =>
                        {
                            Word::plain("~")
                        }
                        ast::AssignmentValue::Scalar(value) => self.joined(value),
                        ast::AssignmentValue::Array(items) => {
                            let words: Vec<Word> =
                                items.iter().flat_map(|(_, item)| self.word(item)).collect();
                            let text: Vec<&str> = words.iter().map(|w| w.text.as_str()).collect();
                            let exact = words.iter().all(|w| w.exact);
                            Word { exact, ..Word::plain(&text.join(" ")) }
                        }
                    };
                    found.sets.push((assignment.name.to_string(), value, assignment.append));
                } else {
                    found.words.extend(self.word(word));
                }
            }
            Item::IoRedirect(redirect) => {
                let more = self.redirects(std::iter::once(redirect));
                found.redirects.extend(more.redirects);
                if let Some(input) = more.input {
                    found.fed = input;
                }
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
        self.depth = self.depth.saturating_add(1);
        self.alone(|reader| reader.list(list, Joint::First));
        self.depth = self.depth.saturating_sub(1);
    }

    fn redirects<'r>(&mut self, items: impl Iterator<Item = &'r ast::IoRedirect>) -> Found {
        use ast::IoFileRedirectKind as K;
        let mut found = Found::default();
        for item in items {
            let (kind, target, is_input) = match item {
                ast::IoRedirect::File(number, kind, target) => {
                    let is_input = number.is_none_or(|number| number == 0);
                    let kind = match kind {
                        K::Read => RedirectKind::Read,
                        K::Write | K::Clobber => RedirectKind::Overwrite,
                        K::Append => RedirectKind::Append,
                        K::ReadAndWrite => RedirectKind::ReadWrite,
                        // `>& file` writes both kinds of output to it; `>&2`
                        // and `>&-` name no file.
                        K::DuplicateOutput => RedirectKind::Overwrite,
                        K::DuplicateInput => continue,
                    };
                    let is_number = |word: &ast::Word| {
                        word.value.chars().all(|c| c.is_ascii_digit() || c == '-')
                    };
                    match target {
                        ast::IoFileRedirectTarget::Filename(word) => (kind, word, is_input),
                        ast::IoFileRedirectTarget::Duplicate(word) if !is_number(word) => {
                            (kind, word, false)
                        }
                        ast::IoFileRedirectTarget::ProcessSubstitution(_, shell) => {
                            let from = self.reading.runs.len();
                            self.nested_list(&shell.list);
                            let said = self.reading.runs.get(from..).and_then(output_of);
                            found.input = Some(said);
                            continue;
                        }
                        _ => continue,
                    }
                }
                ast::IoRedirect::OutputAndError(word, append) => {
                    let kind = if *append { RedirectKind::Append } else { RedirectKind::Overwrite };
                    (kind, word, false)
                }
                ast::IoRedirect::HereDocument(_, doc) => {
                    let mut text = doc.doc.value.clone();
                    if doc.requires_expansion {
                        self.substituted_in(&text);
                        text = unescaped(&text);
                    }
                    // A file with Windows line ends closes here to its
                    // writer, and further down to the shell.
                    let end = format!("{}\r\n", doc.here_end.value);
                    if let Some((_, rest)) = text.split_once(&end) {
                        self.inside(rest);
                    }
                    found.input = Some(Some(text));
                    continue;
                }
                ast::IoRedirect::HereString(_, word) => {
                    found.input = Some(Some(self.joined(word).text));
                    continue;
                }
            };
            let target = self.joined(target);
            if is_input && kind == RedirectKind::Read {
                found.input = Some(self.scope.held(&target.text));
            }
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
        let scope = &self.scope;
        let lookup = |name: &str| scope.get(name);
        let Expanded { words, inner, set } = words::expand(&word.value, &self.options, &lookup);
        for name in set {
            self.scope.set(&name, None);
        }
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
        if let Some(text) = found.words.first().and_then(|name| self.scope.alias(name)) {
            let words = text.split_whitespace().map(Word::plain).collect::<Vec<_>>();
            found.words.splice(0..1, words);
        }
        if let Some(name) = found.words.first_mut() {
            programs::lower_case(name);
        }
        let called = found
            .words
            .first()
            .and_then(|name| self.functions.iter().rposition(|f| f.name == name.text && !f.open));
        if let Some(at) = called {
            self.call(at, found.words.get(1..).map(<[Word]>::to_vec), found.fed.clone());
        }
        if let [name] = found.words.as_slice()
            && let Some(open) = self.functions.iter_mut().rfind(|f| f.open && f.name == name.text)
        {
            open.again = (open.again.0 + 1, open.again.1 || self.beside);
        }
        let assigns: Vec<(String, Word)> =
            found.sets.drain(..).map(|(name, value, _)| (name, value)).collect();
        let fed = found.fed.as_deref().map_or(peel::Fed::Words(&self.piped), peel::Fed::Text);
        let mut peeled = peel::peel(std::mem::take(&mut found.words), &assigns, &fed);
        peeled.assigns.splice(0..0, assigns);
        peeled.scripts.extend(self.scope.git_alias(&peeled.words));
        let under = [self.under.as_slice(), &peeled.under].concat();
        let own_home = programs::keeps_home(&peeled.words, &peeled.under);
        if peeled.words.first().is_some_and(|w| !w.exact && w.text.contains('$')) {
            self.unread(Unread::ProgramName);
        }

        // What it runs besides itself. All of that hangs under the same
        // wrappers, and the folder a wrapper sets holds for it too.
        let around = std::mem::replace(&mut self.under, under);
        self.note_sets();
        let first = self.reading.sets.len();
        let scope = self.scope.clone();
        self.scope.news.clone_from(&peeled.assigns);
        if !own_home {
            self.scope.real_home();
        }
        if let Some(dir) = &peeled.dir {
            self.scope.dir = dir.exact.then(|| self.scope.moved(&dir.text)).flatten();
        }
        if peeled.given.is_some() {
            self.scope.args.clone_from(&peeled.given);
        }
        let mut scripts = std::mem::take(&mut peeled.scripts);
        // `cat > x.sh <<EOF … EOF; sh x.sh`
        scripts.extend(match &peeled.script_file {
            Some(file) => self.scope.held(&file.text),
            None => peeled.words.first().and_then(|file| self.scope.started(file)),
        });
        let stdin = std::mem::replace(&mut self.stdin, found.fed.clone());
        for script in &scripts {
            self.inside(script);
        }
        self.stdin = None;
        if peeled.reads_script_from_stdin {
            match (&found.fed, &found.substituted) {
                (Some(text), _) | (None, Some(text)) => self.inside(&text.clone()),
                (None, None) => self.unread(Unread::Program),
            }
        }
        let fed = found.fed.as_deref().or(found.substituted.as_deref());
        let held = |name: &str| self.scope.held(name);
        let (code, does) = inline::effects(&peeled.words, fed, &held);
        for script in does.scripts {
            self.inside(&script);
        }
        let known = peeled.also.is_empty() && peeled.evals.is_empty() && scripts.is_empty();
        // In a text that is only guessed to be a command, one more guess is
        // one too many: `never run git push --force` is a sentence.
        let known = known && !self.guessing;
        if known && code.is_none() && called.is_none() {
            self.scope.real_home();
            for (text, asked) in programs::may_run(&peeled.words, !self.limits.own_run_texts) {
                self.guess(text, asked);
            }
        }
        let search = code.is_none() && called.is_none() && !self.in_arguments && !self.guessing;
        let started =
            search.then(|| programs::may_start(&peeled.words, self.limits.known)).flatten();
        let in_arguments = std::mem::replace(&mut self.in_arguments, started.is_some());
        let files = does.files.into_iter().map(|file| (vec![Word::plain(":")], vec![file]));
        let also = peeled.also.drain(..).chain(started);
        let commands = also.chain(does.commands).map(|words| (words, Vec::new()));
        for (words, redirects) in commands.chain(files).collect::<Vec<_>>() {
            // `find -exec find -exec …`
            if self.depth >= self.limits.depth {
                self.reading.gave_up = true;
                break;
            }
            self.depth += 1;
            self.alone(|reader| {
                reader.finish(Found { words, redirects, ..Found::default() }, Joint::First);
            });
            self.depth -= 1;
        }
        self.in_arguments = in_arguments;
        let under = std::mem::replace(&mut self.under, around);
        let dir = self.scope.leave_for(scope).dir;
        self.end_sets(first);

        self.stdin.clone_from(&found.fed);
        for script in std::mem::take(&mut peeled.evals) {
            self.here(&script);
        }
        self.stdin = stdin;
        if peeled.words.is_empty() {
            return;
        }
        let run = Run {
            code,
            words: peeled.words,
            redirects: found.redirects,
            assigns: peeled.assigns,
            fed: found.fed,
            dir,
            under,
            joint,
            is_function: called.is_some(),
            depth: self.depth,
        };
        self.note_sets();
        for (file, text, adds) in written(&run) {
            self.scope.write(&file, text, adds);
        }
        self.scope.follow(&run);
        self.reading.runs.push(run);
    }
}

/// The parts of a command before wrappers are peeled.
#[derive(Default)]
struct Found {
    words: Vec<Word>,
    /// `NAME=value`, and whether it was `NAME+=value`.
    sets: Vec<(String, Word, bool)>,
    redirects: Vec<Redirect>,
    fed: Option<String>,
    /// What a redirection makes its standard input, and whether that is
    /// known: `<<EOF`, `< file`.
    input: Option<Option<String>>,
    /// What `<(…)` holds: `bash <(echo 'rm -rf ~')`.
    substituted: Option<String>,
}

/// What a here-document says once the shell has read its backslashes.
fn unescaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match (c, chars.peek()) {
            ('\\', Some('\n')) => {
                chars.next();
            }
            ('\\', Some(next @ ('\\' | '$' | '`'))) => {
                out.push(*next);
                chars.next();
            }
            _ => out.push(c),
        }
    }
    out
}

/// The files that a command fills with text that is written out in full:
/// `cat <<EOF > x.sh`, `echo … > x.sh`, `tee x.sh <<EOF`. Also says whether
/// the text comes after what is there.
fn written(run: &Run) -> Vec<(String, String, bool)> {
    let into = run.redirects.iter().filter(|r| r.kind != RedirectKind::Read);
    let into = into.map(|r| (&r.target, r.kind == RedirectKind::Append));
    let is_option = |word: &&Word| word.text.starts_with('-');
    let files: Vec<(&Word, bool)> = match run.program() {
        "tee" => {
            let adds = run.args().iter().filter(is_option).any(|w| w.text.contains('a'));
            let named = run.args().iter().filter(|word| !is_option(word));
            into.chain(named.map(|word| (word, adds))).collect()
        }
        _ => into.collect(),
    };
    if files.is_empty() {
        return Vec::new();
    }
    let text = output_of(&[Run { redirects: Vec::new(), ..run.clone() }]);
    text.map_or(Vec::new(), |text| {
        files.iter().map(|(file, adds)| (file.text.clone(), text.clone(), *adds)).collect()
    })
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
            let text = match words.as_slice() {
                // The format is said again for each word.
                [format, said @ ..]
                    if !said.is_empty()
                        && run.program() == "printf"
                        && format.matches('%').count() == 1
                        && format.contains("%s") =>
                {
                    said.iter().map(|word| format.replace("%s", word)).collect()
                }
                _ => words.join(" "),
            };
            let text = text.replace("\\n", "\n").replace("%s", "");
            // `\0` ends a name for `xargs -0`, and `\033` is a color.
            let mut parts = text.split("\\0");
            let mut all = parts.next().unwrap_or("").to_owned();
            for part in parts {
                let is_number = part.starts_with(|c: char| c.is_ascii_digit());
                all.push_str(if is_number { "\\0" } else { "\0" });
                all.push_str(part);
            }
            Some(all)
        }
        "tee" => run.fed.clone(),
        "cat" if run.args().iter().all(|w| w.text.starts_with('-')) => run.fed.clone(),
        _ => None,
    }
}

/// A word that rv cannot tell, and the text it comes from.
fn unknown(source: &str) -> Word {
    Word { text: UNKNOWN.to_owned(), source: source.to_owned(), exact: false }
}

/// What `xargs` is handed by the commands of a pipe before it: what `find`
/// finds, or something unknown that is spelled as `$(…)` would be.
fn handed_on(runs: &[Run], commands: &[ast::Command]) -> Vec<Word> {
    if let Some(run) = runs.last()
        && matches!(run.program(), "find" | "gfind" | "fd" | "fdfind")
    {
        return crate::found(&run.words);
    }
    let text: Vec<String> = commands.iter().map(ToString::to_string).collect();
    vec![unknown(&format!("$({})", text.join(" | ")))]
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
