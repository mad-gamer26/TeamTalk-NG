/*
 * What the buttons for people do. The screens and the tests
 * (iTeamTalkTests) call the same functions; each returns the commands sent
 * to the server, whose answers arrive as events.
 */

import Foundation

typealias TTClient = UnsafeMutableRawPointer

enum PeopleActions {
    static func user(_ id: INT32, _ tt: TTClient? = ttInst) -> User {
        var u = User()
        TT_GetUser(tt, id, &u)
        return u
    }

    /// Everyone on the server, by name.
    static func everyone(_ tt: TTClient? = ttInst) -> [User] {
        var n: INT32 = 0
        TT_GetServerUsers(tt, nil, &n)
        guard n > 0 else { return [] }
        var users = [User](repeating: User(), count: Int(n))
        TT_GetServerUsers(tt, &users, &n)
        return users.prefix(Int(n)).sorted { getDisplayName($0).localizedStandardCompare(getDisplayName($1)) == .orderedAscending }
    }

    static func move(_ users: [INT32], to channel: INT32, _ tt: TTClient? = ttInst) -> [INT32] {
        users.map { TT_DoMoveUser(tt, $0, channel) }
    }

    // MARK: Kicking and banning

    /// From their channel, or from the server.
    static func kick(_ id: INT32, fromServer: Bool, _ tt: TTClient? = ttInst) -> INT32 {
        TT_DoKickUser(tt, id, fromServer ? 0 : user(id, tt).nChannelID)
    }

    enum BanBy: Int { case address, account }

    /// The ban comes first: the server has to know who they are.
    static func kickAndBan(_ id: INT32, by: BanBy, fromServer: Bool, _ tt: TTClient? = ttInst) -> [INT32] {
        let types = (by == .address ? BANTYPE_IPADDR.rawValue : BANTYPE_USERNAME.rawValue) | (fromServer ? 0 : BANTYPE_CHANNEL.rawValue)
        return [TT_DoBanUserEx(tt, id, types), kick(id, fromServer: fromServer, tt)]
    }

    // MARK: How I hear them

    /// An updated User arrives as an event.
    private static func changed(_ id: INT32, _ tt: TTClient?) {
        TT_PumpMessage(tt, CLIENTEVENT_USER_STATECHANGE, id)
    }

    static func mute(_ id: INT32, _ on: Bool, _ tt: TTClient? = ttInst) {
        TT_SetUserMute(tt, id, STREAMTYPE_VOICE, on ? TRUE : FALSE)
        TT_SetUserMute(tt, id, STREAMTYPE_MEDIAFILE_AUDIO, on ? TRUE : FALSE)
        changed(id, tt)
    }

    /// Which of my speakers don't play their voice or media files.
    static func muteSides(_ id: INT32, _ stream: StreamType, left: Bool, right: Bool, _ tt: TTClient? = ttInst) {
        TT_SetUserStereo(tt, id, stream, left ? FALSE : TRUE, right ? FALSE : TRUE)
        changed(id, tt)
    }

    static func mutedSides(_ u: User, _ stream: StreamType) -> (left: Bool, right: Bool) {
        let plays = stream == STREAMTYPE_VOICE ? u.stereoPlaybackVoice : u.stereoPlaybackMediaFile
        return (plays.0 == FALSE, plays.1 == FALSE)
    }

    /// Everyone, for me only.
    @discardableResult
    static func muteAll(_ on: Bool, _ tt: TTClient? = ttInst) -> Bool {
        TT_SetSoundOutputMute(tt, on ? TRUE : FALSE) != FALSE
    }

    static func allMuted(_ tt: TTClient? = ttInst) -> Bool {
        TT_GetFlags(tt) & CLIENT_SNDOUTPUT_MUTE.rawValue != 0
    }

    static func hearMyself(_ on: Bool, _ tt: TTClient? = ttInst) -> INT32 {
        let me = TT_GetMyUserID(tt)
        return on ? TT_DoSubscribe(tt, me, SUBSCRIBE_VOICE.rawValue) : TT_DoUnsubscribe(tt, me, SUBSCRIBE_VOICE.rawValue)
    }

    static func hearingMyself(_ tt: TTClient? = ttInst) -> Bool {
        user(TT_GetMyUserID(tt), tt).uLocalSubscriptions & SUBSCRIBE_VOICE.rawValue != 0
    }

    // MARK: Operators

    static func canMakeOperators(_ tt: TTClient? = ttInst) -> Bool {
        TT_GetMyUserType(tt) & USERTYPE_ADMIN.rawValue != 0 || TT_GetMyUserRights(tt) & USERRIGHT_OPERATOR_ENABLE.rawValue != 0
    }

    static func isOperator(_ id: INT32, _ tt: TTClient? = ttInst) -> Bool {
        let channel = user(id, tt).nChannelID
        return channel > 0 && TT_IsChannelOperator(tt, id, channel) != FALSE
    }

    /// `password`: the channel's operator password, for those who may not otherwise.
    static func setOperator(_ id: INT32, _ on: Bool, password: String = "", _ tt: TTClient? = ttInst) -> INT32 {
        TT_DoChannelOpEx(tt, id, user(id, tt).nChannelID, password, on ? TRUE : FALSE)
    }

    // MARK: Me

    /// Away, question mode or available; my gender and message stay.
    static func setMode(_ mode: StatusMode, message: String? = nil, _ tt: TTClient? = ttInst) -> INT32 {
        let me = user(TT_GetMyUserID(tt), tt)
        let flags = me.nStatusMode & ~INT32(StatusMode.STATUSMODE_MODE.rawValue)
        return TT_DoChangeStatus(tt, flags | INT32(mode.rawValue), message ?? getUser(me, strprop: STATUSMSG))
    }

    static func mode(_ u: User) -> StatusMode {
        StatusMode(rawValue: UInt(UINT32(bitPattern: u.nStatusMode)) & StatusMode.STATUSMODE_MODE.rawValue) ?? .STATUSMODE_AVAILABLE
    }

    /// Tells someone I'm writing to them, or stopped, as the desktop does.
    @discardableResult
    static func typing(_ on: Bool, to id: INT32, _ tt: TTClient? = ttInst) -> INT32 {
        var m = TextMessage()
        m.nMsgType = MSGTYPE_CUSTOM
        m.nToUserID = id
        toTTString("typing\r\n" + (on ? "1" : "0"), dst: &m.szMessage)
        return TT_DoTextMessage(tt, &m)
    }

    /// Whether the message says someone is typing; nil when it's about something else.
    static func isTyping(_ m: TextMessage) -> Bool? {
        guard m.nMsgType == MSGTYPE_CUSTOM else { return nil }
        let parts = fromTTString(m.szMessage).components(separatedBy: "\r\n")
        return parts.count > 1 && parts[0] == "typing" ? parts[1] == "1" : nil
    }

    // MARK: Relaying someone into my channel

    private(set) static var relays = [TTClient: (user: INT32, stream: StreamType)]()

    /// Their voice or media files go on to my channel as my voice; nil stops.
    @discardableResult
    static func relay(_ who: (user: INT32, stream: StreamType)?, _ tt: TTClient? = ttInst) -> Bool {
        guard let tt else { return false }
        if let old = relays.removeValue(forKey: tt) {
            TT_EnableAudioBlockEvent(tt, old.user, old.stream.rawValue, FALSE)
            TT_InsertAudioBlock(tt, nil)
        }
        guard let who else { return true }
        guard TT_EnableAudioBlockEvent(tt, who.user, who.stream.rawValue, TRUE) != FALSE else { return false }
        relays[tt] = who
        return true
    }

    /// Some of their sound arrived.
    static func relayBlock(from id: INT32, _ tt: TTClient? = ttInst) {
        guard let tt, let r = relays[tt], r.user == id,
              let block = TT_AcquireUserAudioBlock(tt, r.stream.rawValue, id) else { return }
        TT_InsertAudioBlock(tt, block)
        TT_ReleaseUserAudioBlock(tt, block)
    }
}
