/*
 * What the buttons for managing a server do (see PeopleActions).
 */

import Foundation

enum ServerActions {
    static func saveConfiguration(_ tt: TTClient? = ttInst) -> INT32 { TT_DoSaveConfig(tt) }

    /// The answer is CLIENTEVENT_CMD_SERVERSTATISTICS.
    static func askStatistics(_ tt: TTClient? = ttInst) -> INT32 { TT_DoQueryServerStats(tt) }

    /// An address (also with wildcards, like 10.0.*) or an account, banned
    /// from the server or, with its path, one channel.
    static func ban(_ who: String, by: PeopleActions.BanBy, channel: String = "", _ tt: TTClient? = ttInst) -> INT32 {
        var b = BannedUser()
        let name = who.trimmingCharacters(in: .whitespaces)
        if by == .address { toTTString(name, dst: &b.szIPAddress) } else { toTTString(name, dst: &b.szUsername) }
        toTTString(channel, dst: &b.szChannelPath)
        b.uBanTypes = (by == .address ? BANTYPE_IPADDR.rawValue : BANTYPE_USERNAME.rawValue) | (channel.isEmpty ? 0 : BANTYPE_CHANNEL.rawValue)
        return TT_DoBan(tt, &b)
    }

    /// `channel` 0: the server's. Each ban arrives as CLIENTEVENT_CMD_BANNEDUSER.
    static func listBans(channel: INT32 = 0, _ tt: TTClient? = ttInst) -> INT32 { TT_DoListBans(tt, channel, 0, 100_000) }

    static func unban(_ ban: BannedUser, _ tt: TTClient? = ttInst) -> INT32 {
        var b = ban
        return TT_DoUnBanUserEx(tt, &b)
    }

    static func connection(_ tt: TTClient? = ttInst) -> ClientStatistics {
        var s = ClientStatistics()
        TT_GetClientStatistics(tt, &s)
        return s
    }

    /// Adds an account, or replaces the one with its username.
    static func saveAccount(_ account: UserAccount, _ tt: TTClient? = ttInst) -> INT32 {
        var a = account
        return TT_DoNewUserAccount(tt, &a)
    }

    static func deleteAccount(_ username: String, _ tt: TTClient? = ttInst) -> INT32 { TT_DoDeleteUserAccount(tt, username) }
}
