// `RvMac --render <feed.json> <folder>`: pictures of the window for a made-up
// feed, so that a Mac without agents can show how each part looks. Nothing
// here is live; the pictures are for checking the look.

import AppKit
import SwiftUI

enum Render {
    struct Asked {
        let feed: URL
        let folder: URL
    }

    static func asked() -> Asked? {
        let args = CommandLine.arguments
        guard let at = args.firstIndex(of: "--render"), args.count > at + 2 else { return nil }
        return Asked(feed: URL(fileURLWithPath: args[at + 1]), folder: URL(fileURLWithPath: args[at + 2]))
    }

    @MainActor
    static func run(_ asked: Asked) {
        do {
            let data = try Data(contentsOf: asked.feed)
            let snapshot = try JSONDecoder().decode(FeedSnapshot.self, from: data)
            try FileManager.default.createDirectory(at: asked.folder, withIntermediateDirectories: true)
            let now = Stamp.date(snapshot.now)
            for scene in scenes(snapshot, now: now) {
                let model = AppModel()
                model.frozen = now
                model.feed.load(snapshot, movements: scene.movements)
                scene.set(model)
                let view = ZStack { Ink.stage; scene.view(model) }.environment(\.colorScheme, .dark)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                    print("could not draw \(scene.name)")
                    continue
                }
                try png.write(to: asked.folder.appendingPathComponent("\(scene.name).png"))
                print("drew \(scene.name)")
            }
            exit(0)
        } catch {
            print("render failed: \(error)")
            exit(1)
        }
    }

    struct Scene {
        let name: String
        var movements: [Movement] = []
        var set: @MainActor (AppModel) -> Void = { _ in }
        var view: @MainActor (AppModel) -> AnyView = { AnyView(ContentView(model: $0)) }
    }

    @MainActor
    static func scenes(_ feed: FeedSnapshot, now: Date) -> [Scene] {
        func box(_ who: String) -> String { feed.jobs.first { $0.who == who }.map(Wall.boxKey) ?? "" }
        let plain = [("Claude", "api.anthropic.com", 0.5), ("Codex", "api.openai.com", 0.9), ("Pi", "api.x.ai", 0.3),
                     ("Claude", "registry.npmjs.org", 1.1)].map {
            Movement(box: box($0.0), site: $0.1, kind: .plain, born: now.addingTimeInterval(-$0.2))
        }
        return [
            Scene(name: "1-own-box", movements: plain, set: { $0.selected = box("Claude") }),
            Scene(name: "2-key-before-rv", movements: plain + [Movement(box: box("Claude"), site: "api.stripe.com", kind: .key("STRIPE_SECRET_KEY"), born: now.addingTimeInterval(-0.3))],
                  set: { $0.selected = box("Claude") }),
            Scene(name: "2-key-after-rv", movements: plain + [Movement(box: box("Claude"), site: "api.stripe.com", kind: .key("STRIPE_SECRET_KEY"), born: now.addingTimeInterval(-0.9))],
                  set: { $0.selected = box("Claude") }),
            Scene(name: "3-stopped", movements: [Movement(box: box("Codex"), site: "", kind: .stopped("git push --force origin main"), born: now.addingTimeInterval(-0.8))],
                  set: { $0.selected = box("Codex") }),
            Scene(name: "3-files", set: { $0.selected = box("Codex"); $0.tab = .files }),
            Scene(name: "4-browser-tab", set: { $0.selected = box("Pi"); $0.tab = .browser }),
            Scene(name: "5-team", set: { $0.place = .team }),
            Scene(name: "5-statement", set: { model in
                model.selected = box("Claude")
                if let job = feed.jobs.first(where: { $0.who == "Claude" }) { model.statement = Statement.of(job, held: feed.held) }
            }),
            Scene(name: "5-team-statement", set: { model in
                model.place = .team
                model.teamRun = "1"
                model.statement = Statement.of(Example.runs[0].job, held: [])
            }),
            Scene(name: "6-menu-bar", view: { AnyView(MenuBarContent(model: $0).background(Color(hex: 0x1C1C24))) }),
        ]
    }
}
