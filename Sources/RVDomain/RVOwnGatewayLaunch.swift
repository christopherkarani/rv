/// A command line that starts rv's own MCP gateway: `rv mcp serve …`, by
/// the program names rv installs (the `rv` shim and the `rv-cli` it runs).
/// Read back from a host config or mcp.json as one more MCP server, the
/// gateway would start itself without end, so nothing treats it as one.
public enum RVOwnGatewayLaunch {
    public static let programs: Set<String> = ["rv", "rv-cli"]

    public static func matches(command: String, arguments: [String]) -> Bool {
        guard arguments.count >= 2, arguments[0] == "mcp", arguments[1] == "serve" else { return false }
        return programs.contains(PathText.lastComponent(command))
    }
}
