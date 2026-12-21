/// How to start one upstream server process.
public struct MCPUpstreamLaunch: Sendable, Equatable {
    public var server: String
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String?

    public init(
        server: String, executable: String, arguments: [String], environment: [String: String],
        workingDirectory: String? = nil
    ) {
        self.server = server
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }
}
