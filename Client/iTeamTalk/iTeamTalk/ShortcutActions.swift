/*
 * What Siri, the Shortcuts app, Control Center and Live Activities do (the
 * intents in Shared call these, in the app). Each returns what's said back,
 * or throws a ShortcutProblem that's said instead.
 */

import AppIntents
import UIKit

@MainActor
enum ShortcutActions {
    // MARK: Which server

    /// The server named, or the open one, or the only one connected.
    private static func session(_ serverId: String?) throws -> (MainTabBarController, TTClient) {
        let live = connected
        func found(_ s: MainTabBarController) -> (MainTabBarController, TTClient) { (s, s.teamTalkInstance!) }
        if let serverId {
            if let s = live.first(where: { $0.server.key == serverId }) { return found(s) }
            let name = loadLocalServers().first { $0.key == serverId }?.name ?? NSLocalizedString("that server", comment: "siri")
            throw ShortcutProblem(String(format: NSLocalizedString("You're not connected to %@.", comment: "siri"), name))
        }
        if let active = ConnectedServerManager.shared.activeSession, live.contains(active) { return found(active) }
        if let only = live.first, live.count == 1 { return found(only) }
        throw ShortcutProblem(live.isEmpty ? NSLocalizedString("You're not connected to a server.", comment: "siri")
            : NSLocalizedString("You're connected to more than one server. Say which one.", comment: "siri"))
    }

    private static var connected: [MainTabBarController] {
        ConnectedServerManager.shared.sessions.filter { $0.teamTalkInstance.map { TT_GetFlags($0) & CLIENT_AUTHORIZED.rawValue != 0 } ?? false }
    }

    private static func sessions(_ serverId: String?) throws -> [MainTabBarController] {
        if serverId != nil { return [try session(serverId).0] }
        if connected.isEmpty { throw ShortcutProblem(NSLocalizedString("You're not connected to a server.", comment: "siri")) }
        return connected
    }

    // MARK: Connecting

    /// A server to connect to once the app is on screen.
    static var waiting: String?

    static func connect(_ serverId: String) {
        waiting = serverId
        if UIApplication.shared.applicationState == .active { connectWaiting() }
    }

    static func connectWaiting() {
        guard let id = waiting else { return }
        waiting = nil
        open(id)
    }

    /// Shows a server, connecting to it first if need be.
    @discardableResult
    static func open(_ serverId: String) -> MainTabBarController? {
        let connected = ConnectedServerManager.shared.sessions.first { $0.server.key == serverId }
        guard let name = connected?.server.name ?? loadLocalServers().first(where: { $0.key == serverId })?.name else { return nil }
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        if let connected, let nav = window?.rootViewController as? UINavigationController {
            ConnectedServerManager.shared.show(connected, in: nav)
            return connected
        }
        _ = (UIApplication.shared.delegate as? AppDelegate)?.connectToSavedServer(named: name, window: window)
        return nil
    }

    static func disconnect(_ serverId: String?) throws -> String {
        let s = try session(serverId).0
        s.disconnectAndDismissServerSheet()
        return String(format: NSLocalizedString("Disconnected from %@.", comment: "siri"), s.serverDisplayName)
    }

    static func disconnectAll() throws -> String {
        let live = try sessions(nil)
        live.forEach { $0.disconnectAndDismissServerSheet() }
        return live.count == 1 ? String(format: NSLocalizedString("Disconnected from %@.", comment: "siri"), live[0].serverDisplayName)
            : String(format: NSLocalizedString("Disconnected from %d servers.", comment: "siri"), live.count)
    }

    // MARK: Sound

    static func refreshSoundDevices(_ serverId: String?) throws -> String {
        _ = try sessions(serverId)
        // Every server shares them.
        ConnectedServerManager.shared.restoreSoundDevices()
        return NSLocalizedString("Sound devices refreshed.", comment: "siri")
    }

    static func muteEveryone(_ serverId: String?, _ action: SwitchAction) throws -> String {
        let (s, tt) = try session(serverId)
        let on = action.resolve(PeopleActions.allMuted(tt))
        _ = PeopleActions.muteAll(on, tt)
        LiveActivities.shared.changed(s)
        return String(format: on ? NSLocalizedString("Everyone muted for you on %@.", comment: "siri")
            : NSLocalizedString("Everyone unmuted for you on %@.", comment: "siri"), s.serverDisplayName)
    }

    static func talkMode(_ mode: TalkModeChoice) -> String {
        let voice = mode == .switchMode ? !SoundActions.voiceActivated : mode == .voiceActivation
        UserDefaults.standard.set(voice, forKey: PREF_VOICE_ACTIVATION)
        for s in ConnectedServerManager.shared.sessions {
            s.applyMicrophoneSettings()
            LiveActivities.shared.changed(s)
        }
        LiveActivities.shared.updateControls()
        return voice ? NSLocalizedString("Voice activation on.", comment: "siri") : NSLocalizedString("Push to talk on.", comment: "siri")
    }

    static func microphone(_ serverId: String?, _ action: SwitchAction) throws -> String {
        let (s, tt) = try session(serverId)
        let on = action.resolve(isTransmitting(tt, stream: STREAMTYPE_VOICE))
        guard s.setMicrophone(on) else { throw ShortcutProblem(NSLocalizedString("You do not have permission to transmit voice.", comment: "main-tab")) }
        LiveActivities.shared.changed(s)
        return String(format: on ? NSLocalizedString("Microphone on, on %@.", comment: "siri")
            : NSLocalizedString("Microphone muted on %@.", comment: "siri"), s.serverDisplayName)
    }

    // MARK: Status and messages

    static func setStatus(_ serverId: String?, _ status: StatusChoice, _ message: String?) throws -> String {
        let live = try sessions(serverId)
        let mode: StatusMode = status == .away ? .STATUSMODE_AWAY : status == .question ? .STATUSMODE_QUESTION : .STATUSMODE_AVAILABLE
        for s in live { PeopleActions.setMode(mode, message: message, s.teamTalkInstance) }
        return String(format: NSLocalizedString("Status set to %@.", comment: "siri"), status.label)
    }

    /// To my channel, or privately to someone (by nickname or username).
    static func sendMessage(_ serverId: String?, _ text: String, to person: String?) throws -> String {
        try send(text, to: person, try session(serverId).1)
    }

    static func send(_ text: String, to person: String?, _ tt: TTClient) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ShortcutProblem(NSLocalizedString("There's nothing to send.", comment: "siri")) }
        var m = TextMessage()
        m.nFromUserID = TT_GetMyUserID(tt)
        let said: String
        if let person = person?.trimmingCharacters(in: .whitespaces), !person.isEmpty {
            let people = PeopleActions.everyone(tt)
            func name(_ u: User) -> [String] { [getDisplayName(u), getUser(u, strprop: NICKNAME), getUser(u, strprop: USERNAME)] }
            guard let u = people.first(where: { name($0).contains { $0.localizedCaseInsensitiveCompare(person) == .orderedSame } })
                ?? people.first(where: { name($0).contains { $0.localizedCaseInsensitiveContains(person) } }) else {
                throw ShortcutProblem(String(format: NSLocalizedString("Nobody called %@ is on the server.", comment: "siri"), person))
            }
            m.nMsgType = MSGTYPE_USER
            m.nToUserID = u.nUserID
            said = String(format: NSLocalizedString("Sent to %@.", comment: "siri"), getDisplayName(u))
        } else {
            m.nMsgType = MSGTYPE_CHANNEL
            m.nChannelID = TT_GetMyChannelID(tt)
            guard m.nChannelID > 0 else { throw ShortcutProblem(NSLocalizedString("You're not in a channel.", comment: "siri")) }
            said = NSLocalizedString("Sent to the channel.", comment: "siri")
        }
        guard withTeamTalkInstance(tt, { sendTextMessage(msg: m, content: text) }) else {
            throw ShortcutProblem(NSLocalizedString("The message wasn't sent.", comment: "siri"))
        }
        return said
    }
}

/// Notifications of what others do while the app is in the background.
enum BackgroundNotifications {
    /// What tapping one opens.
    private static let openKey = "ttngOpen"

    static func post(_ event: AppEvent, _ text: String, _ values: [String: String]) {
        guard UIApplication.shared.applicationState == .background,
              let session = ConnectedServerManager.shared.sessions.first(where: { $0.teamTalkInstance == ttInst }),
              values["userid"] != String(TT_GetMyUserID(ttInst)) else { return }
        let c = UNMutableNotificationContent()
        c.title = session.serverDisplayName
        c.body = text
        c.threadIdentifier = "server-\(session.server.key)"
        c.userInfo = [openKey: ["server": session.server.key, "event": event.id, "user": values["userid"] ?? ""]]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// One was tapped: its server, conversation or chat. False: not one of these.
    @MainActor static func open(_ info: [AnyHashable: Any]) -> Bool {
        guard let o = info[openKey] as? [String: String], let server = o["server"] else { return false }
        guard let session = ShortcutActions.open(server) else { return true }
        // Once the server is on screen.
        DispatchQueue.main.async {
            switch o["event"] {
            case AppEvent.channelMessage.id: session.showChannelMessages()
            case AppEvent.privateMessage.id:
                guard let user = o["user"].flatMap(Int.init), let channels = session.viewControllers?.first as? ChannelListViewController else { return }
                _ = channels.messageUser(MyCustomAction(name: "", target: channels, selector: #selector(ChannelListViewController.messageUser(_:)), tag: user))
            default: break
            }
        }
        return true
    }

    /// Asked once, at the first login.
    static func askPermission() {
        guard AppEvent.all.contains(where: { $0.places.contains(.notifications) && $0.isOn(.notifications) }) else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
}
