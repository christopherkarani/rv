// rv for Mac: one window and the diamond in the menu bar.

import AppKit
import Observation
import SwiftUI

@Observable
@MainActor
final class AppModel {
    enum Place: String { case mac = "This Mac", team = "Team" }

    let feed = Feed()
    let sessions = Sessions()
    let browser = BoxBrowser()
    var place: Place = .mac
    var selected: String?
    var tab: Tab = .screen
    var statement: Statement?
    var teamRun: String?
    var showNew = false
    var personSession: AgentSession?
    /// For pictures: a moment that stays.
    var frozen: Date?

    var recent: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentFolders") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(6)), forKey: "recentFolders") }
    }

    var wall: WallModel { WallModel.of(feed.snapshot, now: frozen ?? Date()) }

    /// Cards for the boxes the app just started, until rv's log knows them.
    var cards: [AgentCard] {
        var cards = wall.cards
        _ = sessions.changes
        for session in sessions.all where session.running && !cards.contains(where: { session.matches($0.job) }) {
            let job = Job.placeholder(for: session)
            cards.insert(AgentCard(id: "session:\(session.id)", job: job, name: session.agent, place: job.place, inBox: true,
                                   open: true, lastLine: "starting its box…", counts: "0 sites · 0 keys · 0 stopped",
                                   sites: 0, keyUses: 0, stops: 0), at: 0)
        }
        return Array(cards.prefix(6))
    }

    func start(agent: String, folder: URL) {
        let session = sessions.start(agent: agent, folder: folder)
        recent = [folder.path] + recent.filter { $0 != folder.path }
        selected = "session:\(session.id)"
        tab = .screen
        place = .mac
    }

    func letHeldIn(_ held: Held) {
        personSession = sessions.person(["held"], in: URL(fileURLWithPath: held.project))
    }

    func session(for card: AgentCard?) -> AgentSession? {
        guard let card else { return nil }
        if card.id.hasPrefix("session:") {
            return sessions.all.first { "session:\($0.id)" == card.id }
        }
        return sessions.session(for: card.job)
    }
}

extension Job {
    static func placeholder(for session: AgentSession) -> Job {
        let now = ISO8601DateFormatter().string(from: Date())
        let place = session.folder.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        return Job(key: "session:\(session.id)", session: "", who: session.agent, place: place, project: session.folder.path,
                   in_box: true, open_box: nil, began: now, ended: nil, last: now, ask: "", says: "", answer: "",
                   doing: "starting its box", outcome: "", waits: nil, asks: "", broke: false, tests: nil, commits: 0,
                   pushes: 0, files: [], keys: [], key_uses: [], sites: [], steps: [])
    }
}

@main
struct RvMacApp: App {
    @State private var model = AppModel()

    init() {
        Face.register()
        if let render = Render.asked() {
            Render.run(render)
        }
    }

    var body: some Scene {
        Window("rv", id: "main") {
            ContentView(model: model)
                .onAppear { model.feed.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1320, height: 830)

        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            Label(model.feed.snapshot.boxes.isEmpty ? "rv" : "\(model.feed.snapshot.boxes.count)", systemImage: "diamond.fill")
                .labelStyle(.titleAndIcon)
        }
        .menuBarExtraStyle(.window)
    }
}

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        let cards = model.cards
        let pickedCard = cards.first { $0.id == model.selected } ?? cards.first
        ZStack(alignment: .topLeading) {
            Ink.window.ignoresSafeArea()
            VStack(spacing: 0) {
                TitleBar(model: model)
                HStack(spacing: 0) {
                    if model.place == .mac {
                        mac(cards: cards, picked: pickedCard)
                    } else {
                        team
                    }
                }
            }
            if let statement = model.statement {
                StatementPage(statement: statement, onExport: { PDF.save(statement) }, onClose: { model.statement = nil })
                    .shadow(color: .black.opacity(0.7), radius: 50, y: 30)
                    .offset(x: 770, y: 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 1320, height: 830)
        .animation(.easeOut(duration: 0.45), value: model.statement)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $model.showNew) { NewBoxSheet(model: model) }
        .sheet(item: $model.personSession) { session in
            VStack(alignment: .leading, spacing: 12) {
                Text("rv held").font(Face.sans(14, .semibold))
                TerminalPane(session: session).frame(width: 760, height: 440)
                HStack { Spacer(); Button("Done") { model.personSession = nil }.keyboardShortcut(.defaultAction) }
            }
            .padding(20)
        }
        .overlay(alignment: .center) { feedState }
    }

    @ViewBuilder private var feedState: some View {
        switch model.feed.state {
        case .noRv:
            Notice(head: "rv isn't installed", text: "Install rv, then open this app again.", command: "curl -fsSL https://rykanv.com/install | sh")
        case .failed(let why) where model.feed.snapshot.jobs.isEmpty:
            Notice(head: "rv didn't answer", text: why, command: "rv doctor")
        default:
            EmptyView()
        }
    }

    private func mac(cards: [AgentCard], picked: AgentCard?) -> some View {
        let wall = model.wall
        let shown = WallModel(cards: cards, sites: wall.sites, connections: wall.connections, keysAdded: wall.keysAdded, stops: wall.stops)
        return Group {
            VStack(alignment: .leading, spacing: 20) {
                WallView(model: shown, movements: model.feed.movements,
                         selected: Binding(get: { picked?.id }, set: { model.selected = $0; model.tab = .screen }),
                         title: cards.isEmpty ? "No agents today" : "Boxes on this Mac", frozen: model.frozen)
                HStack(spacing: 16) {
                    KeysPane(rows: Panels.keys(model.feed.snapshot, now: model.frozen ?? Date())).frame(width: 360)
                    StopsPane(rows: Panels.stops(model.feed.snapshot, now: model.frozen ?? Date()), onHeld: {
                        if let first = model.feed.snapshot.held.first { model.letHeldIn(first) }
                    }).frame(width: 376)
                }
                .frame(height: 334)
                .padding(.leading, 24)
            }
            .frame(width: 800, alignment: .topLeading)
            .overlay(alignment: .top) {
                if cards.isEmpty { EmptyWall(model: model).padding(.top, 60) }
            }
            Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1)
            InspectorView(model: model, card: picked, session: model.session(for: picked))
        }
    }

    private var team: some View {
        let runs = Example.runs
        let wall = Example.wall
        return Group {
            VStack(alignment: .leading, spacing: 20) {
                TimelineView(.periodic(from: .now, by: 0.6)) { t in
                    let at = model.frozen ?? t.date
                    WallView(model: wall, movements: Example.movements(at: at.addingTimeInterval(-0.7), seed: Int(at.timeIntervalSince1970 / 0.6)),
                             selected: .constant(nil), title: "6 people · 19 boxes", dataNote: Example.note, frozen: model.frozen)
                }
                HStack(spacing: 16) {
                    KeysPane(rows: Example.keys, note: "9 keys · seen by agents: 0").frame(width: 360)
                    StopsPane(rows: Example.stops, note: "today, across the team").frame(width: 376)
                }
                .frame(height: 334)
                .padding(.leading, 24)
            }
            .frame(width: 800, alignment: .topLeading)
            Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1)
            RunsPane(runs: runs, opened: Binding(get: { model.teamRun }, set: { id in
                model.teamRun = id
                if let run = runs.first(where: { $0.id == id }) { model.statement = Statement.of(run.job, held: []) }
            }))
            .frame(width: 520)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Ink.inspector)
        }
    }
}

struct TitleBar: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                Diamond().fill(.white).frame(width: 11, height: 11)
                Text(model.place == .team ? Example.company : "rv").font(Face.sans(13.5, .semibold))
                if model.place == .team {
                    Text("EXAMPLE DATA").font(Face.sans(11)).tracking(0.4).foregroundStyle(Ink.amber)
                        .padding(.horizontal, 8).frame(height: 20)
                        .overlay(Capsule().stroke(Ink.amber.opacity(0.5)))
                }
                Spacer()
                Button { model.showNew = true } label: {
                    Text("New box").font(Face.sans(12.5, .medium)).foregroundStyle(.black)
                        .padding(.horizontal, 12).frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Ink.text))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n")
            }
            .padding(.leading, 86).padding(.trailing, 16)
            HStack(spacing: 0) {
                ForEach([AppModel.Place.mac, .team], id: \.self) { place in
                    Button { withAnimation(.easeOut(duration: 0.25)) { model.place = place; model.statement = nil } } label: {
                        Text(place.rawValue).font(Face.sans(12.5)).foregroundStyle(model.place == place ? .white : Ink.dim)
                            .frame(width: 98, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6).fill(model.place == place ? Color(hex: 0x2A2A32) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0x16161B)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(hex: 0x26262C)))
        }
        .frame(height: 52)
        .background(Ink.titlebar.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1) }
    }
}

struct EmptyWall: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            Text("Start an agent in a box of its own").font(Face.sans(15, .semibold))
            Text("It works on a copy of your project, with stand-ins for your keys. Every connection it makes goes through rv, and shows up here.")
                .font(Face.sans(12.5)).foregroundStyle(Ink.dim).multilineTextAlignment(.center).frame(width: 380)
            Button("New box") { model.showNew = true }.buttonStyle(.borderedProminent).tint(Ink.text).foregroundStyle(.black)
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: 0x101015).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Ink.line))
    }
}

struct Notice: View {
    let head: String
    let text: String
    let command: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(head).font(Face.sans(15, .semibold))
            Text(text).font(Face.sans(12.5)).foregroundStyle(Ink.dim)
            Text(command).font(Face.mono(12.5)).textSelection(.enabled).padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Ink.terminal))
        }
        .padding(22).frame(width: 420, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: 0x101015)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Ink.line))
    }
}

struct NewBoxSheet: View {
    @Bindable var model: AppModel
    @State private var agent = "claude"
    @State private var folder: URL?
    static let agents = ["claude", "codex", "opencode", "pi", "agy"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New box").font(Face.sans(16, .semibold))
            Text("The agent gets its own small computer, a copy of the folder and stand-ins for your keys.")
                .font(Face.sans(12.5)).foregroundStyle(Ink.dim)
            Picker("Agent", selection: $agent) { ForEach(Self.agents, id: \.self) { Text($0) } }.pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 6) {
                Text("Folder").font(Face.sans(12)).foregroundStyle(Ink.dim)
                ForEach(model.recent, id: \.self) { path in
                    Button { folder = URL(fileURLWithPath: path) } label: {
                        HStack {
                            Text(path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")).font(Face.mono(12.5))
                            Spacer()
                            if folder?.path == path { Image(systemName: "checkmark") }
                        }
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 7).fill(folder?.path == path ? Color(hex: 0x1F1F26) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button("Choose a folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK { folder = panel.url }
                }
                if let folder, !model.recent.contains(folder.path) {
                    Text(folder.path).font(Face.mono(12)).foregroundStyle(Ink.soft)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { model.showNew = false }.keyboardShortcut(.cancelAction)
                Button("Start \(agent)") {
                    if let folder { model.start(agent: agent, folder: folder) }
                    model.showNew = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(folder == nil)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { folder = model.recent.first.map { URL(fileURLWithPath: $0) } }
    }
}

struct MenuBarContent: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Diamond().fill(.white).frame(width: 12, height: 12)
                Text("rv").font(Face.sans(14, .semibold))
                Spacer()
                Text(model.feed.snapshot.boxes.isEmpty ? "no boxes running" : Words.count(model.feed.snapshot.boxes.count, "box running", "boxes running"))
                    .font(Face.sans(12)).foregroundStyle(Ink.dim)
            }
            let cards = model.cards
            if !cards.isEmpty {
                Text("Today").font(Face.sans(12)).foregroundStyle(Ink.dim).padding(.top, 14).padding(.bottom, 6)
                ForEach(cards.prefix(5)) { card in
                    Button {
                        model.selected = card.id
                        model.place = .mac
                        show()
                    } label: {
                        HStack(spacing: 10) {
                            Circle().fill(card.job.isWorking ? Ink.amber : card.stops > 0 ? Ink.red : Ink.blue).frame(width: 8, height: 8)
                            Text(card.name).font(Face.sans(13, .semibold)).frame(width: 60, alignment: .leading)
                            Text(card.place).font(Face.mono(12)).foregroundStyle(Ink.dim)
                            Spacer()
                            Text(card.stops > 0 ? "\(card.stops) stopped" : card.job.isWorking ? "working" : "").font(Face.sans(11.5)).foregroundStyle(Ink.dim)
                        }
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 6)
                }
            }
            HStack(spacing: 8) {
                Button { show() } label: {
                    Text("Open rv").font(Face.sans(13, .medium)).frame(maxWidth: .infinity).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.2)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { show(); model.showNew = true } label: {
                    Text("New box").font(Face.sans(13, .semibold)).foregroundStyle(.black).frame(maxWidth: .infinity).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 9).fill(.white))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 10)
        }
        .padding(16)
        .frame(width: 340)
        .preferredColorScheme(.dark)
        .onAppear { model.feed.start() }
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension AgentSession: @unchecked Sendable {}
