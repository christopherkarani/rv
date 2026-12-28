//! The GitLab command line: what it takes from everyone who works there.

use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "gitlab",
    title: "GitLab",
    also: &[],
    always_on: false,
    tools: &[Tool::new(&["glab"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(Style::Go, "-R|--repo= -y|--yes -g|--group=").commands(&[(
    "api",
    "-X|--method= -f|--raw-field= -F|--field= -H|--header= --hostname= --input= --output= \
     --placeholder= --form= --jq=",
)]);

/// Whether `glab api` deletes something at a path that starts with one of
/// these, followed by a name, and by `rest`.
fn deletes(call: &Call, starts: &[&str], rest: &str) -> bool {
    let path = call.words().first().map_or("", |word| word.text.trim_matches('/'));
    let path = path.split('?').next().unwrap_or(path);
    let named = starts.iter().find_map(|start| path.strip_prefix(start)?.strip_prefix('/'));
    let fits = named.is_some_and(|named| match named.split_once('/') {
        Some((_, deeper)) => !rest.is_empty() && deeper.starts_with(rest),
        None => rest.is_empty(),
    });
    fits && call.values("--method").last().is_some_and(|given| given.eq_ignore_ascii_case("DELETE"))
}

const RULES: &[Rule] = &[
    rule("gitlab/delete-project", "deletes a project with its issues, packages and history")
        .on(&[
            on("repo|project delete"),
            on("api").when(|call| deletes(call, &["projects", "groups"], "")),
        ])
        .instead("glab repo archive OWNER/REPO", "closes it for changes, and can be undone")
        .source(
            "https://docs.gitlab.com/cli/repo/delete/ \"This action cannot be undone\"; \
             https://docs.gitlab.com/api/projects/#delete-a-project",
        )
        .stops(&[
            "glab repo delete me/app -y",
            "glab project delete me/app",
            "glab api -X DELETE projects/42",
        ])
        .runs(&[
            "glab repo view me/app",
            "glab repo archive me/app",
            "glab api projects/42",
            "glab api -X DELETE projects/42/pipelines/7",
        ]),
    rule("gitlab/move-project", "hands a project to another owner")
        .on(&[on("repo|project transfer")])
        .source("https://docs.gitlab.com/cli/repo/transfer/ \"Transfer cannot be undone\"")
        .stops(&["glab repo transfer me/app --target-namespace them"])
        .runs(&["glab repo fork them/app"]),
    rule("gitlab/delete-branch", "deletes branches that others may work from")
        .on(&[on("api").when(|call| deletes(call, &["projects"], "repository/branches/"))])
        .instead("glab mr merge --remove-source-branch", "deletes a branch once it is merged")
        .source("https://docs.gitlab.com/api/branches/#delete-repository-branch")
        .stops(&["glab api -X DELETE projects/42/repository/branches/feature"])
        .runs(&["glab api projects/42/repository/branches/feature", "glab mr merge 1 -d"]),
    rule("gitlab/delete-release", "deletes a release or package that people download")
        .on(&[
            on("release delete"),
            on("packages delete|del"),
            on("container-registry repository delete|del"),
        ])
        .instead("glab release view TAG", "shows what is in it")
        .source(
            "https://docs.gitlab.com/cli/release/delete/, packages/delete/, \
             container-registry/repository/delete/",
        )
        .stops(&["glab release delete v1.0 -y --with-tag", "glab packages delete 42"])
        .runs(&["glab release create v1.0", "glab release view delete"]),
    rule("gitlab/delete-discussion", "deletes what people wrote, and nothing brings it back")
        .on(&[on("issue|mr delete|del"), on("work-items delete")])
        .instead("glab issue close NUMBER", "keeps what was written")
        .source("https://docs.gitlab.com/cli/issue/delete/ \"Permanently deletes the issue\"")
        .stops(&["glab issue delete 12", "glab mr del 3"])
        .runs(&["glab issue close 12", "glab mr note delete 3 1", "glab ci delete 34"]),
    rule("gitlab/forget-resources", "deletes the record of what runs, or a file kept only there")
        .on(&[on("opentofu|terraform|tf state delete"), on("securefile remove|rm|delete")])
        .instead("glab opentofu state download NAME", "keeps a copy first")
        .source(
            "https://docs.gitlab.com/cli/opentofu/state/delete/ \"Delete a state and all its \
             versions\", securefile/remove/",
        )
        .stops(&["glab opentofu state delete production", "glab securefile rm 1 -y"])
        .runs(&["glab opentofu state list", "glab securefile download 1"]),
];
