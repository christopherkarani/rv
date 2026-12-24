//! The Azure command line: what it takes away for good.

use crate::rule::Shape;
use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "azure",
    title: "Microsoft Azure",
    also: &[],
    always_on: false,
    tools: &[Tool::new(&["az"], GRAMMAR, RULES)],
};

const GRAMMAR: Grammar = Grammar::new(
    Style::Gnu,
    "--subscription= -o|--output= --query= --debug --verbose --only-show-errors \
     -g|--resource-group= -n|--name= -y|--yes --ids= --no-wait --dryrun --recursive --mode= \
     --delete-backup-data=",
);

/// A template deployed so that all it does not name is deleted.
const fn as_the_only_one(command: &'static str) -> Shape {
    on(command).when(|call| call.values("--mode").any(|mode| mode.eq_ignore_ascii_case("complete")))
}

const RULES: &[Rule] = &[
    rule("azure/delete-group", "deletes a resource group, with everything in it")
        .on(&[
            on("group delete"),
            as_the_only_one("deployment group create"),
            as_the_only_one("group deployment create"),
        ])
        .instead("az resource list -g GROUP", "shows what is in it")
        .source(
            "https://learn.microsoft.com/cli/azure/group#az-group-delete, \
             azure/azure-resource-manager/templates/deployment-modes \"deletes resources that \
             exist in the resource group but aren't specified in the template\"",
        )
        .stops(&[
            "az group delete -n prod",
            "az group delete --name prod --yes --no-wait",
            "az deployment group create -g prod --template-file main.bicep --mode Complete",
        ])
        .runs(&[
            "az group list",
            "az group create -n delete -l westeurope",
            "az deployment group create -g prod --template-file main.bicep",
            "az group lock delete -g prod -n keep",
        ]),
    rule("azure/delete-database", "deletes a database and the data in it")
        .on(&[
            on("sql db|server|dw|mi|midb delete"),
            on("postgres|mysql flexible-server delete"),
            on("postgres|mysql flexible-server db delete"),
            on("mysql|mariadb server|db delete"),
            on("cosmosdb delete"),
            on("cosmosdb sql|mongodb|gremlin database delete"),
            on("cosmosdb sql|mongodb|gremlin container|collection|graph delete"),
            on("cosmosdb cassandra keyspace|table delete"),
            on("cosmosdb table delete"),
            on("redis delete|flush"),
            on("synapse sql pool delete"),
        ])
        .instead("az sql db export", "keeps a copy first")
        .source(
            "https://learn.microsoft.com/cli/azure/sql/db#az-sql-db-delete, \
             postgres/flexible-server, cosmosdb, redis#az-redis-flush and the like",
        )
        .stops(&[
            "az sql db delete -g prod -s server -n app --yes",
            "az postgres flexible-server delete -g prod -n db",
            "az cosmosdb sql container delete -g prod -a db -d app -n users",
            "az redis flush -n cache -g prod",
        ])
        .runs(&[
            "az sql db list -g prod -s server",
            "az sql server firewall-rule delete -g prod -s server -n office",
            "az postgres flexible-server firewall-rule delete -g prod -n db -r office",
        ]),
    rule("azure/empty-storage", "deletes files or messages kept in the cloud, all at once")
        .on(&[
            on("storage account|container|container-rm|share|share-rm|table|queue|fs delete"),
            on("storage blob|file delete-batch").unless("--dryrun"),
            on("storage fs directory delete"),
            on("storage remove").with("--recursive"),
            on("storage message clear"),
            on("netappfiles volume delete"),
            on("disk delete"),
            on("acr delete"),
            on("acr repository delete"),
            on("servicebus|eventhubs namespace delete"),
            on("servicebus queue|topic delete"),
        ])
        .instead("az storage blob delete-batch --dryrun -s CONTAINER", "shows what would go")
        .source(
            "https://learn.microsoft.com/cli/azure/storage/account#az-storage-account-delete, \
             storage/blob#az-storage-blob-delete-batch, disk#az-disk-delete and the like",
        )
        .stops(&[
            "az storage account delete -n photos -g prod",
            "az storage blob delete-batch -s photos --account-name a",
            "az storage container delete -n photos",
            "az storage remove -c photos -n 2024 --recursive",
            "az disk delete -g prod -n data --yes",
        ])
        .runs(&[
            "az storage blob delete -c photos -n one.jpg",
            "az storage blob delete-batch -s photos --dryrun",
            "az storage blob upload-batch -d site -s dist",
            "az storage account network-rule remove -n a --ip-address 1.2.3.4",
        ]),
    rule("azure/delete-server", "deletes servers for good")
        .on(&[on("vm|vmss delete"), on("vmss delete-instances")])
        .instead("az vm deallocate -g GROUP -n NAME", "stops a server, and its cost, and keeps it")
        .source("https://learn.microsoft.com/cli/azure/vm#az-vm-delete, vmss#az-vmss-delete")
        .stops(&["az vm delete -g prod -n web --yes", "az vmss delete -g prod -n web"])
        .runs(&["az vm deallocate -g prod -n web", "az vm user delete -u old -g prod -n web"]),
    rule("azure/delete-backup", "deletes a backup")
        .on(&[
            on("snapshot delete"),
            on("backup vault delete"),
            on("backup protection disable")
                .with("--delete-backup-data")
                .when(|call| call.values("--delete-backup-data").all(|value| value != "false")),
            on("sql db|midb ltr-backup delete"),
            on("postgres|mysql flexible-server backup delete"),
            on("restore-point collection delete"),
        ])
        .instead("az snapshot list", "shows the copies there are")
        .source(
            "https://learn.microsoft.com/cli/azure/snapshot#az-snapshot-delete, \
             backup/protection#az-backup-protection-disable --delete-backup-data",
        )
        .stops(&[
            "az snapshot delete -g prod -n nightly",
            "az backup protection disable -g p -v v -c c -i i --delete-backup-data true --yes",
        ])
        .runs(&[
            "az snapshot create -g prod -n nightly --source data",
            "az backup protection disable -g p -v v -c c -i i --delete-backup-data false",
        ]),
    rule("azure/purge", "deletes for good what could still be brought back")
        .on(&[
            on("keyvault purge"),
            on("keyvault key|secret|certificate purge"),
            on("appconfig purge"),
            on("cognitiveservices account purge"),
            on("apim deletedservice purge"),
        ])
        .instead("az keyvault list-deleted", "shows what can still be brought back")
        .source(
            "https://learn.microsoft.com/cli/azure/keyvault#az-keyvault-purge \"Permanently \
             delete the specified Vault or HSM\"",
        )
        .stops(&["az keyvault purge -n vault", "az keyvault secret purge --vault-name v -n s"])
        .runs(&["az keyvault delete -n vault", "az keyvault secret recover --vault-name v -n s"]),
    rule("azure/delete-service", "takes down something that runs, with all that belongs to it")
        .on(&[
            on("aks delete"),
            on("aks nodepool delete"),
            on("webapp|functionapp|containerapp|staticwebapp|logicapp delete"),
            on("containerapp env delete"),
            on("iot hub delete"),
        ])
        .instead("az aks stop -g GROUP -n NAME", "stops a cluster, and its cost, and keeps it")
        .source(
            "https://learn.microsoft.com/cli/azure/aks#az-aks-delete, \
             webapp#az-webapp-delete and the like",
        )
        .stops(&["az aks delete -g prod -n cluster --yes", "az webapp delete -g prod -n site"])
        .runs(&[
            "az aks get-credentials -g prod -n cluster",
            "az webapp config appsettings delete -g prod -n site --setting-names OLD",
            "az webapp up -n site",
        ]),
    rule("azure/give-up-name", "gives up a domain or its addresses, which others can then take")
        .on(&[on("network dns zone delete"), on("network public-ip delete")])
        .instead("az network dns zone list", "shows the domains there are")
        .source(
            "https://learn.microsoft.com/cli/azure/network/dns/zone \"Delete a DNS zone and all \
             associated records\", network/public-ip",
        )
        .stops(&["az network dns zone delete -g prod -n example.com"])
        .runs(&["az network dns record-set a delete -g prod -z example.com -n www"]),
];
