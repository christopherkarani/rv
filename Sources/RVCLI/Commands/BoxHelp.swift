import RVDomain
import RVPresentation

/// What the help says about boxes on this system.
enum BoxHelp {
    /// Linux with the box open.
    static let isLinux = BoxHost.here == .linux && BoxRun.isOpen(.box)

    /// The `platform` note: `closed` where rv starts no box.
    static func platform(closed: String) -> HelpRow {
        HelpRow(
            name: "platform",
            description: isLinux
                ? "Boxes run on macOS, and on Linux 6.7 or newer: in a VM with KVM; without KVM in a lighter box, which rv never starts without a yes or --lighter. Hook guard (rv hook) works on Linux and macOS either way. See docs/security/linux-firecracker.md"
                : closed)
    }

    static func usage(linux: Bool) -> [HelpRow] {
        let flags = linux ? "[--lighter] [--profile <id>]" : "[--linux | --mac] [--profile <id>]"
        let setup = HelpRow(name: "rv box setup mac", description: "Build the Mac box image now, in the foreground (about 26 GB)")
        let ask = HelpRow(name: "rv box default [on | off]", description: "Whether rv opencode --workspace or --executable asks before its changes land in your project. A boxed agent's changes otherwise land when it exits; rv undo takes them back. Off until you turn it on; on or off needs you at your terminal and Touch ID or your password")
        let answers = [
            HelpRow(name: "rv box asks [--json]", description: "What boxes ask you for now: a push to main, a large upload to a new site, a request your profile holds. Each waits 15 minutes; --json writes schema rv.box.asks.v1"),
            HelpRow(name: "rv box approve [<id>]", description: "Let exactly that request through, once, within a minute; rv box decline refuses it. Needs you at your terminal and your password"),
        ]
        return [
            HelpRow(
                name: "rv box \(flags) [<agent> [args...]]",
                description: linux
                    ? "Run an agent in a box for this repo; with no agent, open a shell in the box"
                    : "Run an agent in a box for this repo, found on your PATH; with no agent, open the box shell"),
            HelpRow(name: "rv box \(flags) -- <command> [args...]", description: "Run any command in the box"),
            HelpRow(name: "rv box list [--json]", description: "Every box: what runs in it, for how long, its memory, and the ones that didn't end; --json writes schema rv.boxes.v1"),
            HelpRow(name: "rv box close [<folder> | --all]", description: "End boxes now: their work lands (rv undo in the folder takes it back) and they stop. With no folder, pick at your terminal; the ones that didn't end are ticked"),
            HelpRow(name: "rv box sent [--all] [--json]", description: "What the agent sent out, from rv's audit trail: uploads to new sites with bytes, API calls by service with refusals, pushes by repo and branch, and what rv blocked. Last session by default; --all for 30 days; --json writes schema rv.box.sent.v1. Never a secret value"),
        ] + (linux ? answers : [setup]) + [
            HelpRow(name: "rv box tidy [--yes]", description: "Move old box images to a 7-day trash; boxes with unsaved work are never touched. --yes answers the one question, so a script or an agent may run it"),
            HelpRow(name: "rv box done [--all]", description: "End this folder's box now: its work lands and it stops. A box ends by itself when its last agent exits; --all ends every box"),
        ] + (linux ? [] : [ask])
    }

    static func flags(linux: Bool) -> [HelpRow] {
        let walls = [
            HelpRow(name: "--linux", description: "A network-less Linux micro-VM booted from \(BoxWall.linuxImage(on: .mac)), fetched once (macOS 26+, Apple silicon); a bare name runs from the VM's PATH"),
            HelpRow(name: "--mac", description: "A network-less macOS VM cloned from the Mac box image (macOS 27); build it once with rv box setup mac"),
        ]
        let lighter = HelpRow(name: "--lighter", description: "Run in the lighter box (see below), without the question rv asks at the terminal where the VM can't run")
        return (linux ? [lighter] : walls) + [
            HelpRow(name: "--verbose", description: "When a box can't start, also print the workspace host's own words"),
            HelpRow(name: "--profile", description: "Resource profile to stage. Default: the one profile that serves this agent here, else the defaultProfile in runtime-resources.json, else none. A VM box never stages a profile that shares host files"),
        ]
    }

    static func walls(linux: Bool) -> [HelpRow] {
        if linux {
            return [
                HelpRow(name: "vm", description: "Its own Linux kernel under KVM and no network card; public HTTPS through rv. rv's agent image has claude, codex, agy, opencode, pi and the usual tools, fetched once; your own programs stay outside"),
                HelpRow(name: "lighter", description: "Where the VM can't run, or with --lighter: the agent and tools you installed, held to a copy of the project, public HTTPS through rv, and a new home for each run. It shares this machine's kernel and can read its system files, so it is the weaker wall: rv asks before each one, and refuses it to root. See docs/security/linux-lighter-box.md"),
            ]
        }
        return [
            HelpRow(name: "cage", description: "rv box's default with no flag. Seatbelt on the workspace host: starts at once, public HTTPS through rv, LAN closed"),
            HelpRow(name: "linux", description: "--linux: its own Linux kernel and no network card; public HTTPS through rv. rv claude, codex, agy and pi pick it when this Mac can run it"),
            HelpRow(name: "mac", description: "--mac: a whole macOS VM with no network card, cloned fresh for each run"),
        ]
    }

    /// `rv opencode` where a box is the only place it starts.
    static let openCodeOnLinux = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv opencode [--resource-profile <id>] [--] [args...]", description: "OpenCode in a box for this project, on every model API key rv holds"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--resource-profile", description: "Resource profile to stage. Default: the one that serves OpenCode here, which rv writes at the first start"),
                HelpRow(name: "--", description: "Pass all following arguments to OpenCode, including --help"),
            ]),
            HelpSection(heading: "Notes", rows: walls(linux: true) + [
                HelpRow(name: "keys", description: "The box gets a stand-in for each API key; rv puts the real one in on the way to its provider"),
                HelpRow(name: "failure", description: "Where the VM can't run, rv says why and asks whether to start a lighter box this time; with no terminal it starts nothing"),
                platform(closed: ""),
            ]),
        ],
        examples: ["rv opencode", "rv opencode -- run 'describe this project'"]
    )

    static func box(linux: Bool) -> HelpViewModel {
        HelpViewModel(
            title: "",
            blurb: "",
            sections: [
                HelpSection(heading: "Usage", rows: usage(linux: linux)),
                HelpSection(heading: "Flags", rows: flags(linux: linux)),
                HelpSection(heading: "Walls", rows: walls(linux: linux)),
                HelpSection(heading: "Notes", rows: [
                    HelpRow(name: "project", description: "The nearest folder at or above this one that holds .git, else this folder; never your home folder or one that holds it"),
                    HelpRow(name: "start", description: "The box starts in the project root; a relative path you name is taken from this folder"),
                    HelpRow(name: "writes", description: linux
                        ? "The box works on its own copy; they land when the box ends, and rv undo in the folder takes them back"
                        : "Land when the box ends; rv undo in the folder takes them back"),
                    HelpRow(name: "keys", description: linux
                        ? "Only the secrets a resource profile names, as stand-ins"
                        : "Only what the resource profile stages; rv init writes one for this project. With a profile staged, an agent found on PATH inside the project is refused"),
                    platform(closed: "macOS only; on Linux rv box refuses rather than use a weaker wall"),
                ]),
            ],
            examples: ["rv box claude", linux ? "rv box -- npm test" : "rv box --linux -- npm test", "rv box list", "rv box close", "rv box tidy"]
        )
    }
}

extension HelpCatalog {
    static let box = BoxHelp.box(linux: BoxHelp.isLinux)
}
