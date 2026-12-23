import ArgumentParser

/// A command that only looks: the world in, a reply or a stop out. It has no
/// way to change anything, so nothing about it needs a safety review.
protocol ReadCommand: AsyncParsableCommand {
    func answer(in world: World) async throws(Stop) -> Reply
}

extension ReadCommand {
    func run() async throws {
        do {
            CommandContext.writeStdout(try await answer(in: .current()).text)
        } catch {
            try error.end()
        }
    }
}
