//! Pulumi: what it runs in the cloud, and its record of it.

use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "pulumi",
    title: "Pulumi",
    also: &[],
    always_on: false,
    tools: &[Tool::new(&["pulumi"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(
    Style::Go,
    "--color= -C|--cwd= --profiling= --tracing= --memprofilerate= --otel-metrics= --otel-traces= \
     -v|--verbose= -s|--stack= -c|--config= --config-file= -m|--message= -p|--parallel= \
     -t|--target= -x|--exclude= --file= --preview-only -f -y|--yes",
);

const RULES: &[Rule] = &[
    rule("pulumi/destroy", "destroys the servers, databases and networks of this stack")
        .on(&[on("destroy|down|dn").unless("--preview-only")])
        .instead("pulumi destroy --preview-only", "shows what would go, and destroys nothing")
        .source(
            "https://www.pulumi.com/docs/iac/cli/commands/pulumi_destroy/ \"this command is \
             generally irreversible\"",
        )
        .stops(&[
            "pulumi destroy",
            "pulumi destroy -y -s prod",
            "pulumi -C infra destroy --yes",
            "pulumi down",
        ])
        .runs(&[
            "pulumi destroy --preview-only",
            "pulumi preview",
            "pulumi up -y",
            "pulumi stack select destroy",
            "pulumi up -m destroy",
        ]),
    rule(
        "pulumi/forget-resources",
        "makes Pulumi forget things that may still run, and still cost",
    )
    .on(&[on("stack remove|rm"), on("state remove|delete|rm"), on("stack import")])
    .instead("pulumi stack export --file stack.json", "keeps a copy of the record first")
    .source(
        "https://www.pulumi.com/docs/iac/cli/commands/pulumi_stack_remove/, \
             pulumi_state_remove/, pulumi_stack_import/",
    )
    .stops(&[
        "pulumi stack rm prod",
        "pulumi stack rm -f -y prod",
        "pulumi state delete urn:pulumi:x",
        "pulumi stack import --file stack.json",
    ])
    .runs(&[
        "pulumi stack ls",
        "pulumi stack output",
        "pulumi import aws:s3/bucket:Bucket a b",
    ]),
    rule("pulumi/delete-environment", "deletes an environment and the settings and keys in it")
        .on(&[on("env remove|rm").when(|call| call.words().len() < 2)])
        .instead("pulumi env get org/env", "shows what is in it")
        .source("https://www.pulumi.com/docs/iac/cli/commands/pulumi_env_remove/")
        .stops(&["pulumi env rm org/env", "pulumi env rm -y org/env"])
        .runs(&["pulumi env rm org/env app.port", "pulumi env ls"]),
];
