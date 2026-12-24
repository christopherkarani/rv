//! Terraform and OpenTofu: what they run in the cloud, and their record of it.

use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "terraform",
    title: "Terraform and OpenTofu",
    also: &["opentofu"],
    always_on: false,
    tools: &[Tool::new(&["terraform", "tofu"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(
    Style::OneDash,
    "-chdir= -auto-approve -destroy -force -dry-run -var= -var-file= -target= -target-file= \
     -exclude= -exclude-file= -replace= -out= -state= -state-out= -backup= -lock-timeout= \
     -parallelism= -json-into= -lock[=] -input[=] -refresh[=]",
);

const RULES: &[Rule] = &[
    rule("terraform/destroy", "destroys the servers, databases and networks this code manages")
        .on(&[on("destroy"), on("apply").with("-destroy")])
        .instead("terraform plan -destroy", "shows what would go, and destroys nothing")
        .source("https://opentofu.org/docs/cli/commands/destroy/")
        .stops(&[
            "terraform destroy",
            "tofu destroy -auto-approve",
            "terraform -chdir=prod destroy",
            "terraform destroy -target aws_instance.web",
            "terraform apply -destroy -auto-approve",
            "terraform apply --destroy",
        ])
        .runs(&[
            "terraform plan -destroy",
            "terraform plan -out destroy",
            "terraform apply plan.out",
            "terraform apply -destroy=false",
            "terraform workspace select destroy",
            "terraform destroy -help",
            "terraform fmt",
        ]),
    rule(
        "terraform/forget-resources",
        "makes Terraform forget things that still run, and still cost",
    )
    .on(&[on("state rm|remove").unless("-dry-run"), on("workspace delete").with("-force")])
    .instead("terraform state rm -dry-run ADDRESS", "shows what would be forgotten")
    .source(
        "https://opentofu.org/docs/cli/commands/state/rm/, workspace/delete: \"resources may \
             become dangling\"",
    )
    .stops(&[
        "terraform state rm aws_instance.web",
        "tofu state rm -lock=false module.a",
        "terraform workspace delete -force prod",
    ])
    .runs(&[
        "terraform state list",
        "terraform state mv a.b a.c",
        "terraform state rm -dry-run a.b",
        "terraform workspace delete old",
    ]),
    rule("terraform/overwrite-state", "replaces the record everyone shares of what is running")
        .on(&[on("state push")])
        .instead("terraform state pull", "shows the shared record as it is")
        .source("https://opentofu.org/docs/cli/commands/state/push/ \"should rarely be used\"")
        .stops(&["terraform state push fixed.tfstate", "terraform state push -force -"])
        .runs(&["terraform state pull", "terraform state show push"]),
    rule("terraform/apply-unseen", "changes what is running before anyone has seen the plan")
        .on(&[on("apply").with("-auto-approve").unless("-destroy")])
        .instead("terraform plan -out plan.out", "terraform apply plan.out then does just that")
        .source("https://opentofu.org/docs/cli/commands/apply/ -auto-approve")
        .proposed()
        .stops(&["terraform apply -auto-approve"])
        .runs(&["terraform apply", "terraform apply -auto-approve=false"]),
    rule("terraform/force-unlock", "takes the lock off while someone else may be changing things")
        .on(&[on("force-unlock")])
        .source("https://opentofu.org/docs/cli/commands/force-unlock/")
        .proposed()
        .stops(&["terraform force-unlock -force 1234"])
        .runs(&["terraform plan -lock=false"]),
];
