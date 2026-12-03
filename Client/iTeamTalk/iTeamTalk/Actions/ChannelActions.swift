/*
 * What the buttons for channels do (see PeopleActions).
 */

import Foundation

enum ChannelActions {
    static func channel(_ id: INT32, _ tt: TTClient? = ttInst) -> Channel {
        var c = Channel()
        TT_GetChannel(tt, id, &c)
        return c
    }

    static func path(_ id: INT32, _ tt: TTClient? = ttInst) -> String {
        var p = StringWrap()
        guard TT_GetChannelPath(tt, id, fromStringWrap(&p)) != FALSE else { return "" }
        return fromTTString(p.buf)
    }

    private static func right(_ r: UserRight, _ tt: TTClient?) -> Bool {
        TT_GetMyUserType(tt) & USERTYPE_ADMIN.rawValue != 0 || TT_GetMyUserRights(tt) & r.rawValue != 0
    }

    /// Lasting channels, their size and their disk space.
    static func canModify(_ tt: TTClient? = ttInst) -> Bool { right(USERRIGHT_MODIFY_CHANNELS, tt) }

    /// Transmit control and the channel's bans.
    static func canModerate(_ id: INT32, _ tt: TTClient? = ttInst) -> Bool {
        canModify(tt) || right(USERRIGHT_BAN_USERS, tt) || TT_IsChannelOperator(tt, TT_GetMyUserID(tt), id) != FALSE
    }

    /// Makes a channel, joining it unless told not to; only those who may
    /// modify channels can make one without joining.
    static func make(_ channel: Channel, join: Bool, _ tt: TTClient? = ttInst) -> INT32 {
        var c = channel
        // To TeamTalk, 0 people means nobody may join.
        if c.nMaxUsers <= 0 {
            let parent = Self.channel(c.nParentID, tt)
            c.nMaxUsers = parent.nMaxUsers > 0 ? parent.nMaxUsers : 1000
        }
        return join || !canModify(tt) ? TT_DoJoinChannel(tt, &c) : TT_DoMakeChannel(tt, &c)
    }

    static func update(_ channel: Channel, _ tt: TTClient? = ttInst) -> INT32 {
        var c = channel
        return TT_DoUpdateChannel(tt, &c)
    }

    /// Joins a channel by its path; a hidden one isn't listed anywhere. nil:
    /// the channel it would be in doesn't exist.
    static func join(path: String, password: String, _ tt: TTClient? = ttInst) -> INT32? {
        var parts = path.split(separator: "/").map(String.init)
        let known = TT_GetChannelIDFromPath(tt, "/" + parts.joined(separator: "/"))
        if known > 0 { return TT_DoJoinChannelByID(tt, known, password) }
        guard let name = parts.popLast() else { return nil }
        let parent = TT_GetChannelIDFromPath(tt, "/" + parts.joined(separator: "/"))
        guard parent > 0 else { return nil }
        var c = Channel()
        c.nParentID = parent
        setChannelString(NAME, &c, name)
        setChannelString(PASSWORD, &c, password)
        return TT_DoJoinChannel(tt, &c)
    }

    static func isType(_ c: Channel, _ type: ChannelType) -> Bool { c.uChannelType & type.rawValue != 0 }

    // MARK: Transmit control

    static let streams: [(StreamType, String)] = [
        (STREAMTYPE_CHANNELMSG, NSLocalizedString("Channel Text Messages", comment: "transmit control")),
        (STREAMTYPE_VOICE, NSLocalizedString("Voice Transmission", comment: "transmit control")),
        (STREAMTYPE_VIDEOCAPTURE, NSLocalizedString("Video Transmission", comment: "transmit control")),
        (STREAMTYPE_DESKTOP, NSLocalizedString("Desktop Transmission", comment: "transmit control")),
        (STREAMTYPE_MEDIAFILE, NSLocalizedString("Media File Transmission", comment: "transmit control")),
    ]

    /// In a classroom, everyone.
    static let everyone = INT32(TT_TRANSMITUSERS_FREEFORALL)

    private static func list(_ c: Channel) -> [(who: INT32, streams: INT32)] {
        withUnsafeBytes(of: c.transmitUsers) { raw in
            let v = raw.bindMemory(to: INT32.self)
            return stride(from: 0, to: v.count, by: 2).map { (who: v[$0], streams: v[$0 + 1]) }.filter { $0.who != 0 }
        }
    }

    /// A classroom lists who may send; any other channel lists who may not.
    static func allowed(_ who: INT32, _ stream: StreamType, in c: Channel) -> Bool {
        let bits = INT32(bitPattern: stream.rawValue)
        let listed = list(c).contains { $0.who == who && $0.streams & bits == bits }
        return isType(c, CHANNEL_CLASSROOM) ? listed : !listed
    }

    /// nil: the channel's list is full.
    static func allow(_ who: INT32, _ stream: StreamType, _ on: Bool, in id: INT32, _ tt: TTClient? = ttInst) -> INT32? {
        var c = channel(id, tt)
        var entries = list(c)
        let bits = INT32(bitPattern: stream.rawValue)
        let i = entries.firstIndex { $0.who == who }
        if on == isType(c, CHANNEL_CLASSROOM) {
            if let i { entries[i].streams |= bits } else { entries.append((who: who, streams: bits)) }
        } else if let i {
            entries[i].streams &= ~bits
        }
        entries.removeAll { $0.streams == 0 }
        guard entries.count <= Int(TT_TRANSMITUSERS_MAX) else { return nil }
        withUnsafeMutableBytes(of: &c.transmitUsers) { raw in
            let v = raw.bindMemory(to: INT32.self)
            for n in 0..<v.count { v[n] = 0 }
            for (n, e) in entries.enumerated() {
                v[2 * n] = e.who
                v[2 * n + 1] = e.streams
            }
        }
        return update(c, tt)
    }
}
