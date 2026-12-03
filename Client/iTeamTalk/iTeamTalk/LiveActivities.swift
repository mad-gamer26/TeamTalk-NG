import ActivityKit
import Foundation
import Observation
import UIKit
import WidgetKit

/// How long a Live Activity stays after disconnecting.
enum LiveAfterDisconnect: Int, CaseIterable, Identifiable {
    case endAtOnce = 0, oneMinute = 1, fiveMinutes = 5, fifteenMinutes = 15, untilRemoved = -1
    var id: Self { self }
    var label: String {
        switch self {
        case .endAtOnce: "Remove it at once"
        case .oneMinute: "Show Disconnected for a minute"
        case .fiveMinutes: "Show Disconnected for 5 minutes"
        case .fifteenMinutes: "Show Disconnected for 15 minutes"
        case .untilRemoved: "Show Disconnected until I remove it"
        }
    }
}

/// Settings → Live Activities, and the activities themselves: one for each
/// server you're logged in to,
/// updated as things change, ended (or left saying Disconnected) when you
/// disconnect. Also keeps Control Center's switches up to date.
@MainActor @Observable
final class LiveActivities {
    static let shared = LiveActivities()

    var enabled: Bool { didSet { save(); refreshAll() } }
    /// Every server, or only those in `chosen`.
    var allServers: Bool { didSet { save(); refreshAll() } }
    var chosen: Set<String> { didSet { save(); refreshAll() } }
    var layout: LiveLayout { didSet { save(); refreshAll() } }
    var afterDisconnect: LiveAfterDisconnect { didSet { save() } }

    /// The servers showing one now (for Settings).
    private(set) var showing: [String] = []

    private let defaults = UserDefaults.standard
    private var loading = true

    private init() {
        enabled = defaults.object(forKey: "live.enabled") as? Bool ?? true
        allServers = defaults.object(forKey: "live.allServers") as? Bool ?? true
        chosen = Set(defaults.stringArray(forKey: "live.servers") ?? [])
        layout = (defaults.data(forKey: "live.layout")).flatMap { try? JSONDecoder().decode(LiveLayout.self, from: $0) } ?? LiveLayout()
        afterDisconnect = LiveAfterDisconnect(rawValue: defaults.object(forKey: "live.afterDisconnect") as? Int ?? 0) ?? .endAtOnce
        loading = false
    }

    private func save() {
        guard !loading else { return }
        defaults.set(enabled, forKey: "live.enabled")
        defaults.set(allServers, forKey: "live.allServers")
        defaults.set(Array(chosen), forKey: "live.servers")
        defaults.set(try? JSONEncoder().encode(layout), forKey: "live.layout")
        defaults.set(afterDisconnect.rawValue, forKey: "live.afterDisconnect")
    }

    /// At launch: Live Activities left from before (the app was closed or
    /// crashed while connected) show connections that are gone.
    func endLeftovers() {
        for a in Activity<ServerActivityAttributes>.activities { end(a.attributes.serverId, nil, .immediate) }
    }

    func reset() {
        enabled = true; allServers = true; chosen = []; layout = LiveLayout(); afterDisconnect = .endAtOnce
    }

    /// Live Activities allowed for this app (Settings → TeamTalk NG).
    var allowedBySystem: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func wanted(for serverId: String) -> Bool {
        enabled && (allServers || chosen.contains(serverId))
    }

    // MARK: Updates

    /// Changes come in bursts (someone talking, a refresh): sent at most
    /// every half second for each server.
    private var pending: Set<String> = []

    func changed(_ c: MainTabBarController) {
        let id = c.server.key
        guard pending.insert(id).inserted else { return }
        Task { @MainActor [weak c] in
            try? await Task.sleep(for: .milliseconds(500))
            pending.remove(id)
            if let c { apply(c) }
            updateControls()
        }
    }

    func refreshAll() {
        for c in ConnectedServerManager.shared.sessions { changed(c) }
        // Servers no longer wanted: their activity ends.
        for a in Activity<ServerActivityAttributes>.activities where !wanted(for: a.attributes.serverId) {
            end(a.attributes.serverId, nil, .immediate)
        }
        updateControls()
    }

    private func activity(_ id: String) -> Activity<ServerActivityAttributes>? {
        Activity<ServerActivityAttributes>.activities.first { $0.attributes.serverId == id && $0.activityState == .active }
    }

    private func apply(_ c: MainTabBarController) {
        let id = c.server.key
        let existing = activity(id)
        guard let tt = c.teamTalkInstance else { return }
        guard wanted(for: id) else {
            if existing != nil { end(id, nil, .immediate) }
            return
        }
        let content = ActivityContent(state: state(c, tt), staleDate: nil)
        if let existing {
            if existing.content.state != content.state {
                Task { @MainActor in
                    for a in Activity<ServerActivityAttributes>.activities where a.attributes.serverId == id && a.activityState == .active {
                        await a.update(content)
                    }
                }
            }
        } else if TT_GetFlags(tt) & CLIENT_AUTHORIZED.rawValue != 0, allowedBySystem {
            // Started only while logged in (iOS starts them from the app).
            _ = try? Activity.request(attributes: ServerActivityAttributes(serverId: id), content: content, pushType: nil)
            refreshShowing()
        }
    }

    /// Disconnected: it goes, or stays saying so.
    func disconnected(_ c: MainTabBarController) {
        let id = c.server.key
        defer { updateControls() }
        guard let last = activity(id)?.content.state else { return }
        var s = last
        s.connection = "Disconnected"
        s.talking = []
        s.microphoneOn = false
        let policy: ActivityUIDismissalPolicy
        switch afterDisconnect {
        case .endAtOnce: policy = .immediate
        case .untilRemoved: policy = .default
        default: policy = .after(.now.addingTimeInterval(TimeInterval(afterDisconnect.rawValue * 60)))
        }
        end(id, ActivityContent(state: s, staleDate: nil), policy)
    }

    /// Ends a server's activities (looked up in the task: they can't be sent to it).
    private func end(_ id: String, _ last: ActivityContent<ServerActivityAttributes.ContentState>?, _ policy: ActivityUIDismissalPolicy) {
        Task { @MainActor in
            for a in Activity<ServerActivityAttributes>.activities where a.attributes.serverId == id {
                await a.end(last, dismissalPolicy: policy)
            }
            self.refreshShowing()
        }
    }

    private func refreshShowing() {
        let names = Activity<ServerActivityAttributes>.activities.filter { $0.activityState == .active }.map(\.content.state.serverName)
        showing = names.sorted()
    }

    /// What a connection's activity shows now.
    func state(_ c: MainTabBarController, _ tt: TTClient) -> ServerActivityAttributes.ContentState {
        let mine = TT_GetMyChannelID(tt), me = TT_GetMyUserID(tt)
        let here = mine == 0 ? [] : PeopleActions.everyone(tt).filter { $0.nChannelID == mine }
        let myself = PeopleActions.user(me, tt)
        let mode = PeopleActions.mode(myself)
        let status = [mode == .STATUSMODE_AWAY ? "Away" : mode == .STATUSMODE_QUESTION ? "Question" : "Available", getUser(myself, strprop: STATUSMSG)]
        return .init(
            serverName: c.serverDisplayName,
            connection: TT_GetFlags(tt) & CLIENT_AUTHORIZED.rawValue != 0 ? "Connected" : "Reconnecting",
            channel: mine == 0 ? "" : mine == TT_GetRootChannelID(tt) ? "Root channel" : getChannel(ChannelActions.channel(mine, tt), strprop: NAME),
            peopleInChannel: here.count,
            talking: here.filter { $0.uUserState & USERSTATE_VOICE.rawValue != 0 && $0.nUserID != me }.map { getDisplayName($0) },
            microphoneOn: isTransmitting(tt, stream: STREAMTYPE_VOICE),
            voiceActivation: SoundActions.voiceActivated,
            mutedEveryone: PeopleActions.allMuted(tt),
            status: status.filter { !$0.isEmpty }.joined(separator: ", "),
            lastMessage: c.lastChannelMessage,
            lastPrivate: c.lastPrivateMessage,
            unreadPrivate: unreadmessages.count,
            layout: layout)
    }

    // MARK: Control Center

    private var controls = ControlState.Values()

    func updateControls() {
        var v = ControlState.Values()
        v.voiceActivation = SoundActions.voiceActivated
        if let c = ConnectedServerManager.shared.activeSession, let tt = c.teamTalkInstance, TT_GetFlags(tt) & CLIENT_AUTHORIZED.rawValue != 0 {
            v.connected = true
            v.serverName = c.serverDisplayName
            v.microphoneOn = isTransmitting(tt, stream: STREAMTYPE_VOICE)
            v.mutedEveryone = PeopleActions.allMuted(tt)
        }
        guard v != controls else { return }
        controls = v
        ControlState.write(v)
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
    }
}
