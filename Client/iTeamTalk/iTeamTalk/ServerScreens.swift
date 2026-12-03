/*
 * Screens about the connected server: transmit control, a channel's
 * details and settings, who is online, moving people, statistics.
 */

import UIKit

/// A settings screen that says what the server refused.
final class ServerForm: FormViewController, TeamTalkEvent {
    private var commands = Set<INT32>()
    var onEvent: ((TTMessage) -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        addToTTMessages(self)
    }

    func run(_ command: INT32?) {
        if let command, command > 0 {
            commands.insert(command)
        } else {
            showMessage(NSLocalizedString("That can't be done now.", comment: "server screens"))
            refresh()
        }
    }

    func handleTTMessage(_ m: TTMessage) {
        if m.nClientEvent == CLIENTEVENT_CMD_ERROR, commands.remove(m.nSource) != nil {
            showMessage(getClientErrorMsg(m.clienterrormsg, strprop: ERRMESSAGE))
            refresh()
        }
        onEvent?(m)
    }
}

enum ServerScreens {
    private static func yes(_ on: Bool) -> String {
        on ? NSLocalizedString("Yes", comment: "yes") : NSLocalizedString("No", comment: "no")
    }

    private static func bytes(_ n: INT64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .binary) }

    static func channelName(_ c: Channel) -> String {
        c.nParentID == 0 ? NSLocalizedString("root", comment: "server screens") : getChannel(c, strprop: NAME)
    }

    // MARK: People

    static func transmitControl(user: INT32) -> UIViewController {
        let form = ServerForm(title: NSLocalizedString("Transmit Control", comment: "server screens")) { vc in
            let id = PeopleActions.user(user).nChannelID
            let channel = ChannelActions.channel(id)
            func rows(_ format: String, _ who: INT32) -> [FormRow] {
                ChannelActions.streams.map { stream, name in
                    .toggle(String(format: format, name), get: { ChannelActions.allowed(who, stream, in: channel) },
                            set: { (vc as? ServerForm)?.run(ChannelActions.allow(who, stream, $0, in: id)) })
                }
            }
            var sections = [FormSection(getDisplayName(PeopleActions.user(user)), rows(NSLocalizedString("Allow %@", comment: "transmit control"), user))]
            if ChannelActions.isType(channel, CHANNEL_CLASSROOM) {
                sections.append(FormSection(NSLocalizedString("Everyone", comment: "transmit control"),
                                            rows(NSLocalizedString("Allow All %@", comment: "transmit control"), ChannelActions.everyone)))
            }
            return sections
        }
        return form
    }

    static func onlineUsers() -> UIViewController {
        let form = ServerForm(title: NSLocalizedString("Online Users", comment: "server screens")) { _ in
            [FormSection(nil, PeopleActions.everyone().map { u in
                let channel = u.nChannelID > 0 ? ChannelActions.path(u.nChannelID) : NSLocalizedString("No channel", comment: "user detail")
                let detail = [getUser(u, strprop: USERNAME), channel, getUser(u, strprop: IPADDR), getUser(u, strprop: CLIENTNAME)]
                return .link(getDisplayName(u), detail: detail.filter { !$0.isEmpty }.joined(separator: ", "), open: {
                    let vc = UIStoryboard(name: "Main", bundle: nil).instantiateViewController(withIdentifier: "UserDetail") as! UserDetailViewController
                    vc.userid = u.nUserID
                    return vc
                })
            })]
        }
        form.onEvent = { [weak form] m in
            if m.nClientEvent == CLIENTEVENT_CMD_USER_LOGGEDIN || m.nClientEvent == CLIENTEVENT_CMD_USER_LOGGEDOUT { form?.refresh() }
        }
        return form
    }

    /// Pick people, then the channel they all go to.
    static func moveUsers(marked: [INT32]) -> UIViewController {
        var picked = Set(marked)
        return ServerForm(title: NSLocalizedString("Move Users", comment: "server screens")) { vc in
            [FormSection(nil, PeopleActions.everyone().map { u in
                let name = getDisplayName(u) + (u.nChannelID > 0 ? ", " + channelName(ChannelActions.channel(u.nChannelID)) : "")
                return .toggle(name, get: { picked.contains(u.nUserID) },
                               set: { if $0 { picked.insert(u.nUserID) } else { picked.remove(u.nUserID) } })
            }), FormSection(nil, [.button(NSLocalizedString("Choose Channel", comment: "server screens"), action: { [weak vc] _ in
                guard let vc, !picked.isEmpty else { return }
                vc.navigationController?.pushViewController(moveTo(Array(picked), back: vc), animated: true)
            })])]
        }
    }

    private static func moveTo(_ users: [INT32], back: UIViewController) -> UIViewController {
        ServerForm(title: NSLocalizedString("Move To", comment: "server screens")) { vc in
            [FormSection(nil, channels().map { c in
                .button(ChannelActions.path(c.nChannelID), action: { [weak vc, weak back] _ in
                    PeopleActions.move(users, to: c.nChannelID).forEach { (vc as? ServerForm)?.run($0) }
                    announce(String(format: NSLocalizedString("Moved to %@", comment: "server screens"), channelName(c)))
                    if let back, let nav = vc?.navigationController, let i = nav.viewControllers.firstIndex(of: back), i > 0 {
                        nav.popToViewController(nav.viewControllers[i - 1], animated: true)
                    }
                })
            })]
        }
    }

    /// Every channel, by its path.
    static func channels() -> [Channel] {
        var n: INT32 = 0
        TT_GetServerChannels(ttInst, nil, &n)
        guard n > 0 else { return [] }
        var all = [Channel](repeating: Channel(), count: Int(n))
        TT_GetServerChannels(ttInst, &all, &n)
        return all.prefix(Int(n)).sorted { ChannelActions.path($0.nChannelID).localizedStandardCompare(ChannelActions.path($1.nChannelID)) == .orderedAscending }
    }

    // MARK: Channels

    static func channelInfo(_ id: INT32, password: String) -> UIViewController {
        FormViewController(title: NSLocalizedString("Channel Info", comment: "server screens")) { _ in
            let c = ChannelActions.channel(id)
            let people = PeopleActions.everyone().filter { $0.nChannelID == id }
            let none = NSLocalizedString("None", comment: "server screens")
            func names(_ u: [User]) -> String { u.isEmpty ? none : u.map { getDisplayName($0) }.joined(separator: ", ") }
            func seconds(_ ms: INT32) -> String { ms > 0 ? String(format: NSLocalizedString("%d seconds", comment: "server screens"), ms / 1000) : none }
            var files: INT32 = 0
            TT_GetChannelFiles(ttInst, id, nil, &files)
            let topic = getChannel(c, strprop: TOPIC)
            var about: [FormRow] = [
                .info(NSLocalizedString("Name", comment: "create channel"), channelName(c)),
                .info(NSLocalizedString("Path", comment: "server screens"), ChannelActions.path(id)),
                .info(NSLocalizedString("Topic", comment: "create channel"), topic.isEmpty ? none : topic),
                .info(NSLocalizedString("Password", comment: "create channel"), c.bPassword == FALSE ? none : password.isEmpty ? yes(true) : password),
                .info(NSLocalizedString("Users", comment: "server screens"), names(people)),
                .info(NSLocalizedString("Channel Operators", comment: "server screens"), names(people.filter { PeopleActions.isOperator($0.nUserID) })),
                .info(NSLocalizedString("Maximum Users", comment: "admin tools"), "\(c.nMaxUsers)"),
                .info(NSLocalizedString("Files", comment: "main-tab"), "\(files)"),
                .info(NSLocalizedString("Disk Quota", comment: "server screens"), bytes(c.nDiskQuota)),
                .info(NSLocalizedString("Transmit Time Limit, Voice", comment: "server screens"), seconds(c.nTimeOutTimerVoiceMSec)),
                .info(NSLocalizedString("Transmit Time Limit, Media Files", comment: "server screens"), seconds(c.nTimeOutTimerMediaFileMSec)),
                .info(NSLocalizedString("Fixed Volume", comment: "server screens"),
                      c.audiocfg.bEnableAGC == FALSE ? none : "\(c.audiocfg.nGainLevel * 100 / CHANNEL_AUDIOCONFIG_MAX)%"),
            ]
            let op = getChannel(c, strprop: OPPASSWORD)
            if !op.isEmpty { about.append(.info(NSLocalizedString("Operator Password", comment: "server screens"), op)) }
            return [FormSection(nil, about), FormSection(NSLocalizedString("Channel Type", comment: "server screens"), types.map {
                .info($0.1, yes(ChannelActions.isType(c, $0.0)))
            })]
        }
    }

    static let types: [(ChannelType, String)] = [
        (CHANNEL_PERMANENT, NSLocalizedString("Permanent Channel", comment: "create channel")),
        (CHANNEL_SOLO_TRANSMIT, NSLocalizedString("No Interruptions", comment: "create channel")),
        (CHANNEL_CLASSROOM, NSLocalizedString("Classroom", comment: "create channel")),
        (CHANNEL_OPERATOR_RECVONLY, NSLocalizedString("Only Operators See and Hear Others", comment: "create channel")),
        (CHANNEL_NO_VOICEACTIVATION, NSLocalizedString("No Voice Activation", comment: "create channel")),
        (CHANNEL_NO_RECORDING, NSLocalizedString("No Audio Recording", comment: "create channel")),
        (CHANNEL_HIDDEN, NSLocalizedString("Hidden Channel", comment: "hidden channel")),
    ]

    /// The settings of a channel that its first screen doesn't have.
    static func channelSettings(_ editor: ChannelDetailViewController) -> UIViewController {
        FormViewController(title: NSLocalizedString("More Settings", comment: "create channel")) { _ in
            func type(_ i: Int) -> FormRow {
                let t = types[i]
                return .toggle(t.1, get: { ChannelActions.isType(editor.channel, t.0) }, set: {
                    if $0 { editor.channel.uChannelType |= t.0.rawValue } else { editor.channel.uChannelType &= ~t.0.rawValue }
                })
            }
            func limit(_ label: String, _ key: WritableKeyPath<Channel, INT32>) -> FormRow {
                .number(label, range: 0...86_400, get: { Int(editor.channel[keyPath: key]) / 1000 }, set: { editor.channel[keyPath: key] = INT32($0 * 1000) })
            }
            var rows: [FormRow] = [
                .text(NSLocalizedString("Operator Password", comment: "server screens"), get: { getChannel(editor.channel, strprop: OPPASSWORD) },
                      set: { toTTString($0, dst: &editor.channel.szOpPassword) }),
            ]
            if ChannelActions.canModify() {
                rows += [
                    .number(NSLocalizedString("Maximum Users", comment: "admin tools"), range: 1...INT32_MAX_USERS,
                            get: { editor.channel.nMaxUsers > 0 ? Int(editor.channel.nMaxUsers) : Int(ChannelActions.channel(editor.channel.nParentID).nMaxUsers) },
                            set: { editor.channel.nMaxUsers = INT32($0) }),
                    .number(NSLocalizedString("Disk Quota, MB", comment: "server screens"), range: 0...10_000_000,
                            get: { Int(editor.channel.nDiskQuota / 1_048_576) }, set: { editor.channel.nDiskQuota = INT64($0) * 1_048_576 }),
                ]
            }
            rows += [
                limit(NSLocalizedString("Voice Time Limit in Seconds, 0 for None", comment: "server screens"), \.nTimeOutTimerVoiceMSec),
                limit(NSLocalizedString("Media File Time Limit in Seconds, 0 for None", comment: "server screens"), \.nTimeOutTimerMediaFileMSec),
                type(2), type(3),
                .toggle(NSLocalizedString("Fixed Volume for Everyone", comment: "server screens"), get: { editor.channel.audiocfg.bEnableAGC != FALSE }, set: {
                    editor.channel.audiocfg.bEnableAGC = $0 ? TRUE : FALSE
                    if $0 && editor.channel.audiocfg.nGainLevel == 0 { editor.channel.audiocfg.nGainLevel = DEFAULT_CHANNEL_AUDIOCONFIG_LEVEL }
                }),
            ]
            if editor.channel.audiocfg.bEnableAGC != FALSE {
                rows.append(.slider(NSLocalizedString("Volume", comment: "server screens"), range: 0...1,
                                    get: { Float(editor.channel.audiocfg.nGainLevel) / Float(CHANNEL_AUDIOCONFIG_MAX) },
                                    set: { editor.channel.audiocfg.nGainLevel = INT32($0 * Float(CHANNEL_AUDIOCONFIG_MAX)) }, value: FormRow.percent))
            }
            if editor.channel.nChannelID == 0 && ChannelActions.canModify() {
                rows.append(.toggle(NSLocalizedString("Join Channel Once It's Created", comment: "server screens"), get: { editor.joins }, set: { editor.joins = $0 }))
            }
            return [FormSection(nil, rows)]
        }
    }

    private static let INT32_MAX_USERS = 1_000_000

    // MARK: Statistics

    static func connectionStatistics() -> UIViewController {
        FormViewController(title: NSLocalizedString("Connection Statistics", comment: "server screens")) { vc in
            let s = ServerActions.connection()
            func both(_ sent: INT64, _ received: INT64) -> String {
                String(format: NSLocalizedString("%@ sent, %@ received", comment: "server screens"), bytes(sent), bytes(received))
            }
            func ping(_ ms: INT32) -> String { ms < 0 ? NSLocalizedString("Unknown", comment: "server screens") : "\(ms) ms" }
            return [FormSection(nil, [
                .info(NSLocalizedString("Ping", comment: "server screens"), ping(s.nUdpPingTimeMs)),
                .info(NSLocalizedString("TCP Ping", comment: "server screens"), ping(s.nTcpPingTimeMs)),
                .info(NSLocalizedString("Everything", comment: "server screens"), both(s.nUdpBytesSent, s.nUdpBytesRecv)),
                .info(NSLocalizedString("Voice", comment: "user detail"), both(s.nVoiceBytesSent, s.nVoiceBytesRecv)),
                .info(NSLocalizedString("Media Files", comment: "server screens"), both(s.nMediaFileAudioBytesSent + s.nMediaFileVideoBytesSent, s.nMediaFileAudioBytesRecv + s.nMediaFileVideoBytesRecv)),
                .info(NSLocalizedString("Video", comment: "server screens"), both(s.nVideoCaptureBytesSent, s.nVideoCaptureBytesRecv)),
                .info(NSLocalizedString("Desktop", comment: "user detail"), both(s.nDesktopBytesSent, s.nDesktopBytesRecv)),
                .button(NSLocalizedString("Refresh", comment: "admin tools"), action: { [weak vc] _ in vc?.refresh() }),
            ])]
        }
    }

    static func serverStatistics() -> UIViewController {
        var stats: ServerStatistics?
        let form = ServerForm(title: NSLocalizedString("Server Statistics", comment: "server screens")) { vc in
            var rows = [FormRow]()
            if let s = stats {
                func both(_ sent: INT64, _ received: INT64) -> String {
                    String(format: NSLocalizedString("%@ sent, %@ received", comment: "server screens"), bytes(sent), bytes(received))
                }
                rows = [
                    .info(NSLocalizedString("Uptime", comment: "server screens"),
                          Duration.milliseconds(s.nUptimeMSec).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide))),
                    .info(NSLocalizedString("Users Served", comment: "server screens"), "\(s.nUsersServed)"),
                    .info(NSLocalizedString("Users Peak", comment: "server screens"), "\(s.nUsersPeak)"),
                    .info(NSLocalizedString("Everything", comment: "server screens"), both(s.nTotalBytesTX, s.nTotalBytesRX)),
                    .info(NSLocalizedString("Voice", comment: "user detail"), both(s.nVoiceBytesTX, s.nVoiceBytesRX)),
                    .info(NSLocalizedString("Video", comment: "server screens"), both(s.nVideoCaptureBytesTX, s.nVideoCaptureBytesRX)),
                    .info(NSLocalizedString("Media Files", comment: "server screens"), both(s.nMediaFileBytesTX, s.nMediaFileBytesRX)),
                    .info(NSLocalizedString("Desktop", comment: "user detail"), both(s.nDesktopBytesTX, s.nDesktopBytesRX)),
                    .info(NSLocalizedString("Files", comment: "main-tab"), both(s.nFilesTx, s.nFilesRx)),
                ]
            }
            return [FormSection(nil, rows + [.button(NSLocalizedString("Refresh", comment: "admin tools"), action: { [weak vc] _ in
                (vc as? ServerForm)?.run(ServerActions.askStatistics())
            })])]
        }
        form.onEvent = { [weak form] m in
            if m.nClientEvent == CLIENTEVENT_CMD_SERVERSTATISTICS {
                stats = m.serverstatistics
                form?.refresh()
            }
        }
        form.loadViewIfNeeded()
        form.run(ServerActions.askStatistics())
        return form
    }
}
