//! Kubernetes: what `kubectl` and Helm take away with everything in it.

use rv_shell::Word;

use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "kubernetes",
    title: "Kubernetes and Helm",
    also: &["k8s"],
    always_on: false,
    tools: &[Tool::new(&["kubectl"], KUBECTL, RULES), Tool::new(&["helm"], HELM, RELEASES)],
};

const KUBECTL: Grammar = Grammar::new(
    Style::Go,
    "--as= --as-group= --as-uid= --as-user-extra= --cache-dir= --certificate-authority= \
     --client-certificate= --client-key= --cluster= --context= --kubeconfig= --kuberc= \
     -n|--namespace= --password= --profile= --profile-output= --proxy-url= --request-timeout= \
     -s|--server= --tls-server-name= --token= --user= --username= -v|--v= --vmodule= \
     --dry-run[=] -f|--filename= -k|--kustomize= -l|--selector= -o|--output=",
)
.commands(&[
    (
        "delete",
        "--all -A|--all-namespaces --cascade[=] --field-selector= --force --grace-period= \
         -i|--interactive --now --raw= -R|--recursive --timeout= --wait --ignore-not-found",
    ),
    (
        "drain",
        "--force --delete-emptydir-data --ignore-daemonsets --disable-eviction --chunk-size= \
         --grace-period= --pod-selector= --skip-wait-for-delete-timeout= --timeout=",
    ),
    ("apply", "--all --prune --prune-allowlist= --field-manager= --timeout= --template="),
]);

const HELM: Grammar = Grammar::new(
    Style::Go,
    "--burst-limit= --color= --colour= --content-cache= --kube-apiserver= --kube-as-group= \
     --kube-as-user= --kube-ca-file= --kube-context= --kube-tls-server-name= --kube-token= \
     --kubeconfig= -n|--namespace= --qps= --registry-config= --repository-cache= \
     --repository-config= --cascade= --description= --timeout= --dry-run[=] --keep-history",
);

const NOT_REALLY: &str = "--dry-run|--interactive";

fn is_one(kind: &str, of: &[&str]) -> bool {
    let kind = kind.split('.').next().unwrap_or(kind);
    of.iter().any(|known| known.eq_ignore_ascii_case(kind))
}

/// Whether the command names an object of one of these kinds, as `kind name`,
/// `kind,kind name`, `kind.group name`, `kind/name`, or as what
/// `kubectl get kind -o name` lists.
fn names(call: &Call, kinds: &[&str]) -> bool {
    let words = || call.words().iter().map(|word| listed(word).unwrap_or(&word.text));
    match words().next() {
        Some(first) if !first.contains('/') => first.split(',').any(|kind| is_one(kind, kinds)),
        _ => words().filter_map(|word| word.split_once('/')).any(|(kind, _)| is_one(kind, kinds)),
    }
}

/// The kind in `$(kubectl get kind -o name)`, also as `xargs` hands it over.
fn listed(word: &Word) -> Option<&str> {
    let list = word.source.split_once("kubectl get ").filter(|_| word.is_unknown())?.1;
    list.split([' ', ')']).next()
}

/// Whether all the kinds in `kind,kind` are among these.
fn names_only(call: &Call, kinds: &[&str]) -> bool {
    let first = call.words().first();
    first.is_some_and(|word| word.text.split(',').all(|kind| is_one(kind, kinds)))
}

const RULES: &[Rule] = &[
    rule("kubernetes/delete-namespace", "deletes a namespace and everything that runs in it")
        .on(&[on("delete")
            .when(|call| names(call, &["namespace", "namespaces", "ns"]))
            .unless(NOT_REALLY)])
        .instead("kubectl get all -n NAMESPACE", "shows what runs in it")
        .source(
            "https://kubernetes.io/docs/tasks/administer-cluster/namespaces/ \"This deletes \
             everything under the namespace!\"",
        )
        .stops(&[
            "kubectl delete namespace prod",
            "kubectl delete ns prod --force --grace-period=0",
            "kubectl --context prod delete ns/web",
            "kubectl -n prod delete pod/a ns/web",
            "kubectl delete deploy,ns web",
            "kubectl get ns -o name | xargs kubectl delete",
            "kubectl delete $(kubectl get ns -o name)",
        ])
        .runs(&[
            "kubectl get ns",
            "kubectl delete pod ns -n prod",
            "kubectl delete pod/ns",
            "kubectl delete ns prod --dry-run=client",
            "kubectl create namespace delete",
            "kubectl get pods -o name | xargs kubectl delete",
        ]),
    rule("kubernetes/delete-storage", "deletes a volume, and often the data on it")
        .on(&[on("delete").when(|call| names(call, STORAGE)).unless(NOT_REALLY)])
        .instead("kubectl get pv,pvc", "shows the volumes, and which are kept when released")
        .source(
            "https://kubernetes.io/docs/concepts/storage/persistent-volumes/#delete \"removes \
             both the PersistentVolume object from Kubernetes, as well as the associated storage\"",
        )
        .stops(&[
            "kubectl delete pvc data-db-0",
            "kubectl delete persistentvolumeclaim/data",
            "kubectl delete -n prod pv --all",
            "kubectl delete sts,pvc -l app=db",
        ])
        .runs(&["kubectl get pvc", "kubectl describe pv data", "kubectl delete statefulset db"]),
    rule("kubernetes/delete-kind", "deletes a kind of object and every object of that kind")
        .on(&[on("delete")
            .when(|call| {
                names(
                    call,
                    &["crd", "crds", "customresourcedefinition", "customresourcedefinitions"],
                )
            })
            .unless(NOT_REALLY)])
        .instead("kubectl get crd", "shows the kinds there are")
        .source(
            "https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/\
             custom-resource-definitions/ \"delete all custom objects stored in it\"",
        )
        .stops(&[
            "kubectl delete crd crontabs.stable.example.com",
            "kubectl delete customresourcedefinitions.apiextensions.k8s.io x",
        ])
        .runs(&["kubectl get crd", "kubectl delete crontab my-cron"]),
    rule("kubernetes/delete-all", "deletes every object of a kind, not just the ones you made")
        .on(&[
            on("delete")
                .with("--all")
                .when(|call| !names_only(call, COMES_BACK))
                .unless(NOT_REALLY),
            on("apply").with("--prune").unless("--dry-run"),
        ])
        .instead("kubectl delete KIND NAME", "deletes just the one you name")
        .source(
            "https://kubernetes.io/docs/reference/kubectl/generated/kubectl_delete/ --all, \
             kubectl_apply/ --prune",
        )
        .stops(&[
            "kubectl delete all --all",
            "kubectl delete deployments --all -n web",
            "kubectl delete secret -A --all",
            "kubectl delete pods,services --all",
            "kubectl apply --prune -f site.yaml --all",
        ])
        .runs(&[
            "kubectl delete deployment web",
            "kubectl delete pods --all",
            "kubectl delete deploy -l app=web",
            "kubectl delete -f site.yaml",
            "kubectl delete all --all --dry-run=server",
            "kubectl apply -f site.yaml",
            "kubectl get pods --all-namespaces",
        ]),
    rule("kubernetes/drain-for-good", "empties a node of pods that do not come back elsewhere")
        .on(&[on("drain").with("--force|--delete-emptydir-data").unless("--dry-run")])
        .instead("kubectl drain NODE --ignore-daemonsets", "refuses when something would be lost")
        .source("https://kubernetes.io/docs/reference/kubectl/generated/kubectl_drain/")
        .stops(&[
            "kubectl drain node-1 --ignore-daemonsets --delete-emptydir-data",
            "kubectl drain node-1 --force",
        ])
        .runs(&[
            "kubectl drain node-1 --ignore-daemonsets",
            "kubectl drain node-1 --force --dry-run=client",
            "kubectl cordon node-1",
        ]),
    rule("kubernetes/delete-secret", "deletes keys and passwords that may be kept nowhere else")
        .on(&[on("delete").when(|call| names(call, &["secret", "secrets"])).unless(NOT_REALLY)])
        .source("https://kubernetes.io/docs/concepts/configuration/secret/")
        .proposed()
        .stops(&["kubectl delete secret db"])
        .runs(&["kubectl get secret db"]),
];

const STORAGE: &[&str] = &[
    "pv",
    "persistentvolume",
    "persistentvolumes",
    "pvc",
    "persistentvolumeclaim",
    "persistentvolumeclaims",
];

const COMES_BACK: &[&str] = &["pod", "pods", "po", "event", "events", "ev"];

const RELEASES: &[Rule] =
    &[rule("kubernetes/uninstall-release", "deletes everything a release runs, and its history")
        .on(&[on("uninstall|un|del|delete").unless("--dry-run")])
        .instead("helm uninstall --dry-run RELEASE", "shows what would go")
        .source("https://helm.sh/docs/helm/helm_uninstall/")
        .stops(&[
            "helm uninstall web",
            "helm -n prod uninstall web --wait",
            "helm delete web",
            "helm uninstall web --keep-history",
        ])
        .runs(&[
            "helm uninstall web --dry-run",
            "helm upgrade --install web ./chart",
            "helm rollback web 1",
            "helm list -n uninstall",
            "helm template delete ./chart",
            "helm repo remove bitnami",
        ])];
