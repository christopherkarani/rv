//! Every rule against its own examples, and against the house style.

#![allow(clippy::unwrap_used, clippy::indexing_slicing)]

use std::collections::BTreeSet;

use rv_packs::{Choices, PACKS, Pack, Rule, Tool, called, hits};
use rv_shell::{Limits, read};

const TODAY: Choices = Choices { stop_more: false, run_more: false };
const STOP_MORE: Choices = Choices { stop_more: true, run_more: false };
const RUN_MORE: Choices = Choices { stop_more: false, run_more: true };

fn rules() -> impl Iterator<Item = (&'static Pack, &'static Tool, &'static Rule)> {
    PACKS.iter().flat_map(|pack| {
        pack.tools
            .iter()
            .flat_map(move |tool| tool.rules.iter().map(move |rule| (pack, tool, rule)))
    })
}

/// The rules, of all packs, that stop a command.
fn stopped_by(command: &str, choices: Choices) -> Vec<&'static str> {
    let reading = read(command, &Limits::default());
    assert!(reading.unread.is_empty(), "does not parse: {command}");
    let hits = reading.runs.iter().flat_map(|run| hits(run, &|_| true, choices));
    hits.map(|hit| hit.rule.id).collect()
}

#[test]
fn rules_stop_what_they_say() {
    let mut wrong = Vec::new();
    for (_, _, rule) in rules() {
        for command in rule.stops {
            if !stopped_by(command, STOP_MORE).contains(&rule.id) {
                wrong.push(format!("{} lets run: {command}", rule.id));
            }
            if stopped_by(command, TODAY).contains(&rule.id) == rule.proposed {
                wrong.push(format!("{} is or is not only proposed: {command}", rule.id));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn look_alikes_run() {
    let mut wrong = Vec::new();
    for (_, _, rule) in rules() {
        let instead = rule.instead.map(|instead| instead.command);
        for command in rule.runs.iter().copied().chain(instead) {
            let rules = stopped_by(command, STOP_MORE);
            if !rules.is_empty() {
                wrong.push(format!("{rules:?} stops: {command}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn what_is_in_question_runs_when_the_owner_says_so() {
    for command in
        ["git branch -d x", "git clean -fdX", "git clean -Xf", "wipefs /dev/sda", "wipefs $D"]
    {
        assert_eq!(stopped_by(command, TODAY).len(), 1, "{command}");
        assert!(stopped_by(command, RUN_MORE).is_empty(), "{command}");
    }
    for command in [
        "git branch -D x",
        "git branch -df x",
        "git clean -fdx",
        "git clean -fd",
        "wipefs -a /dev/sda",
    ] {
        assert_eq!(stopped_by(command, RUN_MORE).len(), 1, "{command}");
    }
}

#[test]
fn a_pack_is_found_by_the_words_people_use() {
    for (word, id) in [
        ("git", "git"),
        ("postgres", "databases"),
        ("psql", "databases"),
        ("k8s", "kubernetes"),
        ("Helm", "kubernetes"),
        ("tofu", "terraform"),
        ("gcp", "google"),
        ("podman", "docker"),
        ("gh", "github"),
        ("az", "azure"),
    ] {
        assert_eq!(called(word).map(|pack| pack.id), Some(id), "{word}");
    }
    assert!(called("").is_none() && called("nothing").is_none());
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
