/*
 * What happens on a server, said aloud and written in Server Events: each
 * event on or off for both, with a message of your own if you like.
 */

import UIKit

struct AppEvent: Equatable {
    enum Place: String { case speech, messages, notifications }

    let id: String
    let title: String
    /// What it says unless changed; the app may word it better where it's used.
    let standard: String
    let variables: [String]
    /// Speech's setting, and one it follows until it's set.
    private var speechKey: String
    private var follows: String?
    var spokenByDefault: Bool
    /// The places it can appear in.
    var places: [Place]

    private init(_ id: String, _ title: String, _ standard: String, _ variables: [String], speechKey: String? = nil, follows: String? = nil,
                 spoken: Bool = true, places: [Place] = [.speech, .messages]) {
        self.id = id
        self.title = title
        self.standard = standard
        self.variables = variables
        self.speechKey = speechKey ?? "tts_\(id)_preference"
        self.follows = follows
        spokenByDefault = spoken
        // What others do, and the connection.
        self.places = places + (places.contains(.speech) && !["privatemessagesent", "channelmessagesent", "typing", "microphone"].contains(id) ? [.notifications] : [])
    }

    static func == (a: AppEvent, b: AppEvent) -> Bool { a.id == b.id }

    private static let who = ["{user}", "{username}"]

    static let loggedIn = AppEvent("loggedin", NSLocalizedString("User logged in", comment: "preferences"),
                                   NSLocalizedString("{user} has logged in", comment: "event"), who + ["{server}"], speechKey: PREF_TTSEVENT_USERLOGIN)
    static let loggedOut = AppEvent("loggedout", NSLocalizedString("User logged out", comment: "preferences"),
                                    NSLocalizedString("{user} has logged out", comment: "event"), who + ["{server}"], speechKey: PREF_TTSEVENT_USERLOGOUT)
    static let joinedMine = AppEvent("joinedmine", NSLocalizedString("User joins channel", comment: "preferences"),
                                     NSLocalizedString("{user} joined channel", comment: "event"), who + ["{channel}"], speechKey: PREF_TTSEVENT_JOINEDCHAN)
    static let joined = AppEvent("joined", NSLocalizedString("User joins another channel", comment: "preferences"),
                                 NSLocalizedString("{user} joined channel {channel}", comment: "event"), who + ["{channel}"], follows: PREF_TTSEVENT_JOINEDCHAN)
    static let leftMine = AppEvent("leftmine", NSLocalizedString("User leaves channel", comment: "preferences"),
                                   NSLocalizedString("{user} left channel", comment: "event"), who + ["{channel}"], speechKey: PREF_TTSEVENT_LEFTCHAN)
    static let left = AppEvent("left", NSLocalizedString("User leaves another channel", comment: "preferences"),
                               NSLocalizedString("{user} left channel {channel}", comment: "event"), who + ["{channel}"], follows: PREF_TTSEVENT_LEFTCHAN)
    static let connectionLost = AppEvent("conlost", NSLocalizedString("Connection lost", comment: "preferences"),
                                         NSLocalizedString("Connection lost", comment: "tts event"), ["{server}"], speechKey: PREF_TTSEVENT_CONLOST)
    static let privateMessage = AppEvent("privatemessage", NSLocalizedString("Private Text Message", comment: "preferences"),
                                         NSLocalizedString("Private text message from {user}. {message}", comment: "event"), who + ["{message}", "{server}"],
                                         speechKey: PREF_TTSEVENT_TEXTMSG, places: [.speech])
    static let channelMessage = AppEvent("channelmessage", NSLocalizedString("Channel Text Message", comment: "preferences"),
                                         NSLocalizedString("Channel message from {user}. {message}", comment: "event"), who + ["{message}", "{server}"],
                                         speechKey: PREF_TTSEVENT_CHANTEXTMSG, places: [.speech])
    static let broadcastMessage = AppEvent("broadcastmessage", NSLocalizedString("Broadcast Text Message", comment: "preferences"),
                                           NSLocalizedString("Broadcast message from {user}: {message}", comment: "event"), who + ["{message}", "{server}"],
                                           speechKey: PREF_TTSEVENT_BROADCASTMSG, places: [.speech])
    static let privateMessageSent = AppEvent("privatemessagesent", NSLocalizedString("Private Text Message Sent", comment: "sound pack"),
                                             NSLocalizedString("Private message sent: {message}", comment: "event"), ["{message}"], spoken: false, places: [.speech])
    static let channelMessageSent = AppEvent("channelmessagesent", NSLocalizedString("Channel Text Message Sent", comment: "sound pack"),
                                             NSLocalizedString("Channel message sent: {message}", comment: "event"), ["{message}"], spoken: false, places: [.speech])
    static let typing = AppEvent("typing", NSLocalizedString("User Is Typing", comment: "sound pack"),
                                 NSLocalizedString("{user} is typing", comment: "event"), who, spoken: false, places: [.speech])
    static let questionMode = AppEvent("questionmode", NSLocalizedString("User Enabled Question Mode", comment: "sound pack"),
                                       NSLocalizedString("{user} set question mode", comment: "event"), who, spoken: false)
    static let interceptionStart = AppEvent("interceptionstart", NSLocalizedString("Interception Started", comment: "preferences"),
                                            NSLocalizedString("{user} changed subscription intercept {type} to: {state}", comment: "event"), who + ["{type}", "{state}"],
                                            speechKey: PREF_TTSEVENT_INTERCEPTION_START, follows: PREF_TTSEVENT_INTERCEPTION)
    static let interceptionEnd = AppEvent("interceptionend", NSLocalizedString("Interception Ended", comment: "preferences"),
                                          NSLocalizedString("{user} changed subscription intercept {type} to: {state}", comment: "event"), who + ["{type}", "{state}"],
                                          speechKey: PREF_TTSEVENT_INTERCEPTION_END, follows: PREF_TTSEVENT_INTERCEPTION)
    static let transmission = AppEvent("transmission", NSLocalizedString("Transmission Allowed or Blocked", comment: "preferences"),
                                       NSLocalizedString("Transmission of {type} {state} for {user}", comment: "event"), ["{user}", "{type}", "{state}"], spoken: false)
    static let fileAdded = AppEvent("fileadded", NSLocalizedString("File Added", comment: "preferences"),
                                    NSLocalizedString("File {file} added by {user}.", comment: "event"), ["{file}", "{user}", "{size}"], follows: PREF_TTSEVENT_FILEUPDATE)
    static let fileRemoved = AppEvent("fileremoved", NSLocalizedString("File Removed", comment: "preferences"),
                                      NSLocalizedString("File {file} removed by {user}.", comment: "event"), ["{file}", "{user}"], follows: PREF_TTSEVENT_FILEUPDATE)
    static let microphone = AppEvent("microphone", NSLocalizedString("Muted or Unmuted", comment: "preferences"), "{state}", ["{state}"], spoken: false, places: [.speech])
    static let commandFailed = AppEvent("commandfailed", NSLocalizedString("Command Failed", comment: "preferences"),
                                        NSLocalizedString("Command failed: {message}", comment: "event"), ["{message}"], places: [.messages])
    static let configurationSaved = AppEvent("configsaved", NSLocalizedString("Server Configuration Saved", comment: "preferences"),
                                             NSLocalizedString("Server configuration saved", comment: "event"), ["{server}"], places: [.messages])

    /// One for each thing someone can stop receiving from me.
    static func subscription(_ bit: Subscriptions, _ name: String) -> AppEvent {
        AppEvent("subscription\(bit)", String(format: NSLocalizedString("Subscription Changes, %@", comment: "preferences"), name),
                 NSLocalizedString("{user} changed subscription {type} to: {state}", comment: "event"), who + ["{type}", "{state}"], follows: PREF_TTSEVENT_SUBSCRIPTIONS)
    }

    static var all: [AppEvent] {
        [loggedIn, loggedOut, joinedMine, joined, leftMine, left, connectionLost, privateMessage, privateMessageSent, channelMessage,
         channelMessageSent, broadcastMessage, typing, questionMode] + subscriptionAnnouncementItems().map { subscription($0.subscription, $0.name) }
            + [interceptionStart, interceptionEnd, transmission, fileAdded, fileRemoved, microphone, commandFailed, configurationSaved]
    }

    // MARK: On and off

    /// Nothing is spoken (a keyboard shortcut).
    static let silentKey = "tts_off_preference"

    func isOn(_ place: Place) -> Bool {
        let d = UserDefaults.standard
        if place != .speech { return d.object(forKey: "\(place)_\(id)_preference") == nil || d.bool(forKey: "\(place)_\(id)_preference") }
        for key in [speechKey, follows].compactMap({ $0 }) where d.object(forKey: key) != nil { return d.bool(forKey: key) }
        return spokenByDefault
    }

    func set(_ on: Bool, _ place: Place) {
        UserDefaults.standard.set(on, forKey: place == .speech ? speechKey : "\(place)_\(id)_preference")
    }

    // MARK: Messages

    private func templateKey(_ place: Place) -> String { "\(place.rawValue)_\(id)_template" }

    func ownMessage(_ place: Place) -> String? { UserDefaults.standard.string(forKey: templateKey(place)) }

    /// Empty: the app's message again.
    func setMessage(_ text: String, _ place: Place) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(text.isEmpty || text == standard ? nil : text, forKey: templateKey(place))
    }

    static func fill(_ template: String, _ values: [String: String]) -> String {
        // One pass: a name or message with {braces} in it stays as it is.
        var out = "", rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            rest = rest[open...]
            if let close = rest.firstIndex(of: "}"), let value = values[String(rest[rest.index(after: open)..<close])] {
                out += value
                rest = rest[rest.index(after: close)...]
            } else {
                out += "{"
                rest = rest[rest.index(after: open)...]
            }
        }
        return out + rest
    }

    /// Its message, or nil while it's off. `wording`: the app's own, for here.
    func text(_ place: Place, _ values: [String: String], wording: String? = nil) -> String? {
        guard places.contains(place), isOn(place) else { return nil }
        if let own = ownMessage(place) { return Self.fill(own, values) }
        return wording ?? Self.fill(standard, values)
    }

    func speak(_ values: [String: String], wording: String? = nil) {
        if places.contains(.notifications), isOn(.notifications) {
            BackgroundNotifications.post(self, ownMessage(.speech).map { Self.fill($0, values) } ?? wording ?? Self.fill(standard, values), values)
        }
        if !UserDefaults.standard.bool(forKey: Self.silentKey), let text = text(.speech, values, wording: wording) { newUtterance(text) }
    }

    /// Spoken, and written in the server's events.
    func happened(_ values: [String: String]) {
        speak(values)
        if let text = text(.messages, values) {
            ConnectedServerManager.shared.sessions.first { $0.teamTalkInstance == ttInst }?.logEvent(text)
        }
    }

    static func values(_ user: User, _ more: [String: String] = [:]) -> [String: String] {
        more.merging(["user": getDisplayName(user), "username": getUser(user, strprop: USERNAME), "userid": String(user.nUserID)]) { a, _ in a }
    }
}

/// How messages look in the chat, when you want that your own way.
enum ChatTemplate: String, CaseIterable {
    case channel, privateMessage, broadcast, event
    /// Written in Server Events when you join a channel or log in.
    case serverName, motd, joinedChannel, topic, quota

    static let enabledKey = "chat_templates_preference"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    var title: String {
        switch self {
        case .channel: return NSLocalizedString("Channel Text Message", comment: "preferences")
        case .privateMessage: return NSLocalizedString("Private Text Message", comment: "preferences")
        case .broadcast: return NSLocalizedString("Broadcast Text Message", comment: "preferences")
        case .event: return NSLocalizedString("Server Event", comment: "preferences")
        case .serverName: return NSLocalizedString("Server Name", comment: "preferences")
        case .motd: return NSLocalizedString("Message of the Day", comment: "server entry")
        case .joinedChannel: return NSLocalizedString("Joined Channel", comment: "preferences")
        case .topic: return NSLocalizedString("Channel Topic", comment: "preferences")
        case .quota: return NSLocalizedString("Disk Quota", comment: "server screens")
        }
    }

    /// TeamTalk for Windows and macOS has these.
    var standard: String {
        switch self {
        case .channel, .privateMessage: return "{date} <{user}>\n{content}"
        case .broadcast: return "{date} <{user}->BROADCAST>\n{content}"
        case .event: return "{date} * {content}"
        case .serverName: return "Server Name: {server}"
        case .motd: return "Message of the day: {MOTD}"
        case .joinedChannel: return "Joined channel: {channelpath}"
        case .topic: return "Topic: {channeltopic}"
        case .quota: return "Disk quota: {quota}"
        }
    }

    var variables: [String] {
        switch self {
        case .channel, .privateMessage, .broadcast: return ["{date}", "{user}", "{content}"]
        case .event: return ["{date}", "{content}"]
        case .serverName: return ["{server}"]
        case .motd: return ["{MOTD}"]
        default: return ["{channelpath}", "{channelname}", "{channeltopic}", "{quota}"]
        }
    }

    private var key: String { "chat_\(rawValue)_template" }

    var template: String {
        get { UserDefaults.standard.string(forKey: key) ?? standard }
        nonmutating set { UserDefaults.standard.set(newValue.isEmpty || newValue == standard ? nil : newValue, forKey: key) }
    }

    func text(_ values: [String: String]) -> String {
        AppEvent.fill(template, values).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// When a message was sent, as chosen in the settings; "" without times.
enum MessageTime {
    static let hiddenKey = "chat_hidetime_preference"
    static let formatKey = "chat_timeformat_preference"
    private static let formatter = DateFormatter()

    static func text(_ date: Date) -> String {
        let d = UserDefaults.standard
        guard !d.bool(forKey: hiddenKey) else { return "" }
        let format = d.string(forKey: formatKey) ?? ""
        formatter.locale = .current
        if format.isEmpty {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else {
            formatter.dateFormat = format
        }
        return formatter.string(from: date)
    }
}

// MARK: - Screens

/// The events, each a switch; its actions change the message.
class EventsViewController: UITableViewController {
    private let place: AppEvent.Place
    private var events: [AppEvent] { AppEvent.all.filter { $0.places.contains(place) } }

    init(place: AppEvent.Place) {
        self.place = place
        super.init(style: .insetGrouped)
        title = place == .notifications ? NSLocalizedString("Notifications", comment: "preferences") : NSLocalizedString("Server Events", comment: "text message")
    }

    required init?(coder: NSCoder) {
        place = .speech
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "", style: .plain, target: self, action: #selector(toggleAll))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    private func refresh() {
        navigationItem.rightBarButtonItem?.title = events.allSatisfy { $0.isOn(place) }
            ? NSLocalizedString("Disable All", comment: "preferences") : NSLocalizedString("Enable All", comment: "preferences")
        tableView.reloadData()
    }

    @objc private func toggleAll() {
        let on = !events.allSatisfy { $0.isOn(place) }
        events.forEach { $0.set(on, place) }
        refresh()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { events.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        place == .notifications ? NSLocalizedString("While TeamTalk NG is in the background. A notification says what would be spoken.", comment: "events")
            : NSLocalizedString("An event's actions change its message. Touch and hold for them, or use VoiceOver's actions.", comment: "events")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let event = events[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = event.title
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.text = event.ownMessage(place)
        cell.detailTextLabel?.numberOfLines = 0
        cell.accessoryType = event.isOn(place) ? .checkmark : .none
        cell.accessibilityTraits = event.isOn(place) ? [.button, .selected] : .button
        if place != .notifications { cell.accessibilityCustomActions = [UIAccessibilityCustomAction(name: NSLocalizedString("Change Message", comment: "events")) { [weak self] _ in
            self?.edit(event)
            return true
        }] }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let event = events[indexPath.row]
        event.set(!event.isOn(place), place)
        refresh()
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard place != .notifications else { return nil }
        let event = events[indexPath.row]
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [UIAction(title: NSLocalizedString("Change Message", comment: "events")) { [weak self] _ in self?.edit(event) }])
        })
    }

    private func edit(_ event: AppEvent) {
        let place = place
        let editor = EventScreens.editor(event.title, variables: event.variables, get: { event.ownMessage(place) ?? event.standard },
                                         set: { event.setMessage($0, place) })
        navigationController?.pushViewController(editor, animated: true)
    }
}

enum EventScreens {
    /// Changes a message made of words and {variables}.
    static func editor(_ title: String, variables: [String], get: @escaping () -> String, set: @escaping (String) -> Void) -> UIViewController {
        FormViewController(title: title) { vc in
            [FormSection(nil, footer: NSLocalizedString("Empty goes back to the first message.", comment: "events"), [
                .text(NSLocalizedString("Message", comment: "events"), get: { get().replacingOccurrences(of: "\n", with: "\\n") },
                      set: { set($0.replacingOccurrences(of: "\\n", with: "\n")) }),
            ]), FormSection(NSLocalizedString("Add to the Message", comment: "events"), variables.map { v in
                .button(v, action: { [weak vc] _ in
                    set(get() + " " + v)
                    vc?.refresh()
                    announce(String(format: NSLocalizedString("%@ added", comment: "events"), v))
                })
            })]
        }
    }

    /// How the chat looks.
    static func messages() -> UIViewController {
        FormViewController(title: NSLocalizedString("Messages", comment: "text message")) { _ in
            let d = UserDefaults.standard
            var time: [FormRow] = [.toggle(NSLocalizedString("Show Times", comment: "chat settings"), get: { !d.bool(forKey: MessageTime.hiddenKey) },
                                           set: { d.set(!$0, forKey: MessageTime.hiddenKey) })]
            if !d.bool(forKey: MessageTime.hiddenKey) {
                time.append(.text(NSLocalizedString("Time Format", comment: "chat settings"), get: { d.string(forKey: MessageTime.formatKey) ?? "" },
                                  set: { d.set($0, forKey: MessageTime.formatKey) }))
            }
            var templates: [FormRow] = [.toggle(NSLocalizedString("Use Message Templates", comment: "chat settings"), get: { ChatTemplate.enabled },
                                                set: { d.set($0, forKey: ChatTemplate.enabledKey) })]
            if ChatTemplate.enabled {
                templates += ChatTemplate.allCases.map { t in
                    .link(t.title, open: { editor(t.title, variables: t.variables, get: { t.template }, set: { t.template = $0 }) })
                }
            }
            return [
                FormSection(nil, footer: NSLocalizedString("A format such as HH:mm:ss. Empty: the iPhone's.", comment: "chat settings"), time),
                FormSection(nil, [.link(NSLocalizedString("Server Events", comment: "text message"), open: { EventsViewController(place: .messages) })]),
                FormSection(nil, footer: NSLocalizedString("Each message as its template says, as TeamTalk for Windows and macOS does.", comment: "chat settings"), templates),
                FormSection(nil, footer: NSLocalizedString("Saved in the Files app: On My iPhone, TeamTalk NG, Chat Logs.", comment: "chat settings"), [
                    .toggle(NSLocalizedString("Save Messages to Text Files", comment: "chat settings"), get: { ChatLog.enabled }, set: { d.set($0, forKey: ChatLog.enabledKey) }),
                ]),
            ]
        }
    }

    static func away() -> UIViewController {
        FormViewController(title: NSLocalizedString("Away", comment: "user detail")) { _ in
            let d = UserDefaults.standard
            var rows: [FormRow] = [.number(NSLocalizedString("Set Away After (Seconds)", comment: "away"), range: 0...86_400, get: { AwayStatus.seconds },
                                           set: { d.set($0, forKey: AwayStatus.secondsKey) })]
            rows.append(.text(NSLocalizedString("Status Message", comment: "preferences"), get: { d.string(forKey: AwayStatus.messageKey) ?? "" },
                              set: { d.set($0, forKey: AwayStatus.messageKey) }))
            rows.append(.toggle(NSLocalizedString("Turn Off Voice Activation While Away", comment: "away"), get: { d.bool(forKey: AwayStatus.stopsVoiceKey) },
                                set: { d.set($0, forKey: AwayStatus.stopsVoiceKey) }))
            return [FormSection(nil, footer: NSLocalizedString("When TeamTalk NG is in the background or the iPhone is locked that long, your status becomes Away until you come back. 0 turns it off.", comment: "away"), rows)]
        }
    }
}

// MARK: - Text files

/// The chat in text files: one for each channel and person.
enum ChatLog {
    static let enabledKey = "chat_log_preference"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func folder(server: String, in documents: URL = .documentsDirectory) -> URL {
        documents.appending(path: "Chat Logs").appending(path: ChannelRecorder.safe(server))
    }

    /// `name`: the channel's path, or the other person's username.
    static func add(_ text: String, from sender: String, server: String, channel: Bool, name: String, in documents: URL = .documentsDirectory) {
        let dir = folder(server: server, in: documents).appending(path: channel ? "Channel logs" : "User logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: ChannelRecorder.safe(name.isEmpty ? "unknown" : name) + (channel ? ".clog" : ".ulog"))
        let line = Data("\(stamp.string(from: Date())) <\(sender)>\n\(text)\n\n".utf8)
        if let h = try? FileHandle(forWritingTo: file) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
            try? h.close()
        } else {
            try? line.write(to: file)
        }
    }
}

// MARK: - Away

/// Away after a while in the background, as TeamTalk is after a while
/// without anyone at the keyboard.
final class AwayStatus {
    static let shared = AwayStatus()
    static let secondsKey = "away_seconds_preference"
    static let messageKey = "away_message_preference"
    static let stopsVoiceKey = "away_stops_voice_preference"

    static var seconds: Int { UserDefaults.standard.object(forKey: secondsKey) as? Int ?? 180 }

    private var timer: Timer?
    /// The messages to go back to.
    private var away = [TTClient: String]()
    private var muted = [MainTabBarController]()

    func start() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.left() }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.back() }
    }

    private func left() {
        timer?.invalidate()
        guard Self.seconds > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Double(Self.seconds), repeats: false) { [weak self] _ in
            for session in ConnectedServerManager.shared.sessions {
                self?.goAway(session.teamTalkInstance)
                if UserDefaults.standard.bool(forKey: Self.stopsVoiceKey), session.stopVoiceActivation() { self?.muted.append(session) }
            }
        }
    }

    private func back() {
        timer?.invalidate()
        Array(away.keys).forEach { comeBack($0) }
        muted.forEach { $0.startVoiceActivation() }
        muted = []
    }

    /// Only someone available goes away.
    @discardableResult
    func goAway(_ tt: TTClient?) -> INT32 {
        guard let tt, TT_GetFlags(tt) & CLIENT_AUTHORIZED.rawValue != 0 else { return 0 }
        let me = PeopleActions.user(TT_GetMyUserID(tt), tt)
        guard PeopleActions.mode(me) == .STATUSMODE_AVAILABLE else { return 0 }
        let before = getUser(me, strprop: STATUSMSG)
        away[tt] = before
        let message = UserDefaults.standard.string(forKey: Self.messageKey) ?? ""
        return PeopleActions.setMode(.STATUSMODE_AWAY, message: message.isEmpty ? before : message, tt)
    }

    @discardableResult
    func comeBack(_ tt: TTClient) -> INT32 {
        guard let message = away.removeValue(forKey: tt), ConnectedServerManager.shared.sessions.contains(where: { $0.teamTalkInstance == tt }) || isTesting,
              PeopleActions.mode(PeopleActions.user(TT_GetMyUserID(tt), tt)) == .STATUSMODE_AWAY else { return 0 }
        return PeopleActions.setMode(.STATUSMODE_AVAILABLE, message: message, tt)
    }

    /// Tests have connections without screens.
    var isTesting = false
}
