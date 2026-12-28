//! A command line read by its tool's grammar.

use std::cmp::Reverse;

use rv_shell::{Run, Word};

use crate::address::Facts;
use crate::grammar::{Entry, Grammar, Style, Value, one_dash, short};

/// A command as its program reads it: sub-command, options, words.
pub struct Call<'r> {
    /// The command as it was written.
    pub run: &'r Run,
    grammar: &'r Grammar,
    facts: &'r Facts<'r>,
    /// The sub-command that the program's own name stands for.
    means: &'static str,
    options: Vec<Given<'r>>,
    words: Vec<&'r Word>,
    /// How many words stand in front of `--`.
    dashes: Option<usize>,
    help: bool,
    /// How many words the sub-command took that a rule asked about last.
    entered: usize,
}

/// An option on the command line.
struct Given<'r> {
    entry: Entry,
    value: Option<&'r str>,
    /// `--no-force`, `--force=false`.
    off: bool,
}

/// Programs whose `-h` shows help wherever it stands. To others it is a host,
/// or it halts the computer.
const H_IS_HELP: [&str; 13] = [
    "gh", "az", "git", "kubectl", "helm", "docker", "podman", "gcloud", "supabase", "wrangler",
    "vercel", "pulumi", "neonctl",
];

impl<'r> Call<'r> {
    pub(crate) fn read(
        run: &'r Run,
        grammar: &'r Grammar,
        means: &'static str,
        facts: &'r Facts<'r>,
    ) -> Self {
        let mut call = Self {
            run,
            grammar,
            facts,
            means,
            options: Vec::new(),
            words: Vec::with_capacity(run.words.len()),
            dashes: None,
            help: false,
            entered: 0,
        };
        let mut tables = call.tables();
        let mut rest = run.args().iter();
        while let Some(word) = rest.next() {
            let text = word.text.as_str();
            let is_option = grammar.style != Style::Words
                && call.dashes.is_none()
                && text.len() > 1
                && text.starts_with('-');
            if !is_option {
                call.words.push(word);
                if call.dashes.is_none() {
                    tables = call.tables();
                }
            } else if text == "--" {
                call.dashes = Some(call.words.len());
            } else if call.option(text, &tables) {
                call.last_takes(rest.next());
            }
        }
        call
    }

    /// The lists of options that count after the words so far.
    fn tables(&self) -> Vec<&'static str> {
        let fits = |(path, options): &(&str, &'static str)| {
            self.leads(path).map(|_| (Reverse(path.split(' ').count()), *options))
        };
        let mut own: Vec<_> = self.grammar.commands.iter().filter_map(fits).collect();
        own.sort_by_key(|(length, _)| *length);
        own.into_iter().map(|(_, options)| options).chain([self.grammar.options]).collect()
    }

    /// Notes an option down. Says whether the next word is its value.
    fn option(&mut self, text: &'r str, tables: &[&'static str]) -> bool {
        let long = text.starts_with("--");
        let short_help = text == "-h" && H_IS_HELP.contains(&self.run.program());
        self.help |= text == "--help" || !long && text == "-help" || short_help;
        if !long && self.grammar.style != Style::OneDash {
            return self.letters(text.get(1..).unwrap_or(""), tables);
        }
        let (name, value) = text.split_once('=').map_or((text, None), |(n, v)| (n, Some(v)));
        let mut off = false;
        let entry = if self.grammar.style == Style::OneDash {
            one_dash(tables, name.trim_start_matches('-'))
        } else {
            self.grammar.long(tables, name).or_else(|| {
                off = true;
                self.grammar.long(tables, &format!("--{}", name.strip_prefix("--no-")?))
            })
        };
        let Some(entry) = entry else { return false };
        off |= entry.value != Value::Needed
            && value.is_some_and(|v| ["false", "0", "f", "none"].contains(&v));
        self.options.push(Given { entry, value, off });
        entry.value == Value::Needed && value.is_none() && !off
    }

    /// `-xdf`, `-ofile`, `-o file`.
    fn letters(&mut self, letters: &'r str, tables: &[&'static str]) -> bool {
        for (at, letter) in letters.char_indices() {
            let Some(entry) = short(tables, letter) else { continue };
            let rest = letters.get(at + letter.len_utf8()..).unwrap_or("");
            let value = (entry.value != Value::None && !rest.is_empty())
                .then(|| rest.strip_prefix('=').unwrap_or(rest));
            self.options.push(Given { entry, value, off: false });
            if entry.value != Value::None {
                return entry.value == Value::Needed && value.is_none();
            }
        }
        false
    }

    fn last_takes(&mut self, word: Option<&'r Word>) {
        if let Some(last) = self.options.last_mut() {
            last.value = word.map(|w| w.text.as_str());
        }
    }

    /// How many words the sub-command takes, when this is it.
    fn leads(&self, path: &str) -> Option<usize> {
        let mut words = self.words.iter().take(self.dashes.unwrap_or(usize::MAX));
        let mut said = self.means.split_whitespace();
        let mut taken = 0;
        for name in path.split_whitespace() {
            if let Some(word) = said.next() {
                self.grammar.is_named(word, name).then_some(())?;
                continue;
            }
            let mut word = words.next()?;
            taken += 1;
            while taken == 1 && self.grammar.skipped.split('|').any(|skip| skip == word.text) {
                word = words.next()?;
                taken += 1;
            }
            self.grammar.is_named(&word.text, name).then_some(())?;
        }
        Some(taken)
    }

    /// Whether this is the sub-command. The words after it are then what
    /// [`words`](Self::words) gives.
    pub(crate) fn enter(&mut self, path: &str) -> bool {
        if self.help {
            return false;
        }
        let taken = self.leads(path);
        self.entered = taken.unwrap_or(0);
        taken.is_some()
    }

    /// The words after the sub-command, without options and their values.
    #[must_use]
    pub fn words(&self) -> &[&'r Word] {
        self.words.get(self.entered..).unwrap_or(&[])
    }

    /// The words behind `--`.
    #[must_use]
    pub fn after_dashes(&self) -> &[&'r Word] {
        self.dashes.and_then(|at| self.words.get(at..)).unwrap_or(&[])
    }

    /// Whether one of these options is given and on: `-f|--dry-run=client`.
    #[must_use]
    pub fn has(&self, options: &str) -> bool {
        options.split('|').filter(|option| !option.is_empty()).any(|option| {
            match option.split_once('=') {
                Some((name, value)) => self.values(name).any(|v| v.eq_ignore_ascii_case(value)),
                None => self.options(option).last().is_some_and(|given| !given.off),
            }
        })
    }

    /// The values given for an option.
    pub fn values(&self, name: &str) -> impl Iterator<Item = &'r str> {
        self.options(name).filter_map(|given| given.value)
    }

    /// What the command sets a variable to.
    #[must_use]
    pub fn given(&self, variable: &str) -> Option<String> {
        (self.facts.given)(variable)
    }

    /// Whether the project's settings put this variable's database on another
    /// computer.
    #[must_use]
    pub fn is_far(&self, variable: &str) -> bool {
        (self.facts.far)(variable)
    }

    fn options(&self, name: &str) -> impl Iterator<Item = &Given<'r>> {
        self.options.iter().filter(move |given| given.entry.is(name))
    }
}
