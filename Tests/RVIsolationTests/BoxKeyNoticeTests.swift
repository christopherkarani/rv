import Foundation
@testable import RVIsolation
import Testing

/// An agent ran `rv keys add <word>`: its person hears about it once.
@Suite("An agent asks for a key")
struct BoxKeyNoticeTests {
    @Test func thePersonIsToldOnceADayAndNotFloodedWithNames() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-asked-\(UUID().uuidString)", isDirectory: true)
        let shop = home.appendingPathComponent("shop", isDirectory: true)
        let config = home.appendingPathComponent(".config/rv", isDirectory: true)
        for folder in [shop, config] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: home) }
        var told: [String] = []
        func ask(_ word: String, _ now: Date = Date()) -> String? {
            BoxKeyNotice.asked(word, agent: "claude", directory: shop, home: home, configDirectory: config, now: now) { told.append($0) }
        }
        #expect(ask("stripe") == "Stripe")
        #expect(told == ["claude in shop needs your Stripe key. Add it: rv keys add stripe"])
        #expect(ask("stripe") == "Stripe", "still asked for, and not told twice")
        #expect(told.count == 1)
        for word in ["openai", "anthropic", "linear", "notion"] { #expect(ask(word) != nil, "\(word)") }
        #expect(told.count == 5)
        #expect(ask("sentry") == nil, "five names a day is enough")
        #expect(told.count == 5)
        #expect(ask("$(id)") == nil)
    }
}
