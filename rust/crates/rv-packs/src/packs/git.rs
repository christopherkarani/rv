//! Git: uncommitted work, and commits that the remote or a branch holds.

use rv_shell::{START, TOP, Word};

use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "git",
    title: "Git",
    also: &[],
    always_on: true,
    tools: &[Tool::new(&["git"], GRAMMAR, RULES)],
};

// gitcli(7): "Commands that support the enhanced option parser accepts unique
// prefix of a long option as if it is fully spelled out."
const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "-C= -c= --exec-path[=] --html-path --man-path --info-path -p|--paginate -P|--no-pager \
     --git-dir= --work-tree= --namespace= --config-env= --super-prefix= --attr-source= --bare \
     --no-replace-objects --no-lazy-fetch --no-optional-locks --no-advice --literal-pathspecs \
     --glob-pathspecs --noglob-pathspecs --icase-pathspecs --list-cmds=",
)
.commands(&[
    (
        "reset",
        "--soft --mixed --hard --merge --keep --recurse-submodules[=] -q|--quiet --refresh \
         -p|--patch -N|--intent-to-add -U|--unified= --inter-hunk-context= --pathspec-from-file= \
         --pathspec-file-nul",
    ),
    (
        "checkout",
        "-q|--quiet --progress -f|--force -2|--ours -3|--theirs -b= -B= -t|--track[=] --guess -l \
         -d|--detach --orphan= --ignore-skip-worktree-bits -m|--merge --conflict= -p|--patch \
         -U|--unified= --inter-hunk-context= --ignore-other-worktrees --overwrite-ignore \
         --recurse-submodules[=] --overlay --pathspec-from-file= --pathspec-file-nul",
    ),
    (
        "switch",
        "-c|--create= -C|--force-create= -d|--detach --guess -f|--force --discard-changes \
         -m|--merge --conflict= -q|--quiet --progress -t|--track[=] --orphan= \
         --ignore-other-worktrees --recurse-submodules[=] --overwrite-ignore",
    ),
    (
        "restore",
        "-s|--source= -p|--patch -U|--unified= --inter-hunk-context= -W|--worktree -S|--staged \
         -q|--quiet --progress -2|--ours -3|--theirs -m|--merge --conflict= --ignore-unmerged \
         --ignore-skip-worktree-bits --recurse-submodules[=] --overlay --pathspec-from-file= \
         --pathspec-file-nul",
    ),
    ("clean", "-d -f|--force -i|--interactive -n|--dry-run -q|--quiet -e|--exclude= -x -X"),
    (
        "stash",
        "-m|--message= -q|--quiet -p|--patch -S|--staged -k|--keep-index -u|--include-untracked \
         -a|--all --pathspec-from-file= --pathspec-file-nul",
    ),
    (
        "branch",
        "-d|--delete -D -f|--force -m|--move -M -c|--copy -C --create-reflog --color[=] \
         -i|--ignore-case --omit-empty --column[=] --sort= -r|--remotes -a|--all -l|--list \
         --show-current -v|--verbose -q|--quiet --abbrev[=] -t|--track[=] --set-upstream \
         --recurse-submodules -u|--set-upstream-to= --unset-upstream --edit-description \
         --contains|--with= --no-contains|--without= --merged= --no-merged= --points-at= --format=",
    ),
    (
        "push",
        "--all --branches --prune --mirror -n|--dry-run --porcelain -d|--delete --tags \
         --follow-tags --signed[=] --atomic -o|--push-option= --receive-pack|--exec= \
         --force-with-lease[=] -f|--force --force-if-includes --repo= -u|--set-upstream --thin \
         -q|--quiet -v|--verbose --progress --recurse-submodules= --verify -4|--ipv4 -6|--ipv6",
    ),
    (
        "send-pack",
        "--receive-pack|--exec= --all --stdin --dry-run --force -v|--verbose --thin --atomic \
         --signed[=] --push-option= --mirror --force-with-lease[=] --force-if-includes \
         --remote= --stateless-rpc --helper-status -q|--quiet --progress",
    ),
    (
        "worktree add",
        "-f|--force -b= -B= -d|--detach --checkout --guess-remote --relative-paths --track --lock \
         --reason= --orphan -q|--quiet",
    ),
]);

const SET_ASIDE: &str = "sets them aside; git stash pop brings them back";
const MOVES_BRANCH: &str = "moves a branch to another commit, away from the ones it holds";
const KEEPS_BRANCH: &str = "starts a branch of its own and leaves the old one alone";

const RULES: &[Rule] = &[
    rule("git/discard-changes", "throws away changes you haven't committed")
        .on(&[
            on("reset").with("--hard|--merge"),
            on("checkout").with("--force").when(switches),
            on("checkout").unless("--patch").when(|call| reaches_unnamed(call, 1)),
            on("switch").with("--force|--discard-changes"),
            on("restore").unless("--patch|--staged").when(|call| reaches_unnamed(call, 0)),
            on("restore")
                .with("--staged --worktree")
                .unless("--patch")
                .when(|call| reaches_unnamed(call, 0)),
        ])
        .instead("git stash -u", SET_ASIDE)
        .source(
            "git-reset(1) --hard, --merge; git-checkout(1) --force and \"git checkout [--] \
             <pathspec>\"; git-switch(1) --discard-changes; git-restore(1) --worktree; \
             gitglossary(7) pathspec",
        )
        .stops(&[
            "git reset --hard",
            "git reset --hard origin/main",
            "git reset --merge",
            "git reset HEAD~1 --har",
            "git -C app -c core.pager=cat --no-pager reset -q --hard",
            "git --git-dir app/.git --work-tree app reset --hard",
            "git -c alias.undo='reset --hard' undo",
            "git checkout .",
            "git checkout -- .",
            "git checkout HEAD -- .",
            "git checkout main ./",
            "git checkout -- :/",
            "git checkout -- ':(top)'",
            "git checkout -- '*'",
            "git checkout -- *",
            "git checkout -- ':!notes.txt'",
            "git checkout \"$(git rev-parse --show-toplevel)\"",
            "git checkout -- $FILE",
            "git checkout main $FILE",
            "git checkout -- $(git diff --name-only)",
            "git diff --name-only | xargs git checkout --",
            "git checkout --pathspec-from-file=list",
            "git checkout --recurse-submodules -- lib",
            "git checkout --ignore-skip-worktree-bits -- a.rs",
            "git checkout -f",
            "git checkout -f main",
            "git checkout main --force",
            "git checkout -qf main",
            "git checkout -f -b new main",
            "git switch -f main",
            "git switch --discard-changes main",
            "git switch --dis main",
            "git restore .",
            "git restore --source=HEAD~1 .",
            "git restore -s HEAD~1 :/",
            "git restore --staged --worktree .",
            "git restore -SW .",
            "git restore \"$FILE\"",
        ])
        .runs(&[
            "git reset",
            "git reset --soft HEAD~1",
            "git reset --keep HEAD~1",
            "git reset --hard --help",
            "git reset -- --hard",
            "git log --grep='reset --hard'",
            "git commit -m 'git reset --hard'",
            "git checkout main",
            "git checkout -b force",
            "git checkout -- src/a.rs",
            "git checkout -- --force",
            "git checkout -f -- src/a.rs",
            "git checkout -f HEAD src/a.rs",
            "git checkout -p .",
            "git checkout -- '*.rs'",
            "git checkout -- src ':!src/a.rs'",
            "git checkout -- .gitignore",
            "git checkout $BRANCH",
            "git checkout --recurse-submodules main",
            "git switch -c f",
            "git switch -c -f",
            "git restore src/a.rs",
            "git restore --staged .",
            "git restore -S .",
            "git restore -p .",
            "git stash push -- .",
            "git add .",
        ]),
    rule("git/clean-everything", "deletes the files Git doesn't track, which it can't bring back")
        .on(&[
            on("clean")
                .with("--force")
                .unless("--dry-run|--interactive|-X")
                .when(cleans_everything),
            on("clean")
                .with("--force -X")
                .unless("--dry-run|--interactive")
                .when(cleans_everything)
                .in_question(),
            on("clean")
                .unless("--force|--dry-run|--interactive")
                .when(|call| cleans_everything(call) && force_is_not_required(call)),
        ])
        .instead(
            "git stash -u",
            "sets them aside with your other changes; git stash pop brings them back",
        )
        .source("git-clean(1) DESCRIPTION, --force, -x")
        .stops(&[
            "git clean -fd",
            "git clean -fdx",
            "git clean -xdf",
            "git clean -ffdx",
            "git clean -fdX",
            "git clean -f",
            "git clean -d --force",
            "git clean -d --f",
            "git clean -fd .",
            "git clean -fd -- :/",
            "git clean -fd -e .env",
            "git clean -fd --exclude .env",
            "git clean -n --no-dry-run -f",
            "git -c clean.requireForce=false clean -d",
        ])
        .runs(&[
            "git clean",
            "git clean -n",
            "git clean -fdn",
            "git clean -fd --dry-run",
            "git clean -d -e -f",
            "git clean -di",
            "git clean -fd build",
            "git clean -fdx -- target",
            "git -c clean.requireForce=true clean -d",
        ]),
    rule("git/clear-stashes", "deletes every stash, with the work in them")
        .on(&[on("stash clear")])
        .instead("git stash list", "shows what is in there; git stash drop deletes one of them")
        .source("git-stash(1) clear")
        .stops(&["git stash clear", "git -C app stash clear"])
        .runs(&[
            "git stash",
            "git stash drop",
            "git stash pop",
            "git stash push -m clear",
            "git stash push clear",
            "git stash -um clear",
        ]),
    rule("git/delete-branch", "deletes a branch, maybe with commits that only it has")
        .on(&[
            on("branch").with("-D").unless("--remotes"),
            on("branch").with("--delete --force").unless("--remotes"),
            on("branch").with("--delete").unless("--remotes").in_question(),
        ])
        .instead("git branch --merged", "shows the branches whose commits you already have here")
        .source("git-branch(1) --delete, -D")
        .stops(&[
            "git branch -d x",
            "git branch -D x",
            "git branch --delete --force x",
            "git branch --del x",
            "git branch -qD x y",
            "git branch x -D",
        ])
        .runs(&[
            "git branch",
            "git branch x",
            "git branch -- -D",
            "git branch -dr origin/x",
            "git branch --contains -D",
            "git branch -m old new",
            "git tag -d v1",
        ]),
    rule("git/move-branch", MOVES_BRANCH)
        .on(&[on("branch")
            .with("--force")
            .unless("--delete|-D|--move|-M|--copy|-C|--list")
            .word(|_| true)])
        .instead("git branch new-name", KEEPS_BRANCH)
        .source("git-branch(1) --force")
        .stops(&["git branch -f x HEAD~1", "git branch --force x", "git branch --forc x"])
        .runs(&[
            "git branch -M main",
            "git branch -f",
            "git branch -m -f old main",
            "git branch -C old new",
        ]),
    rule("git/restart-branch", MOVES_BRANCH)
        .on(&[
            on("checkout").with("-B"),
            on("switch").with("--force-create"),
            on("worktree add").with("-B"),
        ])
        .instead("git switch -c new-name", KEEPS_BRANCH)
        .source(
            "git-checkout(1) -B \"is equivalent to running git branch with -f\"; git-switch(1) \
             --force-create; git-worktree(1) -B",
        )
        .proposed()
        .stops(&[
            "git checkout -B x origin/x",
            "git checkout -Bx",
            "git switch -C x",
            "git switch --force-create=x",
            "git worktree add -B x ../x",
        ])
        .runs(&["git checkout -b x", "git switch -c x", "git worktree add -f ../x x"]),
    rule("git/overwrite-remote", "overwrites commits on the remote that others may have built on")
        .on(&[
            on("push|send-pack").with("--force").unless("--dry-run"),
            on("push|send-pack").unless("--dry-run").when(|call| refs(call).any(is_forced)),
            on("push").unless("--dry-run").when(has_unread_refs),
        ])
        .instead(
            "git push --force-with-lease",
            "stops when the remote has commits you haven't seen",
        )
        .source(
            "git-push(1) --force, <refspec> \"optional leading +\"; git-config(1) \
             remote.<name>.push; git(1) --config-env",
        )
        .stops(&[
            "git push --force",
            "git push -f origin main",
            "git push -uf origin main",
            "git push origin main -f",
            "git push --force-with-lease --force",
            "git push origin +main",
            "git push origin main +HEAD:next",
            "git push origin +$BRANCH",
            "git push -- origin +main",
            "git push origin +:",
            "git -c remote.origin.push=+main push",
            "git --config-env=remote.origin.push=REFS push origin",
        ])
        .runs(&[
            "git push",
            "git push origin main",
            "git push -u origin HEAD",
            "git push --force-with-lease",
            "git push --force-with-lease=main:abc --force-if-includes origin main",
            "git push --force-w",
            "git push -nf",
            "git push --force --no-force",
            "git push -of origin main",
            "git push -o --force origin main",
            "git push origin feature/--force",
            "git push origin tag v1",
            "git -c remote.origin.push=main push",
            "git push origin :",
            "git commit -m 'push --force'",
            "git fetch --force",
            "git pull -f",
        ]),
    rule("git/delete-on-remote", "deletes branches or tags on the remote, for everyone")
        .on(&[
            on("push|send-pack").with("--delete|--mirror|--prune").unless("--dry-run"),
            on("push|send-pack").unless("--dry-run").when(|call| refs(call).any(is_deleted)),
            on("push").unless("--dry-run").when(|call| {
                set_for_remote(call, "mirror").any(|value| !IS_OFF.contains(&value))
            }),
        ])
        .source(
            "git-push(1) --delete, --mirror, --prune, <refspec> \"Pushing an empty <src>\"; \
             git-config(1) remote.<name>.mirror",
        )
        .stops(&[
            "git push --delete origin x",
            "git push origin --delete x",
            "git push -d origin x",
            "git push --del origin x",
            "git push origin :x",
            "git push origin main :refs/tags/v1",
            "git push origin :$BRANCH",
            "git push --mirror",
            "git push --mir backup",
            "git push --prune",
            "git push origin --prune --all",
            "git -c remote.origin.mirror=true push origin",
        ])
        .runs(&[
            "git push origin main:x",
            "git push origin :",
            "git push --dry-run --prune",
            "git push -n origin :x",
            "git push --tags",
            "git fetch --prune",
            "git remote prune origin",
            "git clone --mirror https://example.com/a.git",
        ]),
    rule("git/push-everything", "pushes every branch there is, also ones not meant to be shared")
        .on(&[on("push|send-pack").with("--all|--branches").unless("--dry-run")])
        .instead("git push origin BRANCH", "pushes just the one you name")
        .source("git-push(1) --all, --branches")
        .stops(&["git push --all origin", "git push --al", "git push --branches backup"])
        .runs(&["git push --all -n", "git push origin all", "git fetch --all", "git add --all"]),
];

/// Whether `checkout` goes to a branch. With paths, `--force` only skips the
/// ones that are in conflict.
fn switches(call: &Call<'_>) -> bool {
    call.words().len() < 2 && call.after_dashes().is_empty()
}

/// Whether it writes over files that the command does not name, so that rv
/// cannot keep a copy of them first. The first word may be a branch, for
/// `checkout`: that is what `branches` counts.
fn reaches_unnamed(call: &Call<'_>, branches: usize) -> bool {
    let files = match call.after_dashes() {
        [] => call.words().get(branches..).unwrap_or(&[]),
        files => files,
    };
    names_everything(call)
        || call.has("--pathspec-from-file")
        || files.iter().any(|file| !file.exact)
        || !files.is_empty() && call.has("--recurse-submodules|--ignore-skip-worktree-bits")
}

fn names_everything(call: &Call<'_>) -> bool {
    let paths = match call.after_dashes() {
        [] => call.words(),
        paths => paths,
    };
    paths.iter().any(|word| is_everything(word))
        || !paths.is_empty() && paths.iter().all(|word| is_exception(&word.text))
}

fn cleans_everything(call: &Call<'_>) -> bool {
    call.words().is_empty() || names_everything(call)
}

/// A pathspec that covers the whole folder, or more: `.`, `*`, `:/`, `..`.
fn is_everything(word: &Word) -> bool {
    let text = word.text.as_str();
    if text.is_empty() || is_exception(text) {
        return false;
    }
    let path = match text.strip_prefix(':') {
        Some(magic) if magic.starts_with('(') => magic.split_once(')').map_or("", |(_, p)| p),
        Some(path) => path,
        None => text,
    };
    let path = path.strip_prefix(START).or_else(|| path.strip_prefix(TOP)).unwrap_or(path);
    path.split('/').all(|part| matches!(part, "" | "." | ".." | "*" | "**"))
}

/// A pathspec that takes something out: `:!docs`, `:^docs`, `:(exclude)docs`.
/// With nothing else it means all but that.
fn is_exception(path: &str) -> bool {
    let Some(magic) = path.strip_prefix(':') else { return false };
    magic.starts_with(['!', '^'])
        || magic.starts_with('(') && magic.split(')').next().is_some_and(|m| m.contains("exclude"))
}

fn force_is_not_required(call: &Call<'_>) -> bool {
    call.values("-c").filter_map(|setting| setting.split_once('=')).any(|(name, value)| {
        name.eq_ignore_ascii_case("clean.requireForce")
            && IS_OFF.contains(&&*value.to_ascii_lowercase())
    })
}

/// git-config(1) VALUES, boolean.
const IS_OFF: [&str; 5] = ["false", "no", "off", "0", ""];

/// What a push names after the repository, or `-c remote.origin.push=…` does.
fn refs<'c>(call: &'c Call<'_>) -> impl Iterator<Item = &'c str> {
    let named = call.words().iter().skip(1).map(|word| word.text.as_str());
    named.chain(set_for_remote(call, "push"))
}

/// The values that `-c remote.NAME.KEY=VALUE` gives a remote's setting.
fn set_for_remote<'c>(call: &'c Call<'_>, key: &'c str) -> impl Iterator<Item = &'c str> {
    let settings = call.values("-c").filter_map(|setting| setting.split_once('='));
    settings.filter(move |(name, _)| is_of_remote(name, key)).map(|(_, value)| value)
}

fn is_of_remote(name: &str, key: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.strip_prefix("remote.").and_then(|rest| rest.rsplit_once('.')).is_some_and(|n| n.1 == key)
}

/// `--config-env` takes the refs from a variable of the environment.
fn has_unread_refs(call: &Call<'_>) -> bool {
    let mut names = call.values("--config-env").filter_map(|setting| setting.split('=').next());
    names.any(|name| is_of_remote(name, "push") || is_of_remote(name, "mirror"))
}

fn is_forced(reference: &str) -> bool {
    reference.starts_with('+')
}

/// `:x` deletes x. A lone `:` pushes the branches that both sides have.
fn is_deleted(reference: &str) -> bool {
    reference.strip_prefix(':').is_some_and(|name| !name.is_empty())
}
