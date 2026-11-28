import RVPresentation

extension HelpCatalog {
    /// `rv connect --help`.
    static let connect = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv connect [<console url>]"),
                HelpRow(name: "rv connect status [--json]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "code", description: "Opens the console's /connect page; an admin confirms the code shown here, like signing in to a TV app"),
                HelpRow(name: "console", description: "Default: $RV_CONSOLE_URL, the console this machine is connected to, or \(ConnectRun.defaultConsole). https, or http to localhost"),
                HelpRow(name: "token", description: "Bound to this machine; kept in the Keychain (macOS) or secret-tool (Linux) as RV_CONSOLE_TOKEN, given to no agent"),
                HelpRow(name: "forwarding", description: "Sends once, then installs rv audit forward --install (macOS LaunchAgent every 5 min; Linux prints the crontab line)"),
                HelpRow(name: "status", description: "Last sent, events waiting, the last error. Read-only; rv audit forward status shows the same"),
                HelpRow(name: "owner", description: "Takes a person at a terminal; agents are stopped. Revoke the machine in the console's Settings to disconnect it"),
            ]),
        ],
        examples: [
            "rv connect",
            "rv connect https://console.example.com",
            "rv connect status",
        ]
    )
}
