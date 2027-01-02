// One page per run: what an agent touched, counted by rv from outside the
// box. Only what rv wrote down goes on it; nothing is guessed.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct Statement: Equatable {
    struct Row: Equatable, Identifiable {
        let id = UUID()
        let a: String
        let b: String
        let c: String
        var red = false
    }
    struct Section: Equatable, Identifiable {
        let id = UUID()
        let head: String
        let rows: [Row]
    }

    let run: String
    let when: String
    let who: String
    let headline: String
    let summary: String
    let sections: [Section]
    let footer: String

    static func of(_ job: Job, held: [Held]) -> Statement {
        let keys = Dictionary(grouping: job.key_uses, by: \.key).map { key, uses in
            Row(a: key, b: "rv added it at " + Set(uses.map(\.to)).sorted().joined(separator: ", "),
                c: Words.count(uses.reduce(0) { $0 + $1.times }, "use", "uses"))
        }.sorted { $0.a < $1.a }
        let sites = job.sites.sorted { $0.times > $1.times }.prefix(8).map { site in
            Row(a: site.to, b: job.key_uses.contains(where: { $0.to == site.to }) ? "with a key rv added" : "", c: site.times.formatted())
        }
        let added = job.files.reduce(0) { $0 + $1.added }, removed = job.files.reduce(0) { $0 + $1.removed }
        var files: [Row] = []
        if !job.files.isEmpty {
            let names = job.files.prefix(2).map { ($0.path as NSString).lastPathComponent }
            let more = job.files.count > 2 ? ", \(job.files.count - 2) more" : ""
            files.append(Row(a: Words.count(job.files.count, "file", "files"), b: names.joined(separator: ", ") + more, c: "+\(added) −\(removed)"))
        }
        if job.commits > 0 { files.append(Row(a: Words.count(job.commits, "commit", "commits"), b: "", c: "")) }
        var stops = job.stops.map { step in
            Row(a: step.what.split(separator: "\n").first.map(String.init) ?? step.what,
                b: step.stop?.harm.isEmpty == false ? step.stop!.harm : "stopped by rv", c: "stopped", red: true)
        }
        let mine = held.filter { job.project != nil && $0.project == job.project }
        stops += mine.map { Row(a: $0.path, b: $0.why, c: "held") }

        var sections: [Section] = []
        sections.append(Section(head: "KEYS", rows: keys.isEmpty ? [Row(a: "none", b: "The agent used no key through rv.", c: "")] : keys))
        sections.append(Section(head: job.in_box ? "SITES THE BOX REACHED" : "SITES REACHED THROUGH RV",
                                rows: sites.isEmpty ? [Row(a: "none", b: "rv saw no connection.", c: "")] : Array(sites)))
        sections.append(Section(head: "FILES", rows: files.isEmpty ? [Row(a: "none", b: "Nothing changed.", c: "")] : files))
        sections.append(Section(head: "STOPPED AND HELD", rows: stops.isEmpty ? [Row(a: "none", b: "rv stopped nothing.", c: "")] : stops))

        let headline: String
        if job.in_box && !keys.isEmpty { headline = "No key left the box." }
        else if job.in_box { headline = "The box used no keys." }
        else { headline = "Every step went past rv." }
        let keyWords = keys.isEmpty ? "used no keys" : "used \(Words.count(keys.count, "key", "keys")) it never saw"
        let summary = "It \(keyWords), reached \(Words.count(job.sites.count, "site", "sites")) and changed \(Words.count(job.files.count, "file", "files")). rv stopped \(Words.count(job.stops.count, "step", "steps")) and held \(Words.count(mine.count, "file", "files"))."
        let began = job.beganAt, ended = job.endedAt ?? job.lastAt
        let day = DateFormatter(); day.dateFormat = "d MMM"
        let ask = job.ask.isEmpty ? "" : " · \u{201C}\(job.ask)\u{201D}"
        return Statement(
            run: shortHash(job.key),
            when: "\(day.string(from: began)) · \(Words.clock(began)) to \(Words.clock(ended))",
            who: "\(Words.agent(job.who))\(job.in_box ? ", in a box" : "") · \(job.place)\(ask)",
            headline: headline, summary: summary, sections: sections,
            footer: "Counted by rv, outside the agent · kept on this Mac")
    }
}

/// Four letters that name a run the same way each time.
func shortHash(_ text: String) -> String {
    var h: UInt32 = 5381
    for byte in text.utf8 { h = (h &<< 5) &+ h &+ UInt32(byte) }
    return String(format: "%04x", h & 0xFFFF)
}

struct StatementPage: View {
    let statement: Statement
    var onExport: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Diamond().fill(Ink.ink).frame(width: 12, height: 12)
                Text("rv statement").font(Face.sans(12.5, .semibold)).foregroundStyle(Ink.ink)
                Spacer()
                Text("run \(statement.run) · \(statement.when)").font(Face.mono(12)).foregroundStyle(Color(hex: 0x55555C))
                if let onClose {
                    Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                        .buttonStyle(.plain).foregroundStyle(Ink.inkDim).padding(.leading, 6)
                }
            }
            Rectangle().fill(Color(hex: 0xD9D7CF)).frame(height: 1).padding(.vertical, 16)
            Text(statement.who).font(Face.sans(13)).foregroundStyle(Color(hex: 0x55555C)).lineLimit(1)
            Text(statement.headline).font(Face.serif(40)).foregroundStyle(Ink.ink).padding(.top, 8)
            Text(statement.summary).font(Face.sans(14.5)).foregroundStyle(Ink.inkSoft).padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(statement.sections) { section in
                Text(section.head).font(Face.sans(11.5)).tracking(0.6).foregroundStyle(Ink.inkDim).padding(.top, 20)
                ForEach(section.rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text(row.a).font(Face.mono(13)).foregroundStyle(row.red ? Color(hex: 0xA1161B) : Ink.ink)
                            .lineLimit(1).frame(width: 170, alignment: .leading)
                        Text(row.b).font(Face.sans(13)).foregroundStyle(Ink.inkSoft).lineLimit(1)
                        Spacer(minLength: 6)
                        Text(row.c).font(Face.mono(13)).foregroundStyle(Ink.ink)
                    }
                    .padding(.vertical, 7)
                    .overlay(alignment: .bottom) { Rectangle().fill(Ink.rule).frame(height: 1) }
                }
            }
            Spacer(minLength: 12)
            HStack {
                Text(statement.footer).font(Face.sans(12)).foregroundStyle(Ink.inkDim)
                Spacer()
                if let onExport {
                    Button(action: onExport) {
                        Text("Export PDF").font(Face.sans(12, .semibold)).foregroundStyle(Ink.paper)
                            .padding(.horizontal, 12).frame(height: 30)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Ink.ink))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 44).padding(.vertical, 36)
        .frame(width: 540, height: 800, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Ink.paper))
        .environment(\.colorScheme, .light)
    }
}

enum PDF {
    /// The page as a PDF, the size it is drawn.
    @MainActor
    static func data(_ statement: Statement) -> Data? {
        let renderer = ImageRenderer(content: StatementPage(statement: statement))
        let data = NSMutableData()
        renderer.render { size, draw in
            var box = CGRect(origin: .zero, size: size)
            guard let consumer = CGDataConsumer(data: data as CFMutableData),
                  let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
        }
        return data as Data
    }

    @MainActor
    static func save(_ statement: Statement) {
        guard let data = data(statement) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "rv statement \(statement.run).pdf"
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }
}
