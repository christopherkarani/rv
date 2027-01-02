// How rv looks on a Mac: the same colours, marks and type as rv's pages.

import AppKit
import CoreText
import SwiftUI

enum Ink {
    static let stage = Color(hex: 0x07080C)
    static let window = Color(hex: 0x0C0C0F).opacity(0.97)
    static let titlebar = Color(hex: 0x141419)
    static let pane = Color(hex: 0x0C0C10)
    static let card = Color(hex: 0x0E0F14)
    static let inspector = Color(hex: 0x0A0A0D)
    static let terminal = Color(hex: 0x050507)
    static let line = Color(hex: 0x1F1F25)
    static let lineSoft = Color(hex: 0x17171C)
    static let wire = Color(hex: 0x24242B)
    static let border = Color(hex: 0x22222A)

    static let text = Color(hex: 0xEDEDED)
    static let soft = Color(hex: 0xC4C4CC)
    static let dim = Color(hex: 0x8A8A94)
    static let faint = Color(hex: 0x70707A)

    static let green = Color(hex: 0x45D483)
    static let blue = Color(hex: 0x8FB0FF)
    static let red = Color(hex: 0xFF6166)
    static let amber = Color(hex: 0xF5B041)

    static let paper = Color(hex: 0xF7F6F1)
    static let ink = Color(hex: 0x17171A)
    static let inkSoft = Color(hex: 0x3A3A40)
    static let inkDim = Color(hex: 0x6B6B72)
    static let rule = Color(hex: 0xE4E2DA)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

enum Face {
    /// Registers the fonts that come with the app. Without them the Mac's own
    /// fonts stand in, which look close.
    static func register() {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files where ["ttf", "otf"].contains(file.pathExtension.lowercased()) {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }

    private static func has(_ family: String) -> Bool {
        NSFontManager.shared.availableFontFamilies.contains(family)
    }

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        if has("Geist") {
            return .custom("Geist", size: size).weight(weight)
        }
        return .system(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        if has("Geist Mono") {
            return .custom("Geist Mono", size: size).weight(weight)
        }
        return .system(size: size, weight: weight, design: .monospaced)
    }

    static func serif(_ size: CGFloat) -> Font {
        if has("Newsreader") {
            return .custom("Newsreader", size: size).weight(.medium)
        }
        return .system(size: size, weight: .medium, design: .serif)
    }
}

/// rv's diamond.
struct Diamond: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        p.closeSubpath()
        return p
    }
}

/// The spinner of rv's command line.
enum Spin {
    static let glyphs = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
    static func at(_ date: Date, offset: Int = 0) -> String {
        let i = (Int(date.timeIntervalSinceReferenceDate * 10) + offset) % glyphs.count
        return String(glyphs[max(0, i)])
    }
}

enum Words {
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    static func count(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n) \(n == 1 ? one : many)"
    }

    static func agent(_ who: String) -> String {
        who.lowercased()
    }
}
