import Foundation
import Testing

@testable import RVIsolation

/// Which of a person's servers and hooks a box can start, seen from a Linux
/// machine, where the same places mean something in the box too.
@Suite("Host-only places")
struct HostOnlyPlacesTests {
    private static let linux = HostOnlyPlaces.linux(home: "/data/accounts/chris")

    @Test("a server of this machine stays on it", arguments: [
        ("/home/chris/.local/bin/wax-mcp", ["--stdio"]),
        ("/data/accounts/chris/bin/server", []),
        ("node", ["/home/chris/tools/server.mjs"]),
        ("python3", ["--config=/etc/server.toml", "-m", "server"]),
        ("/usr/bin/python3", ["/usr/share/server/main.py"]),
        ("/usr/local/bin/wax-mcp", []),
        ("/usr/bin/uvx", ["mcp-server-time"]),
        ("uvx", ["mcp-server-time"]),
        ("/snap/bin/server", []),
    ])
    func serversOfThisMachine(command: String, arguments: [String]) {
        #expect(BoxMCPReach.macOnly(command: command, arguments: arguments, places: Self.linux))
    }

    @Test("a server the image can start goes into the box", arguments: [
        ("npx", ["-y", "@upstash/context7-mcp"]),
        ("/usr/bin/python3", ["-m", "server"]),
        ("/usr/local/bin/node", ["server.js"]),
        ("/usr/bin/env", ["node", "server.js"]),
        ("python3", ["-m", "server", "--path=/api"]),
    ])
    func serversOfTheBox(command: String, arguments: [String]) {
        #expect(BoxMCPReach.macOnly(command: command, arguments: arguments, places: Self.linux) == false)
    }

    @Test("a hook that needs this machine is left out of the box, any other goes in")
    func hooks() {
        for hook in ["notify-send done", "/usr/bin/paplay /usr/share/sounds/x.oga", "python3 /home/chris/hook.py",
                     "/usr/local/bin/my-hook", "/data/accounts/chris/hook.sh", "osascript -e 'beep'", "~/hook.sh"] {
            #expect(MacOnlyCommand.matches(hook, places: Self.linux), "\(hook)")
        }
        for hook in ["/usr/bin/jq -r .tool", "python3 .claude/hooks/check.py", "npm run lint", "echo done", ""] {
            #expect(MacOnlyCommand.matches(hook, places: Self.linux) == false, "\(hook)")
        }
    }

    @Test("a Mac asks what it did before")
    func mac() {
        #expect(MacOnlyCommand.matches("notify-send done", places: .mac) == false)
        #expect(MacOnlyCommand.matches("/usr/local/bin/my-hook", places: .mac) == false)
        #expect(BoxMCPReach.macOnly(command: "/usr/local/bin/wax-mcp", arguments: ["/etc/x"], places: .mac) == false)
        #expect(BoxMCPReach.macOnly(command: "wax-mcp", arguments: [], places: .mac))
    }

    @Test("an account without a home of its own names no place", arguments: [nil, "/", "home"])
    func noHome(home: String?) {
        #expect(MacOnlyCommand.matches("/usr/bin/jq .", places: .linux(home: home)) == false)
    }
}
