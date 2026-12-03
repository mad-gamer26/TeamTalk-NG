/*
 * Coming back from the rewritten app (builds 34 to 38), which used this
 * app's storage in a format of its own: its servers (passwords in the
 * keychain), name, gender and sound packs are brought over. Nothing of
 * either app's is deleted.
 */

import Foundation

enum RewriteImport {
    private static let doneKey = "rewrite_import_servers"

    /// Before anything loads. True if there were servers to bring over.
    static func runIfNeeded() -> Bool {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: "servers"), d.data(forKey: doneKey) != data else { return false }
        importSettings(d)
        importPacks(d)
        importMonitor(d)
        let imported = importServers(data)
        d.set(data, forKey: doneKey)
        return imported
    }

    /// iOS restores an app's windows with the delegate they had: the
    /// rewrite's (SwiftUI's) crashes here. This app restores nothing, so
    /// what iOS kept is cleared at every start, before UIKit reads it.
    static func forgetWindows() {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Saved Application State/\(Bundle.main.bundleIdentifier ?? "").savedState"))
    }

    // MARK: Servers

    private struct SavedServer: Decodable {
        var id: UUID
        var name: String
        var host: String
        var tcpPort: Int
        var udpPort: Int
        var encrypted: Bool
        var username: String
        var nickname: String
        var joinChannel: String
        var syncKey: String?
        /// The status message, channel password and certificates.
        var syncOther: String?
    }

    private static func importServers(_ data: Data) -> Bool {
        guard let saved = try? JSONDecoder().decode([SavedServer].self, from: data), !saved.isEmpty else { return false }
        var old = loadLocalServers()
        // The rewrite's list first, in its order and with its details; then
        // what only this app had.
        var list = [Server]()
        for s in saved {
            let syncID = s.syncKey ?? s.id.uuidString
            let i = old.firstIndex { $0.syncID == syncID }
                ?? old.firstIndex { $0.ipaddr.caseInsensitiveCompare(s.host) == .orderedSame && $0.tcpport == s.tcpPort && $0.username == s.username }
            let known = i.map { old.remove(at: $0) }
            let server = known ?? Server()
            let extra = s.syncOther.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            func text(_ key: String) -> String { extra[key] as? String ?? "" }
            server.syncID = syncID
            // The server list needs names, and no two alike.
            let name = s.name.isEmpty ? s.host : s.name
            var unique = name
            var n = 2
            while list.contains(where: { $0.name == unique }) {
                unique = "\(name) \(n)"
                n += 1
            }
            server.name = unique
            server.ipaddr = s.host
            server.tcpport = s.tcpPort
            server.udpport = s.udpPort
            server.encrypted = s.encrypted
            server.username = s.username
            server.nickname = s.nickname
            server.channel = s.joinChannel
            server.statusmsg = text("statusmsg")
            server.chanpasswd = text("chanpasswd")
            server.cacertdata = text("cacertdata")
            server.certdata = text("certdata")
            server.certprivkeydata = text("certprivkeydata")
            server.certverifypeer = extra["certverifypeer"] as? Bool ?? false
            if let password = password(s.id) {
                server.password = password
            }
            list.append(server)
        }
        saveLocalServers(list + old)
        return true
    }

    private static func password(_ id: UUID) -> String? {
        Secret.get("TeamTalk NG server", id.uuidString)
    }

    // MARK: The Monitor

    private static let monitorKey = "rewrite_import_monitor"

    /// Its pairing with your own Monitor, or its sign-up with TeamTalk NG's.
    private static func importMonitor(_ d: UserDefaults) {
        guard !d.bool(forKey: monitorKey) else { return }
        d.set(true, forKey: monitorKey)
        struct Own: Decodable { var id: String; var name: String; var key: Data }
        let own = "TeamTalk NG own monitor", hosted = "TeamTalk NG monitor"
        if MonitorAccountStore.own == nil, let text = Secret.get(own, "monitor"), let m = try? JSONDecoder().decode(Own.self, from: Data(text.utf8)),
           let phone = Secret.get(own, "phone key").flatMap({ Data(base64Encoded: $0) }) {
            func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
            // (The key of its notifications is asked for when connecting.)
            MonitorAccountStore.save(MonitorAccount(ref: UUID().uuidString, name: m.name, baseURL: URL(string: "ttng-own:\(m.id)")!, token: "", pushKey: "",
                                                    deviceID: 0, own: OwnPairing(monitorID: m.id, monitorKey: hex(m.key), phoneKey: hex(phone))))
        } else if MonitorAccountStore.hosted.isEmpty, let token = Secret.get(hosted, "token"), let key = Secret.get(hosted, "push key") {
            MonitorAccountStore.save(MonitorAccount(ref: UUID().uuidString, name: "TeamTalk NG", baseURL: MonitorService.baseURL, token: token, pushKey: key, deviceID: 0))
        }
    }

    // MARK: Settings

    private static func importSettings(_ d: UserDefaults) {
        if let off = d.stringArray(forKey: "soundsOff") {
            let all = d.object(forKey: "soundEventsEnabled") as? Bool == false
            for sound in Sounds.allCases where all || off.contains(sound.defaultSoundName) { sound.isEnabled = false }
        }
        if let volume = d.object(forKey: "soundVolume") as? Double { soundEventVolume = Float(volume) }
        if let mode = d.string(forKey: "soundPlaybackMode"), let i = ["default", "oneByOne", "overlapping"].firstIndex(of: mode) {
            SoundPlayback.current = SoundPlayback(rawValue: i)!
        }
        if let name = d.string(forKey: "nickname"), !name.isEmpty {
            d.set(name, forKey: PREF_GENERAL_NICKNAME)
        }
        if let gender = d.string(forKey: "gender"), let i = ["male", "female", "neutral"].firstIndex(of: gender) {
            d.set(i, forKey: PREF_GENERAL_GENDER)
            d.set(true, forKey: PREF_GENERAL_GENDER_NEUTRAL_MIGRATED)
            d.set(true, forKey: PREF_GENERAL_GENDER_ORDER_MIGRATED)
        }
    }

    // MARK: Sound packs

    private struct InstalledPack: Decodable {
        var id: String
        var name: String
        var author: String
        var version: String
        var description: String?
    }

    /// Both apps keep a pack's sounds in SoundPacks/<pack ID>; only the
    /// lists of packs differ.
    private static func importPacks(_ d: UserDefaults) {
        guard let data = d.data(forKey: "soundPacks"),
              let packs = try? JSONDecoder().decode([InstalledPack].self, from: data) else { return }
        let fm = FileManager.default
        let root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SoundPacks", isDirectory: true)
        let metadata = root.appendingPathComponent("metadata.json")
        var mine = [SoundPack]()
        if let old = try? Data(contentsOf: metadata) {
            // Unreadable: left alone rather than replaced.
            guard let list = try? JSONDecoder().decode([SoundPack].self, from: old) else { return }
            mine = list
        }
        let before = mine.count
        for p in packs where p.id != SoundPackStore.defaultSoundPackID && fm.fileExists(atPath: root.appendingPathComponent(p.id).path) {
            let own = p.id.hasPrefix("own-") || p.id.hasPrefix("imported-")
            guard !mine.contains(where: { $0.id == p.id || (!own && $0.catalogID == p.id) }) else { continue }
            mine.append(SoundPack(id: p.id, name: p.name, author: p.author.isEmpty ? nil : p.author, createdAt: Date(),
                                  catalogID: own ? nil : p.id, version: own ? nil : p.version, description: p.description))
        }
        // The chosen one, read before the packs load.
        if let chosen = d.string(forKey: "soundPack"), let pack = mine.first(where: { $0.id == chosen || $0.catalogID == chosen }) {
            d.set(pack.id, forKey: "settings.selectedSoundPackID")
        }
        guard mine.count > before, let out = try? JSONEncoder().encode(mine) else { return }
        try? out.write(to: metadata, options: .atomic)
    }
}
