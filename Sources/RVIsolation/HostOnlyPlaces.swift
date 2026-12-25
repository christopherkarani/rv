import Foundation

/// What a command line can name that this computer has and the box does not:
/// a place, or a program of its system. ``MacOnlyCommand`` and
/// ``BoxMCPReach`` ask it.
package struct HostOnlyPlaces: Sendable {
    /// Places no box has, wherever a command names them.
    var paths: [String]
    /// More places a server's argument means a file of this computer by. A
    /// command may name them for something the box has too (`/usr/bin/env`).
    var argumentPaths: [String] = []
    /// Programs of this system.
    var programs: Set<String>
    /// A program here is this computer's own, unless the image has one of
    /// that name.
    var installs: [String] = []
    /// Whether a server's program is one of this computer also when it is
    /// named by its path and the image has none of that name.
    var checksProgramPaths = false

    static let mac = HostOnlyPlaces(
        paths: ["/Users/", "/opt/homebrew", "/Applications/", "/Library/", "/System/", "/private/var/", "~/", "$HOME", "${HOME}"],
        programs: ["osascript", "afplay", "say", "open", "terminal-notifier", "pbcopy", "pbpaste", "launchctl", "defaults"])

    /// `home` is the account's, which may be anywhere. The Mac's places stay:
    /// settings shared between two computers name them, and a box has none.
    static func linux(home: String?) -> HostOnlyPlaces {
        var places = mac
        places.paths += ["/home/", "/root/", "/opt/", "/snap/", "/nix/", "/srv/", "/mnt/", "/media/", "/run/user/"]
        if let home, home.hasPrefix("/"), home.count > 1 { places.paths.append(home.hasSuffix("/") ? home : home + "/") }
        places.argumentPaths = ["/usr/", "/etc/", "/var/"]
        places.programs.formUnion([
            "notify-send", "xdg-open", "paplay", "pw-play", "aplay", "canberra-gtk-play", "spd-say", "wl-copy",
            "wl-paste", "xclip", "xsel", "zenity", "kdialog", "gdbus", "dbus-send", "systemctl",
        ])
        places.installs = ["/usr/local/"]
        places.checksProgramPaths = true
        return places
    }

    #if os(macOS)
    package static let here = mac
    #else
    package static let here = linux(home: BoxAgentLaunchStaging.passwdHome())
    #endif

    /// The program `command` starts, by its path or bare name.
    static func program(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
    }

    static func name(_ program: String) -> String {
        program.split(separator: "/").last.map(String.init) ?? ""
    }

    /// Whether only this computer can run `command`.
    func matches(_ command: String) -> Bool {
        let text = command.trimmingCharacters(in: .whitespaces)
        if paths.contains(where: { text.contains($0) }) || text == "~" { return true }
        let program = Self.program(text)
        let name = Self.name(program)
        return programs.contains(name)
            || (installs.contains { program.hasPrefix($0) } && BoxMCPReach.imagePrograms.contains(name) == false)
    }

    /// Whether a server's `argument` is, or carries after `=`, a path only
    /// this computer has.
    func names(_ argument: String) -> Bool {
        let value = argument.split(separator: "=", maxSplits: 1).last.map(String.init) ?? argument
        return (paths + argumentPaths).contains { value.hasPrefix($0) } || value == "~"
    }

    /// Whether the image has no program a server could be started with here.
    func isMissingInImage(_ command: String) -> Bool {
        let program = Self.program(command)
        guard program.isEmpty == false, checksProgramPaths || program.contains("/") == false else { return false }
        return BoxMCPReach.imagePrograms.contains(Self.name(program)) == false
    }
}
