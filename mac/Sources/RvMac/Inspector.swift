// The right side: one agent, its screen, its browser, its files.

import SwiftUI

enum Tab: String, CaseIterable { case screen = "Screen", browser = "Browser", files = "Files" }

struct InspectorView: View {
    @Bindable var model: AppModel
    let card: AgentCard?
    let session: AgentSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            tabs.padding(.top, 14)
            switch model.tab {
            case .screen: screen.padding(.top, 14)
            case .browser: browser.padding(.top, 14)
            case .files: files.padding(.top, 14)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 20)
        .frame(width: 520, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Ink.inspector)
    }

    private var job: Job? { card?.job }

    private var header: some View {
        HStack(spacing: 8) {
            if let job {
                Text(job.isWorking ? "⠿" : job.ended != nil ? "✓" : "○").font(Face.mono(13))
                    .foregroundStyle(job.isWorking ? Ink.amber : job.ended != nil ? Ink.green : Ink.dim)
                Text(Words.agent(job.who)).font(Face.sans(14, .semibold))
                Text("\(job.place) · \(job.in_box ? "in its box" : "no box")").font(Face.mono(12)).foregroundStyle(Ink.faint).lineLimit(1)
                Spacer()
                Button { model.statement = Statement.of(job, held: model.feed.snapshot.held) } label: {
                    Text("Statement").font(Face.sans(12, .medium)).foregroundStyle(Ink.text)
                        .padding(.horizontal, 10).frame(height: 26)
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(hex: 0x3A3A44)))
                }
                .buttonStyle(.plain)
            } else if let session {
                Text(Spin.at(Date())).font(Face.mono(13)).foregroundStyle(Ink.blue)
                Text(session.agent).font(Face.sans(14, .semibold))
                Text(session.folder.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .font(Face.mono(12)).foregroundStyle(Ink.faint).lineLimit(1)
                Spacer()
                Text("starting its box").font(Face.sans(12)).foregroundStyle(Ink.dim)
            } else {
                Text("No agent picked").font(Face.sans(14, .semibold)).foregroundStyle(Ink.dim)
                Spacer()
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 6) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button { model.tab = tab } label: {
                    Text(tab.rawValue).font(Face.sans(12.5))
                        .foregroundStyle(model.tab == tab ? .white : Ink.dim)
                        .padding(.horizontal, 14).frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8).fill(model.tab == tab ? Color(hex: 0x1F1F26) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private var screen: some View {
        VStack(spacing: 18) {
            if let session {
                TerminalPane(session: session)
                    .frame(width: 480, height: card == nil ? 640 : 460)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Ink.terminal))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if let job {
                StepsView(job: job)
                    .frame(width: 480, height: 460)
            } else {
                Text("Pick a box on the map, or start one with New box.").font(Face.sans(13)).foregroundStyle(Ink.faint)
                    .frame(width: 480, height: 460)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Ink.terminal))
            }
            if let job {
                ContextCard(job: job, held: model.feed.snapshot.held) { model.letHeldIn($0) }
                    .frame(width: 480, height: 180)
            }
        }
    }

    @ViewBuilder private var browser: some View {
        let canWatch = job?.in_box == true && job?.open_box != nil
        Group {
            switch model.browser.state {
            case .open(let url) where canWatch && model.browser.project == job?.project:
                WebPane(url: url)
            default:
                VStack(spacing: 12) {
                    Text(browserWords(canWatch)).font(Face.sans(13)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                    if canWatch, model.browser.state != .opening {
                        Button("Open the box's browser") { job?.project.map(model.browser.open) }
                            .buttonStyle(.borderedProminent).tint(Ink.text).foregroundStyle(.black)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 480, height: 656)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.terminal))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x26262C)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear { if canWatch, let project = job?.project { model.browser.open(project: project) } }
    }

    private func browserWords(_ canWatch: Bool) -> String {
        guard canWatch else { return "Only an open box has a browser to watch." }
        switch model.browser.state {
        case .opening: return "Opening the box's browser…"
        case .failed(let why): return why
        default: return "Watch the box's browser here, and take over when you want."
        }
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let job, !job.files.isEmpty {
                ForEach(job.files.prefix(18), id: \.path) { file in
                    HStack {
                        Text(file.path).font(Face.mono(12)).foregroundStyle(Ink.soft).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("+\(file.added)").font(Face.mono(12)).foregroundStyle(Ink.green)
                        Text("−\(file.removed)").font(Face.mono(12)).foregroundStyle(Ink.red)
                    }
                    .frame(height: 30)
                    .overlay(alignment: .bottom) { Rectangle().fill(Ink.lineSoft).frame(height: 1) }
                }
            } else {
                Text("No file changed yet.").font(Face.sans(13)).foregroundStyle(Ink.faint)
            }
            Spacer()
        }
        .padding(16)
        .frame(width: 480, height: 656, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.terminal))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
    }
}

/// An agent's steps, as rv wrote them down, for one that runs in a terminal
/// elsewhere.
struct StepsView: View {
    let job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            ForEach(lines.suffix(20)) { line in
                switch line.kind {
                case .stop(let step): StopCard(step: step).padding(.vertical, 6)
                default:
                    Text(line.text).font(Face.mono(12.5)).foregroundStyle(line.color).lineLimit(1).truncationMode(.tail)
                        .frame(height: 20, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.terminal))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    struct Line: Identifiable {
        enum Kind { case ask, step, say, stop(Step) }
        let id: String
        let kind: Kind
        let text: String
        let color: Color
    }

    private var lines: [Line] {
        var out: [Line] = []
        if !job.ask.isEmpty { out.append(Line(id: "ask", kind: .ask, text: "› " + job.ask, color: Ink.dim)) }
        for step in job.steps {
            if step.stop != nil {
                out.append(Line(id: step.id, kind: .stop(step), text: "", color: Ink.red))
                continue
            }
            let mark = step.failed == true ? "  ✕ " : step.tests == true ? "  ✓ " : "    "
            out.append(Line(id: step.id, kind: .step, text: mark + Wall.short(step), color: step.failed == true ? Ink.red : Color(hex: 0xD4D4D8)))
        }
        if !job.says.isEmpty { out.append(Line(id: "says", kind: .say, text: "● " + job.says, color: .white)) }
        if job.isWorking { out.append(Line(id: "doing", kind: .say, text: "⠿ " + job.doing, color: Ink.amber)) }
        return out
    }
}

struct StopCard: View {
    let step: Step

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("✕ rv stopped this" + (harm.isEmpty ? "" : " · " + harm)).font(Face.sans(12.5, .semibold)).foregroundStyle(Ink.red)
            Text(step.what.split(separator: "\n").first.map(String.init) ?? step.what).font(Face.mono(12)).foregroundStyle(Ink.text).lineLimit(1)
            if let safer = step.stop?.safer, !safer.isEmpty {
                HStack(spacing: 8) {
                    Text("Safer").font(Face.sans(12.5)).foregroundStyle(Ink.dim)
                    Text(safer).font(Face.mono(12)).lineLimit(1)
                }
                .padding(.top, 4)
            }
            if let note = step.stop?.note, !note.isEmpty {
                Text(note).font(Face.sans(12.5)).foregroundStyle(Ink.dim).lineLimit(2)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Ink.red.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.red.opacity(0.4)))
    }

    private var harm: String { step.stop?.harm ?? "" }
}

/// What the person should know about this agent right now.
struct ContextCard: View {
    let job: Job
    let held: [Held]
    let letIn: (Held) -> Void

    var body: some View {
        let (head, rows, tone, heldOne) = content
        VStack(alignment: .leading, spacing: 8) {
            Text(head).font(Face.sans(13, .semibold)).foregroundStyle(tone == .key ? Ink.blue : tone == .held ? Ink.amber : Ink.text)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(row.0).font(Face.sans(12.5)).foregroundStyle(Ink.dim).frame(width: 118, alignment: .leading)
                    Text(row.1).font(row.2 ? Face.mono(12.5) : Face.sans(12.5)).foregroundStyle(row.3).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if let heldOne {
                HStack {
                    Spacer()
                    Button { letIn(heldOne) } label: {
                        Text("Read it, then decide").font(Face.sans(12.5, .semibold)).foregroundStyle(.black)
                            .padding(.horizontal, 12).frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Ink.text))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(tone == .key ? Color(hex: 0x0C1220) : tone == .held ? Color(hex: 0x141008) : Ink.pane))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tone == .key ? Color(hex: 0x2A3A5C) : tone == .held ? Color(hex: 0x4A3A14) : Ink.line))
    }

    enum Tone { case plain, key, held }

    private var content: (String, [(String, String, Bool, Color)], Tone, Held?) {
        if let one = held.first(where: { $0.project == job.project }) {
            return ("◐ Held at the door · \(one.path)", [
                ("From", "\(Words.agent(one.host ?? job.who))'s box in \(job.place)", false, Ink.soft),
                ("Why", one.why, false, Ink.soft),
                ("Until", "you read it and let it in, in rv held", false, Ink.soft),
            ], .held, one)
        }
        if let stop = job.stops.last {
            return ("Checked before it ran", [
                ("This one", stop.stop?.harm.isEmpty == false ? "would have: \(stop.stop!.harm)" : stop.what, false, Ink.soft),
                ("What it got", "the reason and a safer way, no prompt", false, Ink.soft),
                ("Then", "it carried on by itself", false, Ink.soft),
            ], .plain, nil)
        }
        if let use = job.key_uses.first {
            let times = job.key_uses.filter { $0.key == use.key }.reduce(0) { $0 + $1.times }
            return (use.key, [
                ("The agent holds", "a stand-in with the same shape", false, Ink.amber),
                ("rv adds the real key", "outside the box, only for \(use.to)", false, Ink.soft),
                ("Used", Words.count(times, "time", "times") + " in this run", false, Ink.soft),
                ("Seen by the agent", "never", false, Ink.green),
            ], .key, nil)
        }
        return (job.in_box ? "\(Words.agent(job.who))'s box" : "\(Words.agent(job.who)), without a box", job.in_box ? [
            ("Where", "a micro-VM on this Mac", false, Ink.soft),
            ("Holds", "a copy of \(job.place) and stand-ins for your keys", false, Ink.soft),
            ("Can't reach", "your home folder, SSH keys, local network", false, Ink.soft),
            ("Leaves through", "rv, every connection", false, Ink.soft),
        ] : [
            ("Where", "your own Mac, in \(job.place)", false, Ink.soft),
            ("Checked", "every command, by rv's hook, before it runs", false, Ink.soft),
            ("Safer", "rv \(Words.agent(job.who)) starts it in a box of its own", true, Ink.soft),
        ], .plain, nil)
    }
}
