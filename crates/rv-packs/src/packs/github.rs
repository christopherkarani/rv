//! The GitHub command line: what it takes from everyone who works there.

use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "github",
    title: "GitHub",
    also: &[],
    always_on: false,
    tools: &[Tool::new(&["gh"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(Style::Go, "-R|--repo= -y|--yes").commands(&[
    (
        "api",
        "-X|--method= -f|--raw-field= -F|--field= -H|--header= --hostname= --input= -q|--jq= \
         -t|--template= -p|--preview= --cache=",
    ),
    ("repo edit", "--visibility= -d|--description= -h|--homepage= --default-branch="),
    ("repo sync", "-b|--branch= -s|--source= --force"),
    ("codespace delete", "--all -c|--codespace= --days= -f|--force -o|--org= -u|--user="),
    ("cs delete", "--all -c|--codespace= --days= -f|--force -o|--org= -u|--user="),
]);

/// Whether `gh api` sends this method to a path of this shape, where `*`
/// stands for any one part and a last `**` for any rest.
fn sends(call: &Call, method: &str, shape: &str) -> bool {
    let path = call.words().first().map_or("", |word| word.text.as_str());
    let path = path.trim_start_matches("https://api.github.com").trim_matches('/');
    let mut parts = path.split('?').next().unwrap_or("").split('/');
    let fits = shape.split('/').all(|part| match part {
        "**" => parts.by_ref().count() > 0,
        "*" => parts.next().is_some_and(|given| !given.is_empty()),
        _ => parts.next() == Some(part),
    });
    fits && parts.next().is_none()
        && call.values("--method").last().is_some_and(|given| given.eq_ignore_ascii_case(method))
}

/// Whether `gh api` sends this field, such as `private=false`.
fn says(call: &Call, field: &str) -> bool {
    call.values("--field").chain(call.values("--raw-field")).any(|given| given == field)
}

/// Whether `gh api graphql` asks for one of these changes.
fn asks(call: &Call, changes: &[&str]) -> bool {
    call.values("--field")
        .chain(call.values("--raw-field"))
        .any(|given| given.starts_with("query=") && changes.iter().any(|name| given.contains(name)))
}

const RULES: &[Rule] = &[
    rule("github/delete-repository", "deletes a repository with its issues, releases and history")
        .on(&[
            on("repo delete"),
            on("api").when(|call| sends(call, "DELETE", "repos/*/*")),
            on("api graphql").when(|call| asks(call, &["deleteRepository"])),
        ])
        .instead("gh repo archive OWNER/REPO", "closes it for changes, and can be undone")
        .source("gh help repo delete; https://docs.github.com/rest/repos/repos#delete-a-repository")
        .stops(&[
            "gh repo delete me/app --yes",
            "gh repo delete",
            "gh api -X DELETE repos/me/app",
            "gh api --method=delete /repos/{owner}/{repo}",
        ])
        .runs(&[
            "gh repo view me/app",
            "gh repo delete me/app -h",
            "gh repo archive me/app",
            "gh repo clone me/delete",
            "gh api repos/me/app",
            "gh api -X DELETE repos/me/app/issues/comments/1",
            "gh repo deploy-key delete 1",
        ]),
    rule("github/show-everyone", "lets everyone read a private repository, its history and logs")
        .on(&[
            on("repo edit").with("--visibility=public"),
            on("api").when(|call| {
                sends(call, "PATCH", "repos/*/*")
                    && (says(call, "private=false") || says(call, "visibility=public"))
            }),
        ])
        .instead("gh repo view --json visibility", "shows who can read it now")
        .source(
            "gh help repo edit \"Changing repository visibility can have unexpected consequences\"",
        )
        .stops(&[
            "gh repo edit me/app --visibility public --accept-visibility-change-consequences",
            "gh api -X PATCH repos/me/app -F private=false",
        ])
        .runs(&[
            "gh repo edit me/app --description public",
            "gh repo edit --visibility=private --accept-visibility-change-consequences",
            "gh repo create me/new --public",
        ]),
    rule("github/overwrite-branch", "throws away commits on a branch that others may work from")
        .on(&[
            on("repo sync").with("--force"),
            on("api").when(|call| {
                sends(call, "PATCH", "repos/*/*/git/refs/**") && says(call, "force=true")
            }),
            on("api").when(|call| sends(call, "DELETE", "repos/*/*/git/refs/**")),
            on("api graphql").when(|call| asks(call, &["deleteRef("])),
        ])
        .instead("gh repo sync", "only goes forward, and refuses when commits would be lost")
        .source(
            "gh help repo sync \"the two branches will be synced using a hard reset\"; \
             https://docs.github.com/rest/git/refs#delete-a-reference",
        )
        .stops(&[
            "gh repo sync me/fork --force",
            "gh repo sync --source up/app --branch main --force",
            "gh api -X DELETE repos/me/app/git/refs/heads/feature",
            "gh api -X PATCH repos/me/app/git/refs/heads/main -f sha=abc -F force=true",
        ])
        .runs(&[
            "gh repo sync",
            "gh api repos/me/app/git/refs/heads/main",
            "gh api -X PATCH repos/me/app/git/refs/heads/main -f sha=abc",
            "gh pr merge 1 --squash --delete-branch",
        ]),
    rule("github/delete-release", "deletes a release, and the downloads that people link to")
        .on(&[
            on("release delete|delete-asset"),
            on("api").when(|call| sends(call, "DELETE", "repos/*/*/releases/**")),
        ])
        .instead("gh release edit TAG --draft", "hides it, and can be undone")
        .source("gh help release delete, delete-asset")
        .stops(&[
            "gh release delete v1.0 --yes --cleanup-tag",
            "gh release delete-asset v1.0 app.zip -R me/app",
            "gh api -X DELETE repos/me/app/releases/42",
        ])
        .runs(&["gh release create v1.0", "gh release view delete", "gh release upload v1.0 a"]),
    rule("github/delete-discussion", "deletes what people wrote, and nothing brings it back")
        .on(&[
            on("issue delete"),
            on("project|gist delete"),
            on("api").when(|call| sends(call, "DELETE", "gists/*")),
            on("api graphql")
                .when(|call| asks(call, &["deleteIssue(", "deleteProject", "deleteDiscussion("])),
        ])
        .instead("gh issue close NUMBER", "keeps what was written")
        .source(
            "gh help issue delete, project delete, gist delete; \
             https://docs.github.com/issues/tracking-your-work-with-issues/administering-issues/\
             deleting-an-issue",
        )
        .stops(&[
            "gh issue delete 12 --yes",
            "gh gist delete abc",
            "gh project delete 1 --owner me",
            "gh api graphql -f query='mutation { deleteIssue(input: {issueId: 1}) { x } }'",
        ])
        .runs(&[
            "gh issue close 12",
            "gh issue create --title delete --body x",
            "gh project item-delete 1 --id x",
            "gh api graphql -f query='{ viewer { login } }'",
            "gh run delete 1",
            "gh cache delete --all",
        ]),
    rule("github/delete-secret", "deletes a secret, which GitHub never shows again")
        .on(&[on("secret delete|remove")])
        .instead("gh secret list", "shows the names of what there is")
        .source(
            "gh help secret delete; https://docs.github.com/rest/actions/secrets#get-a-repository-\
             secret \"without revealing its encrypted value\"",
        )
        .stops(&["gh secret delete API_KEY", "gh secret remove API_KEY --env prod"])
        .runs(&["gh secret set API_KEY", "gh secret list", "gh variable delete MODE"]),
    rule("github/delete-workspace", "deletes a codespace with work in it that was never pushed")
        .on(&[on("codespace|cs delete").with("--force")])
        .instead("gh codespace delete -c NAME", "asks first when there are unsaved changes")
        .source("gh help codespace delete --force")
        .stops(&["gh codespace delete --all --force", "gh cs delete -f -c name"])
        .runs(&["gh codespace delete -c name", "gh codespace stop -c name"]),
];
