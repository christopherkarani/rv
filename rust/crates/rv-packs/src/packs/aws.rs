//! The AWS command line: what it takes away for good.

use crate::rule::Shape;
use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "aws",
    title: "Amazon Web Services",
    also: &["amazon"],
    always_on: false,
    tools: &[Tool::new(&["aws"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "--endpoint-url= --output= --query= --profile= --region= --color= --ca-bundle= \
     --cli-read-timeout= --cli-connect-timeout= --cli-binary-format= --cli-input-json= \
     --cli-input-yaml= --generate-cli-skeleton[=] --dry-run --dryrun --recursive --force \
     --force-delete --force-delete-without-recovery --terminate-instances --exclude= --include=",
);

/// An operation that really is sent: not its help, a sample of its input, a
/// try, or a call to a stand-in on this computer.
const fn sent(operation: &'static str) -> Shape {
    on(operation).unless("--generate-cli-skeleton|--dry-run|--dryrun").when(|call| {
        call.words().first().is_none_or(|word| word.text != "help")
            && !call.values("--endpoint-url").any(is_here)
    })
}

fn is_here(url: &str) -> bool {
    let host = url.split("//").last().unwrap_or(url);
    ["localhost", "127.0.0.1", "0.0.0.0"].iter().any(|here| host.starts_with(here))
}

const RULES: &[Rule] = &[
    rule("aws/empty-bucket", "deletes all files in a bucket or folder of the cloud storage")
        .on(&[
            sent("s3 rm").with("--recursive"),
            sent("s3 rb").with("--force"),
            sent("s3api delete-objects"),
            sent("s3tables delete-table|delete-table-bucket"),
            sent("lightsail delete-bucket").with("--force-delete"),
            sent("glacier delete-archive"),
        ])
        .instead("aws s3 rm --recursive --dryrun s3://BUCKET", "shows what would go")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/s3/rm.html --recursive, s3/rb.html \
             --force, s3api/delete-objects.html, glacier/delete-archive.html",
        )
        .stops(&[
            "aws s3 rm s3://photos --recursive",
            "aws s3 rm --recursive s3://photos/2024/ --exclude '*.jpg'",
            "aws --profile prod s3 rb s3://photos --force",
            "aws s3api delete-objects --bucket photos --delete file://all.json",
        ])
        .runs(&[
            "aws s3 ls s3://photos --recursive",
            "aws s3 rm s3://photos/one.jpg",
            "aws s3 rm s3://photos --recursive --dryrun",
            "aws s3 rb s3://empty",
            "aws s3 sync dist s3://site --delete",
            "aws s3 cp --recursive rm s3://photos",
            "aws s3 rm help",
        ]),
    rule("aws/delete-database", "deletes a database, its data and its automatic backups")
        .on(&[
            sent("rds|docdb|neptune delete-db-instance|delete-db-cluster"),
            sent("rds delete-tenant-database"),
            sent("dynamodb delete-table"),
            sent("redshift|memorydb|docdb-elastic|dsql delete-cluster"),
            sent("redshift-serverless delete-namespace"),
            sent("elasticache delete-cache-cluster|delete-replication-group"),
            sent("elasticache delete-serverless-cache"),
            sent("opensearch delete-domain|delete-index"),
            sent("es delete-elasticsearch-domain"),
            sent("timestream-write|keyspaces delete-table"),
            sent("timestream-write delete-database"),
            sent("lightsail delete-relational-database"),
        ])
        .instead("aws rds create-db-snapshot", "keeps a copy that outlives the database")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/rds/delete-db-instance.html \"all \
             automated backups for that instance are deleted and can't be recovered\", \
             dynamodb/delete-table.html, elasticache/delete-cache-cluster.html and the like",
        )
        .stops(&[
            "aws rds delete-db-instance --db-instance-identifier prod --skip-final-snapshot",
            "aws rds delete-db-cluster --db-cluster-identifier prod",
            "aws --region eu-west-1 dynamodb delete-table --table-name users",
            "aws elasticache delete-replication-group --replication-group-id cache",
            "aws opensearch delete-domain --domain-name search",
        ])
        .runs(&[
            "aws rds describe-db-instances",
            "aws rds delete-db-parameter-group --db-parameter-group-name old",
            "aws dynamodb delete-item --table-name users --key file://key.json",
            "aws dynamodb delete-table help",
            "aws --endpoint-url http://localhost:8000 dynamodb delete-table --table-name users",
            "aws rds delete-db-instance --generate-cli-skeleton",
            "aws elasticache describe-cache-clusters",
        ]),
    rule("aws/delete-backup", "deletes a backup")
        .on(&[
            sent("ec2 delete-snapshot"),
            sent("rds delete-db-snapshot"),
            sent("rds|docdb|neptune delete-db-cluster-snapshot"),
            sent("rds delete-db-instance-automated-backup|delete-db-cluster-automated-backup"),
            sent("dynamodb|fsx delete-backup"),
            sent("backup delete-recovery-point"),
            sent("elasticache|memorydb|redshift-serverless delete-snapshot"),
            sent("elasticache delete-serverless-cache-snapshot"),
            sent("redshift delete-cluster-snapshot|batch-delete-cluster-snapshots"),
            sent("lightsail delete-instance-snapshot|delete-disk-snapshot"),
            sent("lightsail delete-relational-database-snapshot"),
        ])
        .instead("aws ec2 describe-snapshots --owner-ids self", "shows the backups there are")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/ec2/delete-snapshot.html, \
             fsx/delete-backup.html \"can't be recovered by any means\" and the like",
        )
        .stops(&[
            "aws ec2 delete-snapshot --snapshot-id snap-1",
            "aws rds delete-db-snapshot --db-snapshot-identifier nightly",
            "aws backup delete-recovery-point --backup-vault-name v --recovery-point-arn a",
        ])
        .runs(&[
            "aws ec2 create-snapshot --volume-id vol-1",
            "aws ec2 delete-snapshot --snapshot-id snap-1 --dry-run",
            "aws ec2 describe-snapshots --owner-ids self",
        ]),
    rule("aws/terminate-server", "deletes servers for good, with the disks attached to them")
        .on(&[
            sent("ec2 terminate-instances"),
            sent("ec2 delete-fleets").with("--terminate-instances"),
            sent("autoscaling delete-auto-scaling-group").with("--force-delete"),
            sent("lightsail delete-instance"),
            sent("workspaces terminate-workspaces"),
        ])
        .instead("aws ec2 stop-instances --instance-ids ID", "stops a server and keeps its disks")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/ec2/terminate-instances.html \
             \"permanent and irreversible\", workspaces/terminate-workspaces.html",
        )
        .stops(&[
            "aws ec2 terminate-instances --instance-ids i-1",
            "aws ec2 --region us-east-1 terminate-instances --instance-ids i-1 i-2",
            "aws autoscaling delete-auto-scaling-group --auto-scaling-group-name a --force-delete",
        ])
        .runs(&[
            "aws ec2 stop-instances --instance-ids i-1",
            "aws ec2 terminate-instances --instance-ids i-1 --dry-run",
            "aws ec2 describe-instances",
        ]),
    rule("aws/delete-storage", "deletes a disk, stream or store with everything in it")
        .on(&[
            sent("ec2 delete-volume"),
            sent("efs|fsx delete-file-system"),
            sent("fsx delete-volume|delete-storage-virtual-machine"),
            sent("lightsail delete-disk"),
            sent("logs delete-log-group|delete-log-stream"),
            sent("kinesis delete-stream"),
            sent("sqs purge-queue|delete-queue"),
            sent("ecr delete-repository").with("--force"),
            sent("codecommit delete-repository"),
            sent("cognito-idp delete-user-pool"),
            sent("cloudsearch delete-domain"),
        ])
        .instead("aws ec2 create-snapshot --volume-id ID", "keeps a copy of a disk first")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/efs/delete-file-system.html \
             \"permanently severing access to its contents\", sqs/purge-queue.html, \
             logs/delete-log-group.html and the like",
        )
        .stops(&[
            "aws ec2 delete-volume --volume-id vol-1",
            "aws logs delete-log-group --log-group-name /app",
            "aws sqs purge-queue --queue-url https://sqs/q",
            "aws ecr delete-repository --repository-name app --force",
        ])
        .runs(&[
            "aws logs tail /app --follow",
            "aws sqs delete-message --queue-url https://sqs/q --receipt-handle r",
            "aws ecr delete-repository --repository-name empty",
            "aws ecr batch-delete-image --repository-name app --image-ids imageTag=old",
        ]),
    rule("aws/delete-key", "deletes a key or secret, and with it all that only it opens")
        .on(&[
            sent("kms schedule-key-deletion|delete-imported-key-material"),
            sent("kms delete-custom-key-store"),
            sent("secretsmanager delete-secret").with("--force-delete-without-recovery"),
            sent("cloudhsm|cloudhsmv2 delete-hsm"),
        ])
        .instead("aws kms disable-key --key-id ID", "stops its use, and can be undone")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/kms/schedule-key-deletion.html \
             \"all data that was encrypted under the KMS key is unrecoverable\", \
             secretsmanager/delete-secret.html",
        )
        .stops(&[
            "aws kms schedule-key-deletion --key-id k --pending-window-in-days 7",
            "aws secretsmanager delete-secret --secret-id s --force-delete-without-recovery",
        ])
        .runs(&[
            "aws kms disable-key --key-id k",
            "aws kms cancel-key-deletion --key-id k",
            "aws secretsmanager delete-secret --secret-id s --recovery-window-in-days 7",
        ]),
    rule("aws/delete-service", "takes down something that runs, with all that belongs to it")
        .on(&[
            sent("cloudformation delete-stack|delete-stack-instances"),
            sent("eks delete-cluster|delete-nodegroup"),
            sent("ecs delete-service").with("--force"),
            sent("elasticbeanstalk terminate-environment|delete-application"),
            sent("lambda delete-function"),
            sent("amplify delete-app"),
            sent("apprunner delete-service"),
            sent("cloudfront delete-distribution"),
            sent("lightsail delete-container-service"),
        ])
        .instead("aws cloudformation list-stack-resources --stack-name NAME", "shows what is in it")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/cloudformation/delete-stack.html, \
             lambda/delete-function.html \"cannot be recovered\", eks/delete-cluster.html",
        )
        .stops(&[
            "aws cloudformation delete-stack --stack-name prod",
            "aws eks delete-cluster --name prod",
            "aws lambda delete-function --function-name api",
        ])
        .runs(&[
            "aws cloudformation deploy --stack-name prod --template-file t.yaml",
            "aws cloudformation delete-change-set --change-set-name c",
            "aws lambda delete-function-concurrency --function-name api",
            "aws eks update-kubeconfig --name prod",
        ]),
    rule("aws/give-up-name", "gives up a domain or its addresses, which others can then take")
        .on(&[
            sent("route53 delete-hosted-zone"),
            sent("route53domains delete-domain"),
            sent("ec2 release-address"),
        ])
        .instead("aws route53 list-hosted-zones", "shows the domains there are")
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/route53domains/delete-domain.html \
             \"This action is permanent\", route53/delete-hosted-zone.html, \
             ec2/release-address.html",
        )
        .stops(&[
            "aws route53 delete-hosted-zone --id Z1",
            "aws route53domains delete-domain --domain-name example.com",
        ])
        .runs(&["aws route53 list-hosted-zones", "aws route53 get-hosted-zone --id Z1"]),
    rule("aws/close-account", "closes an account, with everything in it")
        .on(&[
            sent("organizations close-account|delete-organization"),
            sent("quicksight delete-account-subscription"),
        ])
        .source(
            "https://docs.aws.amazon.com/cli/latest/reference/organizations/close-account.html, \
             quicksight/delete-account-subscription.html \"permanent, irreversible\"",
        )
        .stops(&["aws organizations close-account --account-id 111122223333"])
        .runs(&["aws organizations describe-organization"]),
];
