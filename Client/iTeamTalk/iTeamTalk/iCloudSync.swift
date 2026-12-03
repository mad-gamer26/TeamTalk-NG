import Foundation

/// Opt-in synchronization of the app's persisted preferences and server list.
/// UserDefaults remains the local source of truth; iCloud KVS carries a plist-safe
/// snapshot so all existing settings (including dynamically-created audio keys)
/// are covered without maintaining a second list of preferences.
final class ICloudSync {
    static let shared = ICloudSync()
    static let enabledKey = "icloud_sync_enabled"

    private let snapshotKey = "teamtalk_settings_snapshot_v1"
    private let timestampKey = "teamtalk_settings_snapshot_timestamp_v1"
    private let selectedSoundPackIDKey = "settings.selectedSoundPackID"
    private let defaults = UserDefaults.standard
    private let store = NSUbiquitousKeyValueStore.default
    private var applyingRemote = false
    /// Each device's own: never taken from, or sent to, another.
    private static let perDevice = ["settings.selectedSoundPackID", "cloudPacks", "cloudPacksDeleted", "cloudPacksAccount", "rewrite_import_monitor"]

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged), name: UserDefaults.didChangeNotification, object: defaults)
        NotificationCenter.default.addObserver(self, selector: #selector(ubiquitousStoreChanged(_:)), name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store)
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    func startIfEnabled() {
        guard isEnabled else { return }
        store.synchronize()
        if store.object(forKey: timestampKey) != nil, let snapshot = store.dictionary(forKey: snapshotKey) {
            apply(snapshot: snapshot)
        } else {
            publish()
        }
    }

    /// `keepThisPhone`: this iPhone's settings and servers become iCloud's
    /// (coming from NG Account, they're newer than any snapshot iCloud kept
    /// from before).
    func setEnabled(_ enabled: Bool, keepThisPhone: Bool = false) {
        applyingRemote = true
        defaults.set(enabled, forKey: Self.enabledKey)
        applyingRemote = false
        guard enabled else { return }
        store.synchronize()
        if !keepThisPhone, let snapshot = store.dictionary(forKey: snapshotKey) {
            apply(snapshot: snapshot)
        } else {
            publish()
        }
    }

    /// What iCloud has, if it has anything.
    func cloudSnapshot() -> [String: Any]? {
        store.synchronize()
        return store.dictionary(forKey: snapshotKey)
    }

    private var notSettings: Set<String> { [SERVER_LIST_KEY, Self.enabledKey, selectedSoundPackIDKey] }

    private func servers(in snapshot: [String: Any]) -> [Server] {
        let servers = (snapshot[SERVER_LIST_KEY] as? [Data] ?? []).compactMap { NSKeyedUnarchiver.unarchiveObject(with: $0) as? Server }
        CloudPasswords.fill(servers)
        return servers
    }

    /// On unless turned off, as in builds 34 to 38: the first time, this
    /// iPhone's servers and iCloud's are combined.
    func turnOnFirstTime() {
        guard defaults.object(forKey: Self.enabledKey) == nil, defaults.object(forKey: "icloudSync") as? Bool != false,
              FileManager.default.ubiquityIdentityToken != nil else { return }
        join(keepThisPhone: !loadLocalServers().isEmpty)
    }

    /// The same server in another list: by its sync ID, or by its login.
    private func match(_ server: Server, in list: [Server]) -> Server? {
        list.first { !server.syncID.isEmpty && $0.syncID == server.syncID }
            ?? list.first {
                $0.ipaddr.caseInsensitiveCompare(server.ipaddr) == .orderedSame && $0.tcpport == server.tcpport && $0.username == server.username
            }
    }

    private func sameDetails(_ a: Server, _ b: Server) -> Bool {
        a.name == b.name && a.ipaddr == b.ipaddr && a.tcpport == b.tcpport && a.udpport == b.udpport
            && a.username == b.username && a.password == b.password && a.nickname == b.nickname
            && a.statusmsg == b.statusmsg && a.channel == b.channel && a.chanpasswd == b.chanpasswd
            && a.encrypted == b.encrypted && a.cacertdata == b.cacertdata && a.certdata == b.certdata
            && a.certprivkeydata == b.certprivkeydata && a.certverifypeer == b.certverifypeer
    }

    /// Whether iCloud's snapshot and this iPhone disagree about anything
    /// both have: a setting with another value, or the same server with
    /// other details. What only one side has is kept either way, and order
    /// alone doesn't count.
    func differs(from snapshot: [String: Any]) -> Bool {
        let local = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        // Settings only: not what iOS keeps in the app's settings, and not
        // internal markers.
        for (key, value) in snapshot where !notSettings.contains(key) && NGSync.isSetting(key) {
            if let mine = local[key], !(mine as AnyObject).isEqual(value) {
                return true
            }
        }
        let mine = loadLocalServers()
        return servers(in: snapshot).contains { server in
            match(server, in: mine).map { !sameDetails($0, server) } ?? false
        }
    }

    /// Turn iCloud sync on, joining what iCloud has with this iPhone's:
    /// servers are combined (no duplicates); settings and servers both sides
    /// have come from this iPhone (`keepThisPhone`) or from iCloud; what
    /// only one side has is kept. The result is what iCloud syncs from now on.
    func join(keepThisPhone: Bool) {
        let snapshot = cloudSnapshot() ?? [:]
        let mine = loadLocalServers()
        let theirs = servers(in: snapshot)
        let combined = keepThisPhone
            ? mine + theirs.filter { match($0, in: mine) == nil }
            : theirs + mine.filter { match($0, in: theirs) == nil }
        applyingRemote = true
        defaults.set(true, forKey: Self.enabledKey)
        if !keepThisPhone {
            for (key, value) in snapshot where !notSettings.contains(key) && NGSync.isSetting(key) {
                defaults.set(value, forKey: key)
            }
        }
        saveLocalServers(combined)
        applyingRemote = false
        publish()
        SoundPackStore.shared.reloadFromDisk()
        NotificationCenter.default.post(name: .iCloudSettingsDidApply, object: nil)
    }

    @objc private func defaultsChanged() {
        guard isEnabled, applyingRemote == false else { return }
        publish()
    }

    @objc private func ubiquitousStoreChanged(_ notification: Notification) {
        let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
        // KVS delivers this on a background queue; observers of .iCloudSettingsDidApply update UI.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isEnabled, self.applyingRemote == false,
                  let snapshot = self.store.dictionary(forKey: self.snapshotKey) else { return }
            if reason == NSUbiquitousKeyValueStoreServerChange {
                self.apply(snapshot: snapshot)
            } else {
                // iCloud's data arrived for the first time, or another
                // account's did: this iPhone's servers stay.
                self.join(keepThisPhone: !loadLocalServers().isEmpty)
            }
        }
    }

    private func publish() {
        guard let domain = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") else { return }
        // A new iPhone, before iCloud's data arrives, has nothing to say.
        if loadLocalServers().isEmpty, store.dictionary(forKey: snapshotKey) == nil { return }
        var snapshot = domain
        snapshot.removeValue(forKey: Self.enabledKey)
        Self.perDevice.forEach { snapshot.removeValue(forKey: $0) }
        snapshot[SERVER_LIST_KEY] = CloudPasswords.take(from: domain[SERVER_LIST_KEY] as? [Data] ?? [])
        store.set(snapshot, forKey: snapshotKey)
        store.set(Date().timeIntervalSince1970, forKey: timestampKey)
        store.synchronize()
    }

    private func apply(snapshot: [String: Any]) {
        applyingRemote = true
        defer { applyingRemote = false }
        var restoredDomain = snapshot
        restoredDomain[Self.enabledKey] = true
        for key in Self.perDevice {
            restoredDomain[key] = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?[key]
        }
        let mine = loadLocalServers()
        let servers = servers(in: snapshot)
        for s in servers where s.password == CloudPasswords.elsewhere { s.password = match(s, in: mine)?.password ?? s.password }
        restoredDomain[SERVER_LIST_KEY] = servers.map { NSKeyedArchiver.archivedData(withRootObject: $0) }
        defaults.setPersistentDomain(restoredDomain, forName: Bundle.main.bundleIdentifier ?? "")
        defaults.synchronize()
        SoundPackStore.shared.reloadFromDisk()
        saveControlCenterServers(loadLocalServers())
        NotificationCenter.default.post(name: .iCloudSettingsDidApply, object: nil)
    }
}

/// Servers' passwords go to the other devices through iCloud Keychain, which
/// Apple can't read, and not with the settings.
enum CloudPasswords {
    static let service = "TeamTalk NG server"
    /// Stands for a password in iCloud Keychain.
    static let elsewhere = "(in iCloud Keychain)"

    private static var saved = [String: String]()
    private static var last: (from: [Data], to: [Data])?

    /// The server list without its passwords, which are saved.
    static func take(from list: [Data]) -> [Data] {
        if let last, last.from == list { return last.to }
        let servers = list.compactMap { NSKeyedUnarchiver.unarchiveObject(with: $0) as? Server }
        let now = Dictionary(servers.filter { !$0.password.isEmpty && $0.password != elsewhere }.map { ($0.key, $0.password) }, uniquingKeysWith: { a, _ in a })
        for (key, password) in now where saved[key] != password { Secret.set(password, service, key, cloud: true) }
        let still = Set(servers.filter { $0.password == elsewhere }.map(\.key))
        for key in saved.keys where now[key] == nil && !still.contains(key) { Secret.set(nil, service, key) }
        saved = now
        let out = servers.map { s -> Data in
            if !s.password.isEmpty { s.password = elsewhere }
            return NSKeyedArchiver.archivedData(withRootObject: s)
        }
        last = (list, out)
        return out
    }

    /// Those that have arrived.
    static func fill(_ servers: [Server]) {
        for s in servers where s.password == elsewhere { s.password = Secret.get(service, s.key) ?? elsewhere }
    }
}

extension Notification.Name {
    static let iCloudSettingsDidApply = Notification.Name("iCloudSettingsDidApply")
    static let ttsVoiceDidChange = Notification.Name("ttsVoiceDidChange")
    static let fileSortPreferenceDidChange = Notification.Name("fileSortPreferenceDidChange")
}
