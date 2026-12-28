//! What a job is called when rv does not know what the person asked: by what
//! came of it.

use super::story::{self, Deed, tested};
use super::world::{Did, Job, Step, files, much_of, named, seconds};
use crate::look::{count, lower};

/// A longer wait is worth a word.
const LONG: i64 = 60 * 60;
/// Enough commands to tell what most of them were.
const SOME: usize = 100;

/// What a job is named after, with the steps that made it.
struct Main<'a> {
    says: String,
    steps: Vec<&'a Step>,
    of: Of,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Of {
    Home,
    Commits,
    Files,
    Removed,
    Builds,
    Tests,
    Looks,
    GitHub,
    Other,
}

impl Job {
    /// Names it, unless the person did.
    pub(super) fn name_itself(&mut self) {
        if self.more.is_empty() {
            (self.ask, self.also) = names(self);
        }
    }
}

/// The name, and what goes on with it.
fn names(job: &Job) -> (String, String) {
    let own: Vec<&Step> = job.own().filter(|step| !step.is_stop()).collect();
    let Some(main) = main_of(job, &own) else {
        let stops: Vec<&Step> = job.stops().collect();
        let says = match (story::stopped(&stops), job.works()) {
            (Some(says), _) => says,
            (None, true) => "Just started".to_owned(),
            (None, false) => "Ended without a step".to_owned(),
        };
        return (says, String::new());
    };
    let also = goes_on(job, &own, &main);
    (main.says, also)
}

fn main_of<'a>(job: &'a Job, own: &[&'a Step]) -> Option<Main<'a>> {
    let good = || own.iter().copied().filter(|step| !step.has_failed());
    let with = |is: &dyn Fn(&Step) -> bool| good().filter(|step| is(step)).collect::<Vec<_>>();
    if let Some(home) = job.landing() {
        let much = files(home.back.as_ref().and_then(|back| back.files).unwrap_or(job.files.len()));
        let says = format!("Brought {much} home from its box");
        return Some(Main { says, steps: vec![home], of: Of::Home });
    }
    let commits = with(&|step| matches!(step.deed(), Deed::Commit { .. }));
    if !commits.is_empty() {
        return Some(Main { says: story::committed(&commits), steps: commits, of: Of::Commits });
    }
    let pushes = with(&|step| matches!(step.deed(), Deed::Push { .. }));
    if let Some(Deed::Push { what, .. }) = pushes.last().map(|step| step.deed()) {
        let to = what.as_ref().map(|what| format!(" to {what}")).unwrap_or_default();
        let says = format!("Pushed{to}{}", story::times(pushes.len()));
        return Some(Main { says, steps: pushes, of: Of::Other });
    }
    let writes = with(&|step| step.did == Did::Wrote || !step.changes.is_empty());
    if !job.files.is_empty() {
        return Some(Main { says: changed(job), steps: writes, of: Of::Files });
    }
    let backs: Vec<&Step> = own.iter().copied().filter(|step| step.back.is_some()).collect();
    if !backs.is_empty() {
        let is_removed = backs.iter().all(|step| *step.deed() == Deed::Remove);
        let does = if is_removed { "Removed" } else { "Changed" };
        let says = format!("{does} {}", much_of(&backs));
        return Some(Main { says, steps: backs, of: Of::Removed });
    }
    let builds = with(&|step| *step.deed() == Deed::Build);
    if !builds.is_empty() {
        let builds: Vec<&Step> =
            own.iter().copied().filter(|step| *step.deed() == Deed::Build).collect();
        let many =
            if builds.len() > 1 { format!(", {} times", builds.len()) } else { String::new() };
        return Some(Main { says: format!("Built the app{many}"), steps: builds, of: Of::Builds });
    }
    let tests: Vec<&Step> = own.iter().copied().filter(|step| *step.deed() == Deed::Test).collect();
    if !tests.is_empty() {
        return Some(Main { says: story::tests(&tests), steps: tests, of: Of::Tests });
    }
    let github: Vec<&Step> = own.iter().copied().filter(|step| asks_github(step)).collect();
    if let Some((says, steps)) = story::gist(own).filter(|(_, steps)| steps.len() >= github.len()) {
        return Some(Main { says, steps, of: Of::Other });
    }
    if !github.is_empty() {
        let many = if github.len() > 1 { story::times(github.len()) } else { " once".to_owned() };
        return Some(Main { says: format!("Asked GitHub{many}"), steps: github, of: Of::GitHub });
    }
    let says = format!("Looked around in {}", count(own.len(), "step", "steps"));
    (!own.is_empty()).then(|| Main { says, steps: own.to_vec(), of: Of::Looks })
}

fn asks_github(step: &Step) -> bool {
    let is_about_builds = matches!(step.deed(), Deed::LookAtBuilds | Deed::Wait | Deed::ReadBuild);
    is_about_builds && step.what.contains("gh ")
}

/// `Changed part-1.ts and 23 more in src`
fn changed(job: &Job) -> String {
    let mut all: Vec<_> = job.files.iter().collect();
    all.sort_by_key(|file| std::cmp::Reverse(file.added + file.removed));
    let folder = |path: &str| path.rsplit_once('/').map(|(folder, _)| folder.to_owned());
    let name = |path: &str| path.rsplit('/').next().unwrap_or(path).to_owned();
    let first = all.first().map(|file| &*file.path).unwrap_or_default();
    let of = folder(first).filter(|of| {
        !of.is_empty() && all.iter().all(|file| folder(&file.path).as_ref() == Some(of))
    });
    let names: Vec<String> = all.iter().map(|file| name(&file.path)).collect();
    match (&*names, of) {
        ([one, rest @ ..], Some(of)) if rest.len() > 1 => {
            format!("Changed {one} and {} more in {of}", rest.len())
        }
        ([one, two, rest @ ..], None) if !rest.is_empty() => {
            format!("Changed {one}, {two} and {} more", rest.len())
        }
        _ => format!("Changed {}", crate::look::and(&names)),
    }
}

/// What else there is to say, beginning with `then`, `and` or `after`.
fn goes_on(job: &Job, own: &[&Step], main: &Main<'_>) -> String {
    let is_main = |step: &Step| main.steps.iter().any(|one| one.id == step.id);
    let rest = own.iter().filter(|step| !is_main(step)).count();
    match main.of {
        Of::Home if own.is_empty() => return "no command ran outside it".to_owned(),
        Of::Looks => return mostly(own),
        Of::GitHub => return "about its builds".to_owned(),
        Of::Builds if main.steps.len() > 1 => {
            let last = main.steps.last().filter(|step| step.known.does.tells);
            match last.and_then(|step| step.failed) {
                Some(true) => return "the last build failed".to_owned(),
                Some(false) => return "the last build worked".to_owned(),
                None => {}
            }
        }
        _ => {}
    }
    let last = |is: &dyn Fn(&Step) -> bool| own.iter().rposition(|step| is(step));
    let tests: Vec<&Step> = own.iter().copied().filter(|step| tested(step).is_some()).collect();
    if main.of != Of::Tests && !tests.is_empty() {
        // A box comes home after all of it.
        let is_after = main.of != Of::Home && last(&|step| tested(step).is_some()) > last(&is_main);
        let how = if is_after { "then" } else { "and" };
        return format!("{how} {}", lower(&story::tests(&tests)));
    }
    let gone = own.iter().filter(|step| step.back.is_some() && *step.deed() == Deed::Remove);
    let mut gone: Vec<String> =
        gone.filter_map(|step| step.back.as_ref()).flat_map(|back| back.names.clone()).collect();
    gone.sort();
    gone.dedup();
    if !gone.is_empty() && (main.of != Of::Removed || rest == 0) {
        let names = named(&gone);
        return if main.of == Of::Removed { names } else { format!("and removed {names}") };
    }
    if rest == 0 {
        return String::new();
    }
    let begins = own.iter().position(|step| is_main(step)).unwrap_or(0);
    if begins == rest {
        return format!("after {}", count(rest, "step", "steps"));
    }
    let waited: i64 = job
        .story
        .iter()
        .filter(|one| one.says.starts_with("Waited"))
        .map(|one| seconds(one.at, one.to))
        .sum();
    let waited = if waited >= LONG {
        format!(", {} h of them waiting", (waited + LONG / 2) / LONG)
    } else {
        String::new()
    };
    format!("and {}{waited}", count(rest, "more step", "more steps"))
}

/// `mostly git log and grep`, `git status and ls`
fn mostly(own: &[&Step]) -> String {
    let mut all: Vec<(String, usize)> = Vec::new();
    for step in own.iter().skip(own.len().saturating_sub(SOME)) {
        let does = match step.did {
            Did::Read => "reading".to_owned(),
            Did::Ran => program(step.brief()),
            _ => continue,
        };
        match all.iter_mut().find(|(one, _)| *one == does) {
            Some((_, many)) => *many += 1,
            None if !does.is_empty() => all.push((does, 1)),
            None => {}
        }
    }
    all.sort_by_key(|(_, many)| std::cmp::Reverse(*many));
    let most = if all.len() > 2 { "mostly " } else { "" };
    let names: Vec<String> = all.into_iter().take(2).map(|(name, _)| name).collect();
    if names.is_empty() { String::new() } else { format!("{most}{}", crate::look::and(&names)) }
}

/// `git log` of `git log --oneline, ls`
fn program(brief: &str) -> String {
    let first = brief.split(',').next().unwrap_or(brief);
    if first.starts_with("a ") {
        return first.to_owned();
    }
    let is_name = |word: &&str| {
        !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
    };
    let mut words = first.split_whitespace();
    let program = words.next().filter(is_name).unwrap_or_default();
    match words.next().filter(is_name).filter(|word| !word.starts_with('-')) {
        Some(second) if matches!(program, "git" | "gh" | "docker" | "kubectl") => {
            format!("{program} {second}")
        }
        _ => program.to_owned(),
    }
}

#[cfg(test)]
mod tests;
