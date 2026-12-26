/// The box's own browser: Chromium from the `browser` add-on, one per VM,
/// on its own screen, so an agent building a web page never needs the Mac's
/// browser (Chris, 23 Dec 2026, the box-browser page).
///
/// ``service`` is one root process per VM, like ``BoxLocalCertificate``'s:
/// the holder starts it beside the guest init and keeps its stdin and
/// stdout, one JSON line per message. Nothing in the VM can reach those two
/// pipes, so what travels on them (the person's keys and pictures while
/// they sign in, and the logins they shared) never passes the agent. It
/// runs Chromium as a user of its own over a private pipe (no debugging
/// port), and gives agents a small MCP server on ``agentSocket``: open,
/// read, click, type, screenshot. No cookies, no storage and no debugger;
/// scripts only on the box's own localhost pages.
///
/// The Chromium profile is made new on every boot. A login the person
/// shared lives on the Mac (``loginsFolder(stateRoot:project:)``), holds one
/// site's cookies and storage, and is put back when Chromium starts, so
/// forgetting a site is deleting its entry.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxBrowser.swift` is a symlink
/// to this file. Keep it pure: no imports, no I/O.
package enum BoxBrowser {
    /// The add-on that brings Chromium (``BoxAgentImage/Addon/name``).
    package static let addonName = "browser"
    package static let mount = "/opt/rv/browser"
    /// The guest loopback port of Chromium's way out: it adds the password
    /// rv's proxy wants, which Chromium cannot give. Never offered to the
    /// Mac as a port the project opened.
    package static let port = 61_390
    /// Where the agent's own tools (Puppeteer, Lighthouse, test runners)
    /// look for a Chrome: the add-on's.
    private static let chromeNames = ["PUPPETEER_EXECUTABLE_PATH", "CHROME_PATH", "CHROME_BIN"]

    /// An agent's environment in a box whose browser came up. A Chromium the
    /// project's own Playwright downloads reads `ALL_PROXY` first and can't
    /// give a password; curl, npm and the rest keep to their `HTTPS_PROXY`.
    /// Both lead to rv's proxy and its rules. What is set already stays.
    package static func applied(to environment: [String]) -> [String] {
        let names = Set(environment.map { $0.prefix { $0 != "=" }.uppercased() })
        var added = chromeNames.filter { names.contains($0) == false }.map { "\($0)=/opt/google/chrome/chrome" }
        if names.contains("HTTPS_PROXY"), names.contains("ALL_PROXY") == false {
            added.append("ALL_PROXY=http://127.0.0.1:\(port)")
        }
        return environment + added
    }
    /// Where an agent's `browser` MCP server connects.
    package static let agentSocket = "/run/rv-browser/agent.sock"
    /// The MCP server's name in every agent's config.
    package static let serverName = "browser"
    /// The service's start line, and one login file, at most.
    package static let maximumLoginBytes = 64 * 1024 * 1024
    /// The longest line rv takes from the service or a person's window: a
    /// picture of a large page, base64.
    package static let maximumLineBytes = 32 * 1024 * 1024

    /// The holder's refusal when the VM has none (`rv browser` shows its own
    /// words, found by ``missingStatus``).
    package static let missingLine = "this box has no browser"
    /// `rv-microvm browser`: the box runs, without a browser.
    package static let missingStatus: Int32 = 70

    /// Guest argv of the service. Everything it needs to know comes on its
    /// stdin, because every user in the VM can read a process's words.
    package static var arguments: [String] { ["python3", "-I", "-c", service] }

    /// The service's program: Chromium and the way out, the agents' tools,
    /// the logins, and the person's side.
    package static var service: String { [chromium, tools, logins, serving].joined(separator: "\n") }

    /// The logins one project's box holds, a file per site. Directly in the
    /// state root, where no agent on the Mac may read
    /// (`SecretPathGuard.boxFolderHoldsToken`).
    package static func loginsFolder(stateRoot: String, project: BoxProjectID) -> String {
        var root = stateRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return "\(root)/browser-logins/\(project.rawValue)"
    }

    /// argv of an agent's `browser` server, after `python3`: `agent` is the
    /// name the person sees beside "is driving".
    package static func clientArguments(agent: String) -> [String] { ["-I", "-c", client, agentSocket, agent] }

    /// argv of `rv-microvm browser`, which carries the service's lines to
    /// `rv browser` on the Mac.
    package static func helperArguments(helper: String, id: BoxProjectID, project: String) -> [String] {
        [helper, "browser", "--box-id", id.rawValue, "--workspace", project]
    }

    /// Joins an agent's MCP connection to the service. When the browser did
    /// not come up, it says so to every request rather than dying, so the
    /// agent hears why.
    static let client = #"""
        import json, os, socket, sys, threading
        s = socket.socket(socket.AF_UNIX)
        try:
            s.connect(sys.argv[1])
        except OSError:
            for line in sys.stdin:
                asked = json.loads(line)
                if "id" in asked:
                    print(json.dumps({"jsonrpc": "2.0", "id": asked["id"], "error": {
                        "code": -32000, "message": "this box's browser is not running; end the agent and start it again"}}), flush=True)
            sys.exit(0)
        s.sendall((sys.argv[2] + "\n").encode())
        def up():
            while True:
                data = os.read(0, 65536)
                if not data:
                    s.shutdown(socket.SHUT_WR)
                    return
                s.sendall(data)
        threading.Thread(target=up, daemon=True).start()
        while True:
            data = s.recv(65536)
            if not data:
                break
            os.write(1, data)
        """#

    /// A site as the person names it (`staging.shop.com`, or an address on
    /// it), lowercased, or nil when it is not one a login can be kept for:
    /// a full name with a dot, no address by number, nothing local.
    package static func site(_ typed: String) -> String? {
        var name = Substring(typed.lowercased())
        for scheme in ["https://", "http://"] where name.hasPrefix(scheme) { name = name.dropFirst(scheme.count) }
        name = name.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if name.hasSuffix(":443") { name = name.dropLast(4) }
        while name.hasSuffix(".") { name = name.dropLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, name.utf8.count <= 253, name.hasSuffix(".localhost") == false,
            labels.allSatisfy({ label in
                (1...63).contains(label.utf8.count) && label.hasPrefix("-") == false && label.hasSuffix("-") == false
                    && label.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
            }),
            let last = labels.last, last.utf8.count >= 2, last.utf8.first.map({ $0 >= 0x61 }) == true
        else { return nil }
        return String(name)
    }
}

extension BoxAttachRequest {
    /// `rv browser` on the Mac: from then on the connection's stdin and
    /// stdout frames are the service's JSON lines. Schema 3, so a holder
    /// from before the browser refuses it.
    package static let browserSchema = 3

    package static func browser(project: String) -> BoxAttachRequest {
        var request = BoxAttachRequest(
            project: project, image: "", agent: "rv", command: [], environment: [], terminal: false, relayPorts: [],
            publishPorts: [])
        request.schema = browserSchema
        return request
    }

    /// The first proxy address the agent was given, which the browser goes
    /// out by too.
    package var proxyAddress: String? {
        environment.first { $0.hasPrefix("HTTPS_PROXY=") }.map { String($0.dropFirst("HTTPS_PROXY=".count)) }
    }
}
