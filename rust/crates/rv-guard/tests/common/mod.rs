//! Asks the guard about a command, from a project in a home that is not
//! there.

#![allow(missing_docs, dead_code)]

use std::collections::BTreeSet;
use std::path::PathBuf;

use rv_core::{CallKind, Config, Host, Judgement, ToolCall};
use rv_guard::{Around, judge_by};
use rv_packs::{Choices, PACKS};

/// The answer today, whatever the owner chooses later.
pub(crate) fn ask(command: &str, packs: BTreeSet<String>) -> Judgement {
    judge_by(&call(command), &around(packs), Choices::default())
}

pub(crate) fn call(command: &str) -> ToolCall {
    ToolCall {
        host: Host::Claude,
        session: None,
        cwd: Some(PathBuf::from("/Users/ann/work/app")),
        kind: CallKind::Shell(command.to_owned()),
    }
}

pub(crate) fn around(packs: BTreeSet<String>) -> Around {
    Around {
        config: Config { packs },
        home: PathBuf::from("/Users/ann"),
        rv_root: PathBuf::from("/Users/ann/.rv2"),
        project: Some(PathBuf::from("/Users/ann/work/app")),
    }
}

pub(crate) fn every_pack() -> BTreeSet<String> {
    PACKS.iter().map(|pack| pack.id.to_owned()).collect()
}

/// `rm -rf ~  [places/delete-home]`, for a test that fails.
pub(crate) fn shown(command: &str, judged: &Judgement) -> String {
    let rules: Vec<&str> = judged.rules.iter().map(rv_core::RuleId::as_str).collect();
    format!("{command:?}  {rules:?}")
}
