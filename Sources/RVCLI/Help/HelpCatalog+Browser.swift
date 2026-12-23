import RVPresentation

extension HelpCatalog {
    /// `rv browser --help`.
    static let browser = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv browser", description: "The live screen of this folder's box browser, in a window of yours: watch, or take over"),
                HelpRow(name: "rv browser share <site>", description: "Sign it in to one site yourself, for this project; the agent is paused and can't see you type"),
                HelpRow(name: "rv browser forget <site>", description: "Sign out there and delete the login"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "which boxes have one", description: "Folders with a package.json at the top; it downloads the first time one starts"),
                HelpRow(name: "what the agent gets", description: "Open, read, click, type and screenshots, and the full set on its own localhost pages. On a site you shared it can do what you can do there, and never read the login"),
                HelpRow(name: "what rv keeps", description: "That site's cookies and page storage, in a file only you can read on this Mac, until you forget it. Your password goes to the site alone"),
                HelpRow(name: "what doesn't work", description: "Touch ID and passkeys saved on your Mac; some sites refuse sign-in from a browser that software controls"),
            ]),
            HelpSection(heading: "Exit codes", rows: [
                HelpRow(name: "0", description: "Closed, signed in, or signed out"),
                HelpRow(name: "1", description: "Nothing shared, or no box with a browser runs here"),
                HelpRow(name: "2", description: "No login for that site in this project"),
                HelpRow(name: "77", description: "Needs you, in your own terminal"),
            ]),
        ]
    )
}
