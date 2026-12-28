//! Docker, Compose and Podman: volumes, and what belongs to other projects.

use rv_shell::Word;

use crate::{Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "docker",
    title: "Docker and Podman",
    also: &["containers"],
    always_on: false,
    tools: &[Tool::new(&["docker", "podman"], GRAMMAR, RULES)
        .short_for(&[("docker-compose", "compose"), ("podman-compose", "compose")])],
};

const GRAMMAR: Grammar = Grammar::new(
    Style::Go,
    "--config= -c|--context= -H|--host= -l|--log-level= --tlscacert= --tlscert= --tlskey= \
     --connection= --url= --root= --runroot= --storage-driver= --storage-opt= --filter=",
)
.commands(&[
    (
        "compose",
        "--ansi= --dry-run --env-file= -f|--file= --parallel= --profile= --progress= \
         --project-directory= -p|--project-name=",
    ),
    ("compose down", "-v|--volumes -t|--timeout= --rmi= --remove-orphans"),
    ("volume prune", "-a|--all -f|--force --dry-run"),
    ("system prune", "-a|--all -f|--force --volumes"),
    ("swarm leave", "-f|--force"),
    ("rm", "-f|--force -v|--volumes -t|--time= --cidfile="),
    ("container rm", "-f|--force -v|--volumes -t|--time= --cidfile="),
]);

const RULES: &[Rule] = &[
    rule("docker/delete-volume", "deletes volumes and the data in them")
        .on(&[
            on("volume rm|remove"),
            on("volume prune").unless("--dry-run"),
            on("system prune").with("--volumes"),
            on("compose down").with("--volumes").unless("--dry-run"),
        ])
        .instead("docker volume ls", "shows the volumes there are")
        .source(
            "https://docs.docker.com/reference/cli/docker/volume/rm/, volume/prune, system/prune \
             --volumes, compose/down --volumes; podman-volume-prune(1)",
        )
        .stops(&[
            "docker volume rm db",
            "docker volume remove -f db",
            "docker --context prod volume rm db",
            "docker volume rm $(docker volume ls -q)",
            "docker volume prune -af",
            "podman volume prune",
            "docker system prune -af --volumes",
            "docker compose down -v",
            "docker compose -f dev.yml -p app down --remove-orphans -v",
            "docker-compose down --volumes",
        ])
        .runs(&[
            "docker volume ls",
            "docker volume create rm",
            "docker compose down",
            "docker compose down -t 1 --rmi local",
            "docker compose --dry-run down -v",
            "docker compose down --volumes=false",
            "docker compose -f down -p x config -v",
            "docker run --rm -v db:/data alpine ls",
        ]),
    rule(
        "docker/delete-all-containers",
        "deletes containers of every project, with the files in them",
    )
    .on(&[
        on("container prune").unless("--filter"),
        on("system prune").unless("--filter|--volumes"),
        on("rm|remove").word(is_every_container),
        on("container rm|remove").word(is_every_container),
    ])
    .instead("docker compose rm -s", "removes the containers of this project only")
    .source(
        "https://docs.docker.com/reference/cli/docker/container/prune/, system/prune; \
             docker/compose/rm: \"Any data which is not in a volume is lost\"",
    )
    .stops(&[
        "docker container prune -f",
        "docker system prune",
        "docker system prune -af",
        "docker rm -f $(docker ps -aq)",
        "docker rm -f `docker ps -a -q`",
        "docker ps -aq | xargs docker rm -f",
        "docker ps -aq | xargs -I{} docker rm {}",
    ])
    .runs(&[
        "docker rm -f app",
        "docker rm $(docker ps -aq --filter name=app)",
        "docker rm $(docker ps -a | grep app)",
        "docker ps -aq --filter name=app | xargs docker rm -f",
        "docker ps -a | grep app | xargs docker rm",
        "docker container prune --filter label=app",
        "docker image prune -af",
        "docker builder prune",
        "docker stop $(docker ps -q)",
    ]),
    rule(
        "docker/reset-podman",
        "deletes everything Podman has: containers, images, volumes, machines",
    )
    .on(&[on("system reset"), on("machine reset|rm")])
    .source("podman-system-reset(1), podman-machine-reset(1), podman-machine-rm(1)")
    .stops(&["podman system reset --force", "podman machine rm -f", "podman machine reset"])
    .runs(&["podman system df", "podman machine stop", "podman machine list"]),
    rule("docker/take-down-swarm", "takes services down for everyone who uses this swarm")
        .on(&[
            on("stack rm|remove|down"),
            on("service rm|remove"),
            on("secret rm|remove"),
            on("swarm leave").with("--force"),
        ])
        .instead("docker stack ls", "shows what runs there")
        .source(
            "https://docs.docker.com/reference/cli/docker/stack/rm/, service/rm, secret/rm, \
             swarm/leave --force",
        )
        .stops(&[
            "docker stack rm app",
            "docker service rm web",
            "docker secret rm key",
            "docker swarm leave -f",
        ])
        .runs(&[
            "docker service ls",
            "docker service update --force web",
            "docker stack deploy -c x.yml app",
        ]),
];

/// `$(docker ps -aq)`, with nothing that picks some of them.
fn is_every_container(word: &Word) -> bool {
    let list = word.source.trim_start_matches(['"', '$', '(', '`']);
    let lists_all = ["docker ps", "docker container ls", "podman ps"];
    lists_all.iter().any(|start| list.starts_with(start))
        && ![" -f", "--filter", "|"].iter().any(|picks| list.contains(picks))
}
