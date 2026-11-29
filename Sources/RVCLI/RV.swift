import ArgumentParser
import RVDomain

public struct RV: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "rv",
        abstract: "Block destructive shell commands.",
        version: ProductVersion.semver,
        subcommands: [
            Run.self,
            OpenCode.self,
            Workspace.self,
            BoxCommand.self,
            Test.self,
            Try.self,
            Term.self,
            StatusSummary.self,
            Wait.self,
            Undo.self,
            Explain.self,
            CheckCommand.self,
            PromptCommand.self,
            NewsCommand.self,
            WeekCommand.self,
            TuneCommand.self,
            Packs.self,
            Protect.self,
            Policy.self,
            RuleCommand.self,
            Scan.self,
            Service.self,
            Hook.self,
            Setup.self,
            Init.self,
            Uninstall.self,
            Doctor.self,
            AllowOnceCommand.self,
            AllowlistCommand.self,
            Egress.self,
            Safety.self,
            ProposalsCommand.self,
            Blocks.self,
            Log.self,
            HostCommand.self,
            PauseCommand.self,
            Audit.self,
            Connect.self,
            Secrets.self,
            Keys.self,
            Login.self,
            MCP.self,
            Managed.self,
            ReportCommand.self,
            Operator.self,
        ]
    )

    public init() {}
}
