//! Google Cloud: `gcloud`, `gsutil` and `bq`.

use rv_shell::Word;

use crate::sql::{Dialect, Loss, loses};
use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "google",
    title: "Google Cloud",
    also: &["gcp", "gcs", "bigquery"],
    always_on: false,
    tools: &[
        Tool::new(&["gcloud"], GCLOUD, RULES),
        Tool::new(&["gsutil"], GSUTIL, FILES),
        Tool::new(&["bq"], BQ, TABLES),
    ],
};

const GCLOUD: Grammar = Grammar::new(
    Style::Gnu,
    "--access-token-file= --account= --billing-project= --configuration= --flags-file= \
     --flatten= --format= --impersonate-service-account= --project= -q|--quiet --trace-token= \
     --verbosity= --async --zone= --region= --location=",
)
.skip("alpha|beta|preview")
.commands(&[
    ("storage rm", "-r|-R|--recursive -a|--all-versions -I|--read-paths-from-stdin"),
    ("compute instances delete", "--keep-disks= --delete-disks="),
]);

const GSUTIL: Grammar =
    Grammar::new(Style::Gnu, "-h= -i= -o= -u= -m -q -D").commands(&[("rm", "-f -r -R -a -I")]);

const BQ: Grammar = Grammar::new(
    Style::OneDash,
    "--project_id= --location= --dataset_id= --job_id= --format= --api= --bigqueryrc= \
     --credential_file= --apilog= --trace= --max_rows_per_request= --headless -q|--quiet",
)
.commands(&[
    (
        "rm",
        "-d|--dataset -t|--table -r|--recursive -f|--force -j|--job -m|--model \
         --transfer_config --reservation --capacity_commitment --reservation_assignment \
         --reservation_group --routine --connection --migration_workflow --row_access_policy \
         --target_table=",
    ),
    ("query", "--dry_run --destination_table= -n|--max_rows= --parameter= --label="),
]);

/// `gs://bucket/folder/**` and `gs://bucket/*`.
fn is_everything(word: &Word) -> bool {
    word.text.ends_with("/**") || word.text.ends_with("/*")
}

fn drops(call: &Call) -> bool {
    let does = |loss| call.words().iter().any(|word| loses(&word.text, Dialect::Mysql, loss));
    does(Loss::Whole) || does(Loss::Rows)
}

const GONE_FOR_GOOD: &str = "https://cloud.google.com/storage/docs/gsutil/commands/rm \"Object \
                             removal cannot be undone\"; https://cloud.google.com/sdk/gcloud/\
                             reference/storage/rm";

const RULES: &[Rule] = &[
    rule("google/delete-project", "deletes a project, with everything that runs and is kept in it")
        .on(&[on("projects delete")])
        .instead("gcloud projects describe PROJECT", "shows which project that is")
        .source("https://cloud.google.com/sdk/gcloud/reference/projects/delete")
        .stops(&["gcloud projects delete my-app", "gcloud -q projects delete my-app"])
        .runs(&["gcloud projects list", "gcloud config set project delete"]),
    rule("google/empty-bucket", "deletes all files in a bucket or folder of the cloud storage")
        .on(&[
            on("storage rm").with("--recursive|--read-paths-from-stdin"),
            on("storage rm").word(is_everything),
        ])
        .instead("gcloud storage ls --recursive gs://BUCKET", "shows what would go")
        .source(GONE_FOR_GOOD)
        .stops(&[
            "gcloud storage rm -r gs://photos",
            "gcloud storage rm gs://photos/2024/**",
            "gcloud alpha storage rm --recursive gs://photos/",
        ])
        .runs(&[
            "gcloud storage rm gs://photos/one.jpg",
            "gcloud storage cp -r dist gs://site",
            "gcloud storage rsync --delete-unmatched-destination-objects -r dist gs://site",
            "gcloud storage ls gs://photos/**",
        ]),
    rule("google/delete-database", "deletes a database and the data in it")
        .on(&[
            on("sql instances|databases delete"),
            on("spanner instances|databases delete"),
            on("bigtable instances|tables delete"),
            on("bigtable instances tables delete"),
            on("firestore databases delete"),
            on("firestore bulk-delete"),
            on("alloydb clusters|instances delete"),
            on("redis instances|clusters delete"),
        ])
        .instead("gcloud sql export sql INSTANCE gs://BUCKET/FILE", "keeps a copy first")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/sql/instances/delete, \
             spanner/databases/delete, firestore/databases/delete and the like",
        )
        .stops(&[
            "gcloud sql instances delete prod",
            "gcloud sql databases delete app --instance=prod",
            "gcloud --project my-app firestore databases delete --database='(default)'",
            "gcloud beta spanner instances delete prod",
        ])
        .runs(&[
            "gcloud sql instances list",
            "gcloud sql users delete old --instance=prod",
            "gcloud firestore indexes composite delete i",
            "gcloud spanner databases describe delete",
        ]),
    rule("google/delete-backup", "deletes a backup")
        .on(&[
            on("sql|spanner|bigtable|firestore|alloydb|filestore backups delete"),
            on("redis clusters backups delete"),
            on("backup-dr backups|backup-vaults delete"),
            on("netapp backup-vaults backups delete"),
            on("compute snapshots|machine-images delete"),
        ])
        .instead("gcloud compute snapshots list", "shows the copies there are")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/sql/backups/delete, \
             compute/snapshots/delete and the like",
        )
        .stops(&[
            "gcloud sql backups delete 42 --instance=prod",
            "gcloud compute snapshots delete nightly",
        ])
        .runs(&["gcloud sql backups create --instance=prod", "gcloud compute snapshots list"]),
    rule("google/delete-server", "deletes servers, with the disks that belong to them")
        .on(&[
            on("compute instances delete").unless("--keep-disks"),
            on("compute instance-groups managed delete"),
            on("compute tpus tpu-vm delete"),
            on("workbench|notebooks instances delete"),
        ])
        .instead("gcloud compute instances stop NAME", "stops a server and keeps its disks")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/compute/instances/delete \"Deleting a \
             disk is irreversible and any data on the disk will be lost\"",
        )
        .stops(&[
            "gcloud compute instances delete web-1 --zone us-east1-b",
            "gcloud compute instances delete web-1 --delete-disks=all -q",
        ])
        .runs(&[
            "gcloud compute instances stop web-1",
            "gcloud compute instances delete web-1 --keep-disks=all",
            "gcloud compute instances delete-access-config web-1",
        ]),
    rule("google/delete-storage", "deletes a disk, log or queue with everything in it")
        .on(&[
            on("compute disks|storage-pools delete"),
            on("filestore instances delete"),
            on("netapp volumes|storage-pools delete"),
            on("pubsub subscriptions delete"),
            on("logging logs delete"),
            on("artifacts repositories delete"),
            on("source repos delete"),
        ])
        .instead("gcloud compute disks snapshot DISK", "keeps a copy of a disk first")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/compute/disks/delete, \
             logging/logs/delete, artifacts/repositories/delete",
        )
        .stops(&[
            "gcloud compute disks delete data --zone us-east1-b",
            "gcloud logging logs delete my-log",
            "gcloud artifacts repositories delete images --location=eu",
        ])
        .runs(&["gcloud logging read severity=ERROR", "gcloud artifacts docker images delete i"]),
    rule("google/delete-key", "deletes a key or secret, and with it all that only it opens")
        .on(&[
            on("secrets delete"),
            on("secrets versions destroy"),
            on("kms keys versions destroy"),
        ])
        .instead("gcloud secrets versions disable N --secret=NAME", "stops its use, for now")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/secrets/delete \"This action is \
             irreversible\", kms/keys/versions/destroy",
        )
        .stops(&[
            "gcloud secrets delete api-key",
            "gcloud secrets versions destroy 3 --secret=api-key",
            "gcloud kms keys versions destroy 1 --key=k --keyring=r --location=global",
        ])
        .runs(&["gcloud secrets versions access latest --secret=api-key", "gcloud secrets list"]),
    rule("google/delete-service", "takes down something that runs, with all that belongs to it")
        .on(&[
            on("container clusters|node-pools delete"),
            on("run services delete"),
            on("functions delete"),
            on("app services delete"),
            on("deployment-manager deployments delete"),
            on("composer environments delete"),
        ])
        .instead("gcloud container clusters describe NAME", "shows what runs there")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/container/clusters/delete, \
             run/services/delete, deployment-manager/deployments/delete",
        )
        .stops(&["gcloud container clusters delete prod", "gcloud run services delete api -q"])
        .runs(&[
            "gcloud run deploy api --source .",
            "gcloud container clusters get-credentials prod",
            "gcloud run revisions delete api-0001",
        ]),
    rule("google/give-up-name", "gives up a domain or its addresses, which others can then take")
        .on(&[
            on("domains registrations delete"),
            on("dns managed-zones delete"),
            on("compute addresses delete"),
        ])
        .instead("gcloud dns managed-zones list", "shows the domains there are")
        .source(
            "https://cloud.google.com/sdk/gcloud/reference/domains/registrations/delete, \
             dns/managed-zones/delete, compute/addresses/delete",
        )
        .stops(&["gcloud dns managed-zones delete example-com"])
        .runs(&["gcloud dns record-sets delete www.example.com --zone=example-com --type=A"]),
];

const FILES: &[Rule] = &[rule(
    "google/empty-bucket-gsutil",
    "deletes all files in a bucket or folder of the cloud storage",
)
.on(&[on("rm").with("-r|-R|-I"), on("rm").word(is_everything)])
.instead("gsutil ls -r gs://BUCKET", "shows what would go")
.source(GONE_FOR_GOOD)
.stops(&[
    "gsutil -m rm -r gs://photos",
    "gsutil rm gs://photos/**",
    "gsutil -m rm -fR gs://photos/a",
])
.runs(&[
    "gsutil rm gs://photos/one.jpg",
    "gsutil -m rsync -r -d dist gs://site",
    "gsutil rb gs://e",
])];

const TABLES: &[Rule] =
    &[rule("google/delete-table", "deletes a table, or a dataset with its tables")
        .on(&[
            on("rm").unless(
                "--job|--model|--transfer_config|--reservation|--capacity_commitment|\
             --reservation_assignment|--reservation_group|--routine|--connection|\
             --migration_workflow|--row_access_policy",
            ),
            on("truncate"),
            on("query").unless("--dry_run").when(drops),
        ])
        .instead("bq cp DATASET.TABLE DATASET.COPY", "keeps a copy first")
        .source(
            "https://cloud.google.com/bigquery/docs/reference/bq-cli-reference#bq_rm, #bq_truncate",
        )
        .stops(&[
            "bq rm -r -f shop",
            "bq rm -f -t shop.orders",
            "bq --project_id=my-app rm shop.orders",
            "bq truncate shop.orders",
            "bq query --use_legacy_sql=false 'DROP TABLE shop.orders'",
        ])
        .runs(&[
            "bq query --dry_run 'DROP TABLE shop.orders'",
            "bq ls shop",
            "bq rm -m shop.model",
            "bq show shop.orders",
            "bq query rm",
        ])];
