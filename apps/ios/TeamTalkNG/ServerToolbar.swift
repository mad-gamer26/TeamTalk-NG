import SwiftUI

/// The actions a user can place on a server's bottom toolbar, in the order
/// they appear. Data only: the *effect* of each lives in `ServerView`
/// (`runToolbar`), and whether each one applies right now in `applies`.
///
/// Talk/Mute is deliberately NOT here — it is the always-present hero control
/// (`TalkBar`), so it can never be removed or buried. The toolbar is capped
/// (`AppModel.toolbarActionCap`); anything beyond the cap, anything the user
/// has not placed, and the deeper server/admin items all fall into the ever-
/// present More (•••) menu, so the bar can never grow into a scroller.
enum ToolbarAction: String, CaseIterable, Identifiable, Codable {
    case audio, messages, files, streamFile, audioNet, record, manage, broadcast, appSettings, status

    var id: String { rawValue }

    /// The old app's names, so it stays familiar.
    var title: String {
        switch self {
        case .audio: "Audio Controls"
        case .messages: "Messages"
        case .files: "Files"
        case .streamFile: "Audio File"
        case .audioNet: "AudioNet"
        case .record: "Record"
        case .manage: "Manage Server / My Information"
        case .broadcast: "Broadcast Message"
        case .appSettings: "App Settings"
        case .status: "Status"
        }
    }

    /// The old app's SF Symbols.
    var symbol: String {
        switch self {
        case .audio: "speaker.wave.2.fill"
        case .messages: "message"
        case .files: "folder"
        case .streamFile: "play.rectangle"
        case .audioNet: "dot.radiowaves.left.and.right"
        case .record: "record.circle"
        case .manage: "person.2.badge.gearshape"
        case .broadcast: "star.bubble"
        case .appSettings: "gearshape"
        case .status: "flag"
        }
    }

    /// Whether this action makes sense on `connection` right now (so the bar
    /// shows only what applies, as the old toolbar did). The order of
    /// `ToolbarAction.allCases` is the order offered in the customizer.
    @MainActor func applies(connection: ServerConnection, model: AppModel) -> Bool {
        let inChannel = (connection.snapshot?.myChannelId ?? 0) > 0
        let audio = connection.hasAudio
        switch self {
        case .appSettings: return true
        case .status, .manage: return connection.isConnected
        case .messages, .files: return inChannel
        case .audio: return audio
        case .audioNet: return audio
        case .record: return audio && inChannel
        case .streamFile: return audio && inChannel && connection.snapshot?.streaming == nil
        case .broadcast: return connection.rights.broadcast
        }
    }
}

/// The server's bottom toolbar: the user's chosen actions (capped), then the
/// More menu with the overflow, the actions they did not place, and the
/// deeper server/admin items. Talk/Mute is shown separately (`TalkBar`).
struct ServerToolbarRow: View {
    let chosen: [ToolbarAction]
    let cap: Int
    /// Whether each action applies right now.
    let applies: (ToolbarAction) -> Bool
    /// Each action's name and symbol as they are now ("Stop Recording", …).
    let title: (ToolbarAction) -> String
    let symbol: (ToolbarAction) -> String
    let run: (ToolbarAction) -> Void
    /// The deeper server/admin items (ServerView's `moreItems`).
    let moreItems: [MenuItem]

    var body: some View {
        let live = chosen.filter(applies)
        let visible = Array(live.prefix(cap))
        let inMore = Array(live.dropFirst(cap))
            + ToolbarAction.allCases.filter { !chosen.contains($0) && applies($0) }
        HStack(spacing: 4) {
            ForEach(visible) { a in
                Button { run(a) } label: {
                    Image(systemName: symbol(a)).frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(title(a))
            }
            Spacer(minLength: 0)
            MoreMenu(items: inMore.map { a in MenuItem(title(a)) { run(a) } } + moreItems)
                .equatable()
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.horizontal)
        .padding(.vertical, 2)
    }
}

/// Settings screen: choose and order the actions on the bottom toolbar. Fully
/// accessible — reorder with the "Move up"/"Move down" actions as well as by
/// dragging in Edit mode. Talk is always shown and isn't listed. Changes save
/// and sync at once.
struct ToolbarCustomizeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                ForEach(model.toolbarActions) { a in
                    Label(a.title, systemImage: a.symbol)
                        .accessibilityActions { rowActions(a) }
                }
                .onMove { model.toolbarActions.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { model.toolbarActions.remove(atOffsets: $0) }
            } header: {
                Text("On the toolbar")
            } footer: {
                Text("Talk is always shown. The first \(AppModel.toolbarActionCap) of these appear on the bar; any more move into the More menu, which also holds everything below.")
            }

            let available = ToolbarAction.allCases.filter { !model.toolbarActions.contains($0) }
            if !available.isEmpty {
                Section("In the More menu") {
                    ForEach(available) { a in
                        Button { model.toolbarActions.append(a) } label: {
                            Label(a.title, systemImage: a.symbol)
                        }
                        .accessibilityHint("Adds it to the toolbar")
                    }
                }
            }

            Section {
                Button("Reset to Defaults") { model.toolbarActions = AppModel.defaultToolbarActions }
            }
        }
        .navigationTitle("Bottom Toolbar")
        .toolbar { EditButton() }
    }

    @ViewBuilder private func rowActions(_ a: ToolbarAction) -> some View {
        if let i = model.toolbarActions.firstIndex(of: a) {
            if i > 0 {
                Button("Move up") { model.toolbarActions.move(fromOffsets: [i], toOffset: i - 1) }
            }
            if i < model.toolbarActions.count - 1 {
                Button("Move down") { model.toolbarActions.move(fromOffsets: [i], toOffset: i + 2) }
            }
            Button("Remove from toolbar") { model.toolbarActions.removeAll { $0 == a } }
        }
    }
}
