// The two panes under the map: the keys, and what rv stopped or held.

import SwiftUI

struct KeyRow: Identifiable, Equatable {
    let id: String
    let hosts: String
    let uses: Int
    let test: Bool
}

struct StopRow: Identifiable, Equatable {
    enum Kind: Equatable { case stopped, held }
    let id: String
    let kind: Kind
    let harm: String
    let what: String
    let who: String
    let at: Date?
}

enum Panels {
    static func keys(_ feed: FeedSnapshot, now: Date = Date()) -> [KeyRow] {
        let today = feed.jobs.filter { Calendar.current.isDate($0.lastAt, inSameDayAs: now) }
        var uses: [String: Int] = [:]
        today.forEach { $0.key_uses.forEach { uses[$0.key, default: 0] += $0.times } }
        return feed.keys.map { key in
            KeyRow(id: key.name, hosts: key.sites.joined(separator: ", "), uses: uses[key.name] ?? 0, test: key.test)
        }
        .sorted { $0.uses == $1.uses ? $0.id < $1.id : $0.uses > $1.uses }
    }

    static func stops(_ feed: FeedSnapshot, now: Date = Date()) -> [StopRow] {
        let today = feed.jobs.filter { Calendar.current.isDate($0.lastAt, inSameDayAs: now) }
        var rows: [StopRow] = today.flatMap { job in
            job.stops.map { step in
                let harm = step.stop?.harm.isEmpty == false ? step.stop!.harm : "stopped"
                return StopRow(id: step.id, kind: .stopped, harm: harm, what: step.what.split(separator: "\n").first.map(String.init) ?? step.what,
                               who: "\(Words.agent(job.who)) · \(job.place)" + (step.stop?.safer.isEmpty == false ? " · safer: \(step.stop!.safer)" : ""),
                               at: step.atDate)
            }
        }
        rows += feed.held.map { held in
            StopRow(id: held.id, kind: .held, harm: "held at the door", what: held.path,
                    who: "\(Words.agent(held.host ?? "a box")) · \(held.why)", at: held.at.map(Stamp.date))
        }
        return rows.sorted { ($0.at ?? .distantPast) > ($1.at ?? .distantPast) }
    }
}

struct KeysPane: View {
    let rows: [KeyRow]
    var note: String = "in your Keychain"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keys").font(Face.sans(12.5, .semibold))
                Spacer()
                Text(note).font(Face.sans(12)).foregroundStyle(Ink.dim)
            }
            HStack(spacing: 0) {
                Text("Real key added only for").frame(maxWidth: .infinity, alignment: .leading)
                Text("Uses").frame(width: 50, alignment: .trailing)
                Text("Agents saw it").frame(width: 96, alignment: .trailing)
            }
            .font(Face.sans(11)).foregroundStyle(Ink.faint)
            .padding(.top, 12).padding(.bottom, 6)
            Divider().overlay(Ink.line)
            if rows.isEmpty {
                Text("No keys yet. Add one with rv keys add, and agents get a stand-in.")
                    .font(Face.sans(12)).foregroundStyle(Ink.faint).padding(.top, 14)
            }
            ForEach(rows.prefix(5)) { row in
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.id).font(Face.mono(12)).foregroundStyle(Ink.text).lineLimit(1)
                        Text(row.hosts).font(Face.mono(11)).foregroundStyle(Ink.faint).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.uses.formatted()).font(Face.mono(12)).frame(width: 50, alignment: .trailing)
                    Text("never").font(Face.sans(12)).foregroundStyle(Ink.green).frame(width: 96, alignment: .trailing)
                }
                .frame(height: 44)
                .overlay(alignment: .bottom) { Rectangle().fill(Ink.lineSoft).frame(height: 1) }
            }
            Spacer(minLength: 0)
            Text("Real keys stay in your Keychain. Each box gets stand-ins with the same shape.")
                .font(Face.sans(11.5)).foregroundStyle(Ink.faint).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.pane))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
    }
}

struct StopsPane: View {
    let rows: [StopRow]
    var note: String = "today"
    var onHeld: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Stopped and held").font(Face.sans(12.5, .semibold))
                Spacer()
                Text(note).font(Face.sans(12)).foregroundStyle(Ink.dim)
            }
            if rows.isEmpty {
                Text("Nothing stopped or held yet today.").font(Face.sans(12.5)).foregroundStyle(Ink.faint).padding(.top, 18)
            }
            ForEach(rows.prefix(4)) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(row.kind == .stopped ? "✕" : "◐").font(Face.mono(12.5))
                            .foregroundStyle(row.kind == .stopped ? Ink.red : Ink.amber)
                        Text(row.harm).font(Face.sans(12.5)).foregroundStyle(Ink.text).lineLimit(1)
                        Spacer()
                        if let at = row.at { Text(Words.clock(at)).font(Face.mono(11)).foregroundStyle(Ink.faint) }
                    }
                    Text(row.what).font(Face.mono(11.5)).foregroundStyle(Color(hex: 0xC4C4CC)).lineLimit(1).padding(.leading, 18)
                    HStack {
                        Text(row.who).font(Face.sans(11)).foregroundStyle(Ink.faint).lineLimit(1)
                        if row.kind == .held, let onHeld {
                            Spacer()
                            Button("Read and decide", action: onHeld).buttonStyle(.plain)
                                .font(Face.sans(11.5, .medium)).foregroundStyle(Ink.amber)
                        }
                    }
                    .padding(.leading, 18)
                }
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) { Rectangle().fill(Ink.lineSoft).frame(height: 1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.pane))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
    }
}
