// The map: each agent's box on the left, rv in the middle, the sites they
// reach on the right. Every line is a real connection from rv's log.

import SwiftUI

// MARK: - What the map shows

struct AgentCard: Identifiable, Equatable {
    let id: String
    let job: Job
    let name: String
    let place: String
    let inBox: Bool
    let open: Bool
    let lastLine: String
    let counts: String
    let sites: Int
    let keyUses: Int
    let stops: Int
}

struct SiteRow: Identifiable, Equatable {
    let id: String
    let count: Int
}

struct WallModel: Equatable {
    var cards: [AgentCard]
    var sites: [SiteRow]
    var connections: Int
    var keysAdded: Int
    var stops: Int

    static func of(_ feed: FeedSnapshot, now: Date = Date()) -> WallModel {
        let calendar = Calendar.current
        let today = feed.jobs.filter { calendar.isDate($0.lastAt, inSameDayAs: now) || $0.open_box != nil || $0.ended == nil }
        var groups: [String: [Job]] = [:]
        var order: [String] = []
        for job in today {
            let key = Wall.boxKey(job)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(job)
        }
        let open = Set(feed.boxes)
        var cards: [AgentCard] = order.compactMap { key in
            guard let jobs = groups[key], let newest = jobs.max(by: { $0.lastAt < $1.lastAt }) else { return nil }
            let sites = Set(jobs.flatMap { $0.sites.map(\.to) } + jobs.flatMap { $0.key_uses.map(\.to) }).count
            let keyNames = Set(jobs.flatMap(\.keys)).count
            let stops = jobs.reduce(0) { $0 + $1.stops.count }
            let last = newest.steps.last.map { Wall.short($0) } ?? (newest.ask.isEmpty ? newest.doing : "› " + newest.ask)
            return AgentCard(
                id: key, job: newest,
                name: Words.agent(newest.who),
                place: newest.place,
                inBox: newest.in_box,
                open: newest.open_box.map { open.contains($0) } ?? false,
                lastLine: last,
                counts: "\(Words.count(sites, "site", "sites")) · \(Words.count(keyNames, "key", "keys")) · \(stops) stopped",
                sites: sites, keyUses: keyNames, stops: stops)
        }
        cards.sort { a, b in
            if a.open != b.open { return a.open }
            return a.job.lastAt > b.job.lastAt
        }
        cards = Array(cards.prefix(6))

        var counts: [String: Int] = [:]
        for job in today {
            job.sites.forEach { counts[$0.to, default: 0] += $0.times }
            job.key_uses.forEach { counts[$0.to, default: 0] += 0 }
        }
        let sites = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(6).map { SiteRow(id: $0.key, count: $0.value) }
        let connections = counts.values.reduce(0, +)
        let keysAdded = today.reduce(0) { $0 + $1.key_uses.reduce(0) { $0 + $1.times } }
        let stops = today.reduce(0) { $0 + $1.stops.count }
        return WallModel(cards: cards, sites: Array(sites), connections: connections, keysAdded: keysAdded, stops: stops)
    }
}

enum Wall {
    /// How long a dot takes from a box to its site.
    static let travel: TimeInterval = 1.4
    static let gate = CGPoint(x: 400, y: 202)
    static let siteX: CGFloat = 556
    static let siteWidth: CGFloat = 220

    /// One box, or one agent's session outside a box, is one card.
    static func boxKey(_ job: Job) -> String {
        job.open_box ?? (job.in_box ? "box:" + job.session : job.session)
    }

    static func cardFrame(_ i: Int, of n: Int) -> CGRect {
        if n <= 3 {
            return CGRect(x: 24, y: CGFloat(56 + 104 * i), width: 240, height: 84)
        }
        return CGRect(x: 24, y: CGFloat(40 + 52 * i), width: 240, height: 44)
    }

    static func siteY(_ j: Int) -> CGFloat { CGFloat(62 + 52 * j) }

    static func short(_ step: Step) -> String {
        let what = step.what.split(separator: "\n").first.map(String.init) ?? step.what
        switch step.did {
        case "ran": return (step.stop != nil ? "✕ " : "run  ") + what
        case "wrote": return "edit  " + what
        case "read": return "read  " + what
        case "removed": return "delete  " + what
        case "home": return "came home  " + what
        default: return what
        }
    }

    /// A command in a few words, for a chip: `git push --force`.
    static func brief(_ what: String) -> String {
        let words = what.split(separator: " ").prefix(4)
        let flags = words.dropFirst(2).filter { $0.hasPrefix("-") }
        return (words.prefix(2) + flags).joined(separator: " ").prefix(24).description
    }

    /// The way a dot goes: out of the box, into rv, out to the site.
    static func path(from box: CGFloat, to site: CGFloat) -> [CGPoint] {
        [CGPoint(x: 264, y: box), CGPoint(x: 322, y: box), CGPoint(x: 322, y: gate.y), CGPoint(x: 368, y: gate.y),
         CGPoint(x: 432, y: gate.y), CGPoint(x: 490, y: gate.y), CGPoint(x: 490, y: site), CGPoint(x: siteX, y: site)]
    }

    static func point(on pts: [CGPoint], at p: CGFloat) -> CGPoint {
        var lengths: [CGFloat] = []
        for i in 0..<(pts.count - 1) { lengths.append(abs(pts[i + 1].x - pts[i].x) + abs(pts[i + 1].y - pts[i].y)) }
        var want = max(0, min(1, p)) * lengths.reduce(0, +)
        for i in 0..<lengths.count {
            if want <= lengths[i] || i == lengths.count - 1 {
                let f = lengths[i] == 0 ? 0 : min(1, want / lengths[i])
                return CGPoint(x: pts[i].x + (pts[i + 1].x - pts[i].x) * f, y: pts[i].y + (pts[i + 1].y - pts[i].y) * f)
            }
            want -= lengths[i]
        }
        return pts[0]
    }

    /// How far along the way rv is.
    static func gateShare(_ pts: [CGPoint]) -> CGFloat {
        var total: CGFloat = 0, toGate: CGFloat = 0
        for i in 0..<(pts.count - 1) {
            let d = abs(pts[i + 1].x - pts[i].x) + abs(pts[i + 1].y - pts[i].y)
            total += d
            if i < 3 { toGate += d }
        }
        return total == 0 ? 0 : toGate / total
    }
}

// MARK: - The view

struct WallView: View {
    let model: WallModel
    let movements: [Movement]
    @Binding var selected: String?
    let title: String
    var dataNote: String? = nil
    /// For pictures: the moment to draw, instead of now.
    var frozen: Date? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            header
            TimelineView(.animation) { timeline in
                let now = frozen ?? timeline.date
                ZStack(alignment: .topLeading) {
                    wires
                    ForEach(Array(model.cards.enumerated()), id: \.element.id) { i, card in
                        CardView(card: card, compact: model.cards.count > 3, selected: selected == card.id, now: now)
                            .frame(width: 240, height: Wall.cardFrame(i, of: model.cards.count).height)
                            .offset(x: 24, y: Wall.cardFrame(i, of: model.cards.count).minY)
                            .onTapGesture { selected = card.id }
                    }
                    gate(now)
                    ForEach(Array(model.sites.enumerated()), id: \.element.id) { j, site in
                        siteRow(site, y: Wall.siteY(j), lit: arrived(at: site.id, now: now))
                    }
                    if model.sites.isEmpty {
                        Text("Sites appear here as agents reach them.")
                            .font(Face.sans(12)).foregroundStyle(Ink.faint)
                            .frame(width: 220, alignment: .leading)
                            .offset(x: Wall.siteX, y: 52)
                    }
                    particles(now)
                }
            }
            .frame(width: 800, height: 400, alignment: .topLeading)
        }
        .frame(width: 800, height: 400, alignment: .topLeading)
    }

    private var header: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 8) {
                Text(title).font(Face.sans(12)).foregroundStyle(Ink.dim)
                if let dataNote {
                    Text(dataNote).font(Face.sans(11)).foregroundStyle(Ink.amber)
                        .padding(.horizontal, 7).frame(height: 18)
                        .overlay(Capsule().stroke(Ink.amber.opacity(0.5)))
                }
            }
            .offset(x: 24, y: 10)
            Text("Every connection leaves through rv").font(Face.sans(12)).foregroundStyle(Ink.dim)
                .frame(width: 220).offset(x: 290, y: 14)
            Text("Out in the world").font(Face.sans(12)).foregroundStyle(Ink.dim).offset(x: 556, y: 14)
        }
    }

    private var wires: some View {
        Canvas { ctx, _ in
            let n = model.cards.count
            var p = Path()
            let ys = (0..<n).map { Wall.cardFrame($0, of: n).midY }
            for y in ys { p.move(to: CGPoint(x: 264, y: y)); p.addLine(to: CGPoint(x: 322, y: y)) }
            if let lo = (ys + [Wall.gate.y]).min(), let hi = (ys + [Wall.gate.y]).max(), n > 0 {
                p.move(to: CGPoint(x: 322, y: lo)); p.addLine(to: CGPoint(x: 322, y: hi))
            }
            p.move(to: CGPoint(x: 322, y: Wall.gate.y)); p.addLine(to: CGPoint(x: 368, y: Wall.gate.y))
            p.move(to: CGPoint(x: 432, y: Wall.gate.y)); p.addLine(to: CGPoint(x: 490, y: Wall.gate.y))
            let sy = (0..<model.sites.count).map(Wall.siteY)
            if let lo = (sy + [Wall.gate.y]).min(), let hi = (sy + [Wall.gate.y]).max(), !sy.isEmpty {
                p.move(to: CGPoint(x: 490, y: lo)); p.addLine(to: CGPoint(x: 490, y: hi))
            }
            for y in sy { p.move(to: CGPoint(x: 490, y: y)); p.addLine(to: CGPoint(x: Wall.siteX, y: y)) }
            ctx.stroke(p, with: .color(Ink.wire), lineWidth: 1)
        }
        .frame(width: 800, height: 400)
    }

    private func recent(_ kind: (Movement.Kind) -> Bool, now: Date, within: TimeInterval) -> Bool {
        movements.contains { m in
            guard kind(m.kind) else { return false }
            let at = m.born.addingTimeInterval(Wall.travel * 0.4)
            return now >= at && now.timeIntervalSince(at) < within
        }
    }

    private func gate(_ now: Date) -> some View {
        let stop = recent({ if case .stopped = $0 { return true } else { return false } }, now: now, within: 1.2)
        let key = recent({ if case .key = $0 { return true } else { return false } }, now: now, within: 0.9)
        let edge = stop ? Ink.red : key ? Ink.green : Ink.blue
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(edge.opacity(stop || key ? 0.12 : 0.08))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(edge, lineWidth: 1.5))
                .frame(width: 44, height: 44)
                .rotationEffect(.degrees(45))
                .offset(x: 378, y: 180)
                .animation(.easeOut(duration: 0.25), value: edge)
            Text("rv").font(Face.sans(13, .bold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).offset(x: 378, y: 180)
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    Text(model.connections.formatted()).font(Face.mono(11.5)).foregroundStyle(Ink.text)
                    Text("connections").font(Face.sans(11.5)).foregroundStyle(Ink.dim)
                }
                HStack(spacing: 4) {
                    Text("\(model.keysAdded)").font(Face.mono(11.5)).foregroundStyle(Ink.blue)
                    Text(model.keysAdded == 1 ? "real key added ·" : "real keys added ·").font(Face.sans(11.5)).foregroundStyle(Ink.dim)
                    Text("\(model.stops)").font(Face.mono(11.5)).foregroundStyle(model.stops > 0 ? Ink.red : Ink.text)
                    Text("stopped").font(Face.sans(11.5)).foregroundStyle(Ink.dim)
                }
            }
            .frame(width: 240).offset(x: 280, y: 238)
        }
    }

    private func arrived(at site: String, now: Date) -> Bool {
        movements.contains { m in
            m.site == site && now.timeIntervalSince(m.born) >= Wall.travel && now.timeIntervalSince(m.born) < Wall.travel + 0.5
        }
    }

    private func siteRow(_ site: SiteRow, y: CGFloat, lit: Bool) -> some View {
        HStack(spacing: 8) {
            Text(site.id).font(Face.mono(12.5)).foregroundStyle(lit ? .white : Ink.soft).lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            Text("×" + site.count.formatted()).font(Face.mono(11.5)).foregroundStyle(Ink.faint)
        }
        .padding(.horizontal, 12)
        .frame(width: Wall.siteWidth, height: 36)
        .background(RoundedRectangle(cornerRadius: 9).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(lit ? Color(hex: 0x4A4A55) : Ink.line))
        .offset(x: Wall.siteX, y: y - 18)
    }

    private func particles(_ now: Date) -> some View {
        Canvas { ctx, _ in
            let n = model.cards.count
            let cardY = Dictionary(uniqueKeysWithValues: model.cards.enumerated().map { ($0.element.id, Wall.cardFrame($0.offset, of: n).midY) })
            let siteY = Dictionary(uniqueKeysWithValues: model.sites.enumerated().map { ($0.element.id, Wall.siteY($0.offset)) })
            for m in movements {
                let age = now.timeIntervalSince(m.born)
                guard age >= 0, let by = cardY[m.box] else { continue }
                let sy = siteY[m.site] ?? Wall.gate.y
                let pts = Wall.path(from: by, to: sy)
                let gf = Wall.gateShare(pts)
                switch m.kind {
                case .plain:
                    guard age < Wall.travel, siteY[m.site] != nil else { continue }
                    dot(ctx, Wall.point(on: pts, at: CGFloat(age / Wall.travel)), Ink.soft, 1)
                case .key(let name):
                    guard age < Wall.travel, siteY[m.site] != nil else { continue }
                    let p = CGFloat(age / Wall.travel)
                    let past = p >= gf
                    let at = Wall.point(on: pts, at: p)
                    dot(ctx, at, past ? Ink.green : Ink.amber, 1)
                    chip(ctx, at, past ? "real key added" : "\(name) · stand-in", past ? Ink.green : Ink.amber)
                case .stopped(let what):
                    let stopAt = Wall.travel * Double(gf)
                    guard age < stopAt + 1.2 else { continue }
                    let p = CGFloat(min(Double(gf), age / Wall.travel))
                    let at = Wall.point(on: Wall.path(from: by, to: Wall.gate.y), at: p)
                    let fade = age > stopAt + 0.7 ? max(0, 1 - (age - stopAt - 0.7) / 0.5) : 1
                    dot(ctx, at, age >= stopAt ? Ink.red : Ink.soft, fade)
                    chip(ctx, at, Wall.brief(what), Ink.red, opacity: fade, above: true)
                }
            }
        }
        .frame(width: 800, height: 400)
        .allowsHitTesting(false)
    }

    private func dot(_ ctx: GraphicsContext, _ p: CGPoint, _ color: Color, _ opacity: Double) {
        var c = ctx
        c.opacity = opacity
        c.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(color))
    }

    private func chip(_ ctx: GraphicsContext, _ p: CGPoint, _ text: String, _ color: Color, opacity: Double = 1, above: Bool = false) {
        var c = ctx
        c.opacity = opacity
        let label = c.resolve(Text(text).font(Face.mono(10.5)).foregroundColor(color))
        let size = label.measure(in: CGSize(width: 300, height: 30))
        let box = above
            ? CGRect(x: p.x - size.width / 2 - 6, y: p.y - 50, width: size.width + 12, height: 18)
            : CGRect(x: p.x + 8, y: p.y - 26, width: size.width + 12, height: 18)
        let shape = RoundedRectangle(cornerRadius: 9).path(in: box)
        c.fill(shape, with: .color(color.opacity(0.1)))
        c.fill(shape, with: .color(Color.black.opacity(0.6)))
        c.stroke(shape, with: .color(color.opacity(0.35)), lineWidth: 1)
        c.draw(label, at: CGPoint(x: box.midX, y: box.midY))
    }
}

struct CardView: View {
    let card: AgentCard
    let compact: Bool
    let selected: Bool
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(glyph).font(Face.mono(13)).foregroundStyle(glyphColor).frame(width: 10)
                Text(card.name).font(Face.sans(13, .semibold)).foregroundStyle(Ink.text)
                Text(card.place).font(Face.mono(11.5)).foregroundStyle(Ink.faint).lineLimit(1)
                Spacer(minLength: 4)
                Text(status).font(Face.sans(11.5)).foregroundStyle(statusColor).lineLimit(1)
            }
            if !compact {
                Text(card.lastLine).font(Face.mono(11.5)).foregroundStyle(Ink.soft).lineLimit(1).truncationMode(.tail)
                    .padding(.leading, 18).padding(.top, 7)
                Text(card.counts + (card.inBox ? "" : " · no box")).font(Face.sans(11.5)).foregroundStyle(Ink.faint).lineLimit(1)
                    .padding(.leading, 18).padding(.top, 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 0 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .leading : .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .contentShape(Rectangle())
    }

    private var recentStop: Bool {
        card.job.stops.last.map { now.timeIntervalSince($0.atDate) < 8 } ?? false
    }

    private var glyph: String {
        if recentStop { return "✕" }
        if card.job.isWorking && now.timeIntervalSince(card.job.lastAt) < 600 { return Spin.at(now, offset: card.name.count) }
        if card.job.ended != nil { return "✓" }
        return "○"
    }

    private var glyphColor: Color {
        if recentStop { return Ink.red }
        if card.job.isWorking { return Ink.amber }
        if card.job.ended != nil { return Ink.green }
        return Ink.dim
    }

    private var status: String {
        if recentStop { return "1 step stopped" }
        if card.job.waits != nil { return "waiting for you" }
        if card.job.isWorking && now.timeIntervalSince(card.job.lastAt) < 600 { return "working" }
        if card.job.ended != nil { return card.open ? "done" : "ended" }
        return "quiet"
    }

    private var statusColor: Color { recentStop ? Ink.red : Ink.dim }

    private var border: Color {
        if selected { return Ink.blue.opacity(0.55) }
        if recentStop { return Ink.red.opacity(0.45) }
        return Ink.border
    }
}
