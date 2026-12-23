import ArgumentParser

/// A command that only looks: the world in, a reply or a stop out. Preflight's
/// `command-shapes` refuses a file that also prints, asks the owner, reaches
/// rvd or makes a `ChangeAuthority`, which every settings store asks for.
protocol ReadCommand: AsyncParsableCommand {
    func answer(in world: World) async throws(Stop) -> Reply
}

extension ReadCommand {
    func run() async throws {
        do {
            CommandContext.writeStdout(try await answer(in: .current()).text)
        } catch {
            try error.end(Self.self)
        }
    }
}
