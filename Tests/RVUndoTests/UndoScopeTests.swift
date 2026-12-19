import Foundation
import Testing
@testable import RVUndo

/// Where `rv undo` offers a copy (N22: a copy of a file outside any
/// repository was offered in every folder).
@Suite("Undo copies are offered where the agent worked")
struct UndoScopeTests {
    static func manifest(repoRoot: String, kind: UndoManifest.Kind, scope: String?) -> UndoManifest {
        var manifest = UndoManifest(
            schema: 1, id: "c1", createdAt: Date(timeIntervalSince1970: 1_800_000_000), host: "claude", command: "cp",
            reason: .watched, repoRoot: repoRoot, kind: kind, git: nil, paths: ["/elsewhere/a.md"], tally: UndoTally(),
            notes: [])
        manifest.scope = scope
        return manifest
    }

    @Test("a repository's copies only in that repository")
    func repositoryCopies() {
        let copy = Self.manifest(repoRoot: "/w/app", kind: .files, scope: nil)
        #expect(copy.isOffered(repository: "/w/app", cwd: "/w/app/src"))
        #expect(copy.isOffered(repository: "/w/other", cwd: "/w/other") == false)
        #expect(copy.isOffered(repository: nil, cwd: "/tmp") == false)
    }

    @Test("an outside copy where the agent worked, not in every folder")
    func outsideCopies() {
        let fromRepo = Self.manifest(repoRoot: "", kind: .outside, scope: "/w/app")
        #expect(fromRepo.isOffered(repository: "/w/app", cwd: "/w/app"))
        #expect(fromRepo.isOffered(repository: "/w/other", cwd: "/w/other") == false)
        #expect(fromRepo.isOffered(repository: nil, cwd: "/tmp/scratch") == false)

        let fromScratch = Self.manifest(repoRoot: "", kind: .outside, scope: "/s/scratch")
        #expect(fromScratch.isOffered(repository: nil, cwd: "/s/scratch"))
        #expect(fromScratch.isOffered(repository: nil, cwd: "/s/scratch/sub"))
        #expect(fromScratch.isOffered(repository: nil, cwd: "/s/scratchpad") == false)
        #expect(fromScratch.isOffered(repository: "/w/app", cwd: "/w/app") == false)
    }

    @Test("an older outside copy with no scope stays out of repositories")
    func legacyOutsideCopies() {
        let legacy = Self.manifest(repoRoot: "", kind: .outside, scope: nil)
        #expect(legacy.isOffered(repository: nil, cwd: "/tmp"))
        #expect(legacy.isOffered(repository: "/w/app", cwd: "/w/app") == false)
    }

    @Test("a copy written before scope existed still decodes")
    func decodesWithoutScope() throws {
        let copy = Self.manifest(repoRoot: "", kind: .outside, scope: "/w/app")
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(copy)) as? [String: Any])
        object["scope"] = nil
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(UndoManifest.self, from: data)
        #expect(decoded.scope == nil)
    }
}
