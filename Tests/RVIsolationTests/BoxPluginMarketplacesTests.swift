import Foundation
import Testing
@testable import RVIsolation

@Suite("Box plugin marketplaces")
struct BoxPluginMarketplacesTests {
    private let known = Data(#"""
        {
          "acme": {"source": {"source": "github", "repo": "acme/claude-plugins"}, "installLocation": "/Users/me/.claude/plugins/marketplaces/acme"},
          "mine": {"source": {"source": "directory", "path": "/Users/me/dev/plugins"}, "installLocation": "/Users/me/dev/plugins"},
          "sneaky": {"source": {"source": "git", "url": "/Users/me/repo.git"}},
          "tools": {"source": {"source": "git", "url": "https://git.example.com/tools.git", "ref": "main"}},
          "unused": {"source": {"source": "github", "repo": "x/unused"}}
        }
        """#.utf8)

    @Test("enabled plugins' fetchable marketplaces are declared for the box")
    func declares() throws {
        let settings: [String: Any] = [
            "enabledPlugins": [
                "lint@acme": true, "fmt@acme": true, "local@mine": true, "bad@sneaky": true, "deploy@tools": true,
                "off@unused": false, "dev@inline": true, "x@synced": true,
            ],
        ]
        let declared = BoxPluginMarketplaces.declare(settings, known: known)
        let extra = try #require(declared["extraKnownMarketplaces"] as? [String: Any])
        #expect(Set(extra.keys) == ["acme", "tools"])
        let acme = try #require((extra["acme"] as? [String: Any])?["source"] as? [String: String])
        #expect(acme == ["source": "github", "repo": "acme/claude-plugins"])
        #expect(declared["enabledPlugins"] != nil)
    }

    @Test("a declaration the user wrote is kept; nothing enabled changes nothing")
    func keeps() throws {
        let mine: [String: Any] = ["source": ["source": "github", "repo": "me/fork"]]
        let settings: [String: Any] = ["enabledPlugins": ["lint@acme": true], "extraKnownMarketplaces": ["acme": mine]]
        let declared = BoxPluginMarketplaces.declare(settings, known: known)
        let acme = try #require((declared["extraKnownMarketplaces"] as? [String: Any])?["acme"] as? [String: Any])
        #expect((acme["source"] as? [String: String])?["repo"] == "me/fork")
        #expect(BoxPluginMarketplaces.declare(["theme": "dark"], known: known).keys.sorted() == ["theme"])
        #expect(BoxPluginMarketplaces.declare(["enabledPlugins": ["a@acme": true]], known: nil)["extraKnownMarketplaces"] == nil)
    }

    @Test("the staged settings file gets the declarations and keeps its kind")
    func stagedFile() throws {
        var plan = BoxHomeStagingPlan()
        plan.files.append(BoxHomeFile(
            path: ".claude/settings.json", contents: Data(#"{"enabledPlugins":{"lint@acme":true}}"#.utf8)))
        plan.declarePluginMarketplaces(known: known)
        let file = try #require(plan.file(".claude/settings.json"))
        #expect(file.rvOwned)
        let object = try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
        #expect((object["extraKnownMarketplaces"] as? [String: Any])?["acme"] != nil)
    }
}
