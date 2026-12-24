//! Every rule against its own examples, and against the house style.

#![allow(clippy::unwrap_used, clippy::indexing_slicing)]

use std::collections::BTreeSet;

use rv_packs::{Hit, PACKS, Pack, Rule, Tool, hits, matching};
use rv_shell::{Limits, Run, read};

type Ask = fn(&Run, &dyn Fn(&str) -> bool) -> Vec<Hit>;

fn rules() -> impl Iterator<Item = (&'static Pack, &'static Tool, &'static Rule)> {
    PACKS.iter().flat_map(|pack| {
        pack.tools
            .iter()
            .flat_map(move |tool| tool.rules.iter().map(move |rule| (pack, tool, rule)))
    })
}

fn all(command: &str, ask: Ask) -> Vec<Hit> {
    let reading = read(command, &Limits::default());
    assert!(reading.unread.is_empty(), "does not parse: {command}");
    reading.runs.iter().flat_map(|run| ask(run, &|_| true)).collect()
}

fn ids(hits: &[Hit]) -> Vec<&str> {
    hits.iter().map(|hit| hit.rule.id).collect()
}

#[test]
fn rules_stop_what_they_say() {
    let mut wrong = Vec::new();
    for (_, _, rule) in rules() {
        for command in rule.stops {
            let found = all(command, matching);
            if !ids(&found).contains(&rule.id) {
                wrong.push(format!("{} lets run: {command}", rule.id));
            }
            if rule.proposed && ids(&all(command, hits)).contains(&rule.id) {
                wrong.push(format!("{} is only proposed, but stops: {command}", rule.id));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn look_alikes_run() {
    let mut wrong = Vec::new();
    for (_, _, rule) in rules() {
        for command in rule.runs {
            let found = all(command, matching);
            if !found.is_empty() {
                wrong.push(format!("{:?} stops: {command}", ids(&found)));
            }
        }
        if let Some(instead) = rule.instead {
            let found = all(instead.command, hits);
            if !found.is_empty() {
                wrong.push(format!("{:?} stops its own way out: {}", ids(&found), instead.command));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn rules_are_written_alike() {
    for (pack, _, rule) in rules() {
        let id = rule.id;
        let kebab = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-';
        let (folder, name) = id.split_once('/').unwrap();
        assert_eq!(folder, pack.id, "{id}");
        assert!(name.chars().all(kebab), "{id}");
        assert!(rule.harm.starts_with(|c: char| c.is_lowercase()), "{id}: {}", rule.harm);
        assert!(!rule.harm.ends_with('.') && rule.harm.len() <= 80, "{id}: {}", rule.harm);
        assert!(!rule.source.is_empty() && !rule.shapes.is_empty(), "{id}");
        assert!(!rule.stops.is_empty() && !rule.runs.is_empty(), "{id}");
    }
}

#[test]
fn an_id_means_one_thing() {
    let harms: BTreeSet<_> = rules().map(|(_, _, rule)| (rule.id, rule.harm)).collect();
    let ids: BTreeSet<_> = rules().map(|(_, _, rule)| rule.id).collect();
    assert_eq!(harms.len(), ids.len());
}

/// An option that no grammar lists would never match.
#[test]
fn rules_ask_for_options_their_tool_has() {
    let listed = |tool: &Tool| {
        let own = tool.grammar.commands.iter().map(|(_, options)| *options);
        let all: Vec<&str> = own.chain([tool.grammar.options]).collect();
        let names = |options: &&str| -> Vec<String> {
            let names = options.split_whitespace().flat_map(|o| o.split('|'));
            names.map(|n| n.trim_end_matches(['[', '=', ']']).to_owned()).collect()
        };
        all.iter().flat_map(names).collect::<BTreeSet<_>>()
    };
    for (_, _, rule) in rules() {
        let users = rules().filter(|(_, _, other)| other.id == rule.id);
        let known: BTreeSet<String> = users.flat_map(|(_, tool, _)| listed(tool)).collect();
        for shape in rule.shapes {
            for options in [shape.with, shape.unless] {
                for option in options.split([' ', '|']).filter(|o| !o.is_empty()) {
                    let name = option.split('=').next().unwrap();
                    assert!(known.contains(name), "{}: {name} is in no grammar", rule.id);
                }
            }
        }
    }
}
