/*
 * Settings, General, Transfer or Reset: backups in a .ttng file, resetting
 * the settings, and erasing everything on this iPhone.
 */

import Security
import UIKit
import UniformTypeIdentifiers
import UserNotifications

enum Backup {
    struct Parts: Equatable {
        var servers = true, passwords = true, settings = true, soundPacks = true
        var none: Bool { self == Parts(servers: false, passwords: false, settings: false, soundPacks: false) }
    }

    struct Problem: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// A backup file that was read.
    struct Contents {
        fileprivate let root: [String: Any]
        var created: Date { root["created"] as? Date ?? .distantPast }
        var has: Parts {
            Parts(servers: root["servers"] != nil, passwords: root["passwords"] != nil, settings: root["settings"] != nil, soundPacks: root["soundPacks"] != nil)
        }
    }

    private static let format = "TeamTalk NG backup"
    private static let packKeys = ["settings.selectedSoundPackID"] + NGSync.packKeys
    private static var packFolder: URL { .applicationSupportDirectory.appending(path: "SoundPacks") }
    private static var domainName: String { Bundle.main.bundleIdentifier ?? "" }
    private static var domain: [String: Any] { UserDefaults.standard.persistentDomain(forName: domainName) ?? [:] }

    /// The newer app's own (builds 34 to 38) aren't this one's settings.
    private static func isSetting(_ key: String) -> Bool {
        NGSync.isSetting(key) && !["servers", "soundPacks", "soundPack", "installId", "setUp", "ngEmail", "icloudSync", "icloudAppliedTime", "rewrite_import_servers",
                                   "MonitorAPNsDeviceToken"].contains(key) && !key.hasPrefix("lastChannel-")
    }

    static func make(_ parts: Parts) throws -> URL {
        var root: [String: Any] = ["format": format, "version": 2, "created": Date()]
        if parts.servers {
            root["servers"] = loadLocalServers().map { s -> Data in
                s.password = ""
                return NSKeyedArchiver.archivedData(withRootObject: s)
            }
        }
        if parts.passwords {
            root["passwords"] = Dictionary(loadLocalServers().filter { !$0.password.isEmpty }.map { ($0.key, $0.password) }, uniquingKeysWith: { a, _ in a })
        }
        if parts.settings { root["settings"] = domain.filter { isSetting($0.key) } }
        if parts.soundPacks { root["soundPacks"] = ["keys": domain.filter { packKeys.contains($0.key) }, "files": files(in: packFolder)] as [String: Any] }
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyy-MM-dd HH.mm"
        let url = URL.temporaryDirectory.appending(path: "TeamTalk NG backup \(name.string(from: Date())).ttng")
        try data.write(to: url, options: .atomic)
        return url
    }

    static func read(_ url: URL) throws -> Contents {
        let reading = url.startAccessingSecurityScopedResource()
        defer { if reading { url.stopAccessingSecurityScopedResource() } }
        guard let root = try? PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              root["format"] as? String == format else {
            throw Problem(text: NSLocalizedString("That isn't a TeamTalk NG backup.", comment: "backup"))
        }
        guard (root["version"] as? Int ?? 0) <= 2 else {
            throw Problem(text: NSLocalizedString("That backup is from a newer TeamTalk NG. Update the app to restore it.", comment: "backup"))
        }
        return Contents(root: root)
    }

    /// Replaces each chosen part of the app with the backup's.
    static func restore(_ backup: Contents, _ parts: Parts) {
        let root = backup.root, d = UserDefaults.standard
        let packs = root["soundPacks"] as? [String: Any]
        if parts.soundPacks, let packs {
            try? FileManager.default.removeItem(at: packFolder)
            for (path, data) in packs["files"] as? [String: Data] ?? [:] where !path.hasPrefix("/") && !path.split(separator: "/").contains("..") {
                let file = packFolder.appending(path: path)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file)
            }
        }
        guard root["version"] as? Int == 2 else { return restoreRewrites(root, parts) }
        if parts.settings, let settings = root["settings"] as? [String: Any] {
            domain.keys.filter(isSetting).forEach { d.removeObject(forKey: $0) }
            for (k, v) in settings where isSetting(k) { d.set(v, forKey: k) }
        }
        if parts.soundPacks, let packs {
            for k in packKeys { d.set((packs["keys"] as? [String: Any])?[k], forKey: k) }
        }
        let before = loadLocalServers()
        var servers = before
        if parts.servers, let list = root["servers"] as? [Data] {
            servers = list.compactMap { NSKeyedUnarchiver.unarchiveObject(with: $0) as? Server }
            // Without the backup's passwords, those known here stay.
            for s in servers { s.password = before.first { $0.key == s.key }?.password ?? "" }
        }
        if parts.passwords, let passwords = root["passwords"] as? [String: String] {
            for s in servers { s.password = passwords[s.key] ?? s.password }
        }
        saveLocalServers(servers)
    }

    /// A backup from builds 34 to 38: brought over as that app's data is.
    private static func restoreRewrites(_ root: [String: Any], _ parts: Parts) {
        let d = UserDefaults.standard
        if parts.passwords {
            for (id, password) in root["passwords"] as? [String: String] ?? [:] { Secret.set(password, CloudPasswords.service, id) }
        }
        func put(_ values: Any?) { for (k, v) in values as? [String: Any] ?? [:] { d.set(v, forKey: k) } }
        if parts.settings { put(root["settings"]) }
        if parts.soundPacks { put((root["soundPacks"] as? [String: Any])?["keys"]) }
        if parts.servers { put(root["servers"]) }
        d.removeObject(forKey: "rewrite_import_servers")
        _ = RewriteImport.runIfNeeded()
    }

    private static func files(in folder: URL) -> [String: Data] {
        var out = [String: Data]()
        for path in FileManager.default.enumerator(atPath: folder.path)?.compactMap({ $0 as? String }) ?? [] {
            let file = folder.appending(path: path)
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { out[path] = try? Data(contentsOf: file) }
        }
        return out
    }

    // MARK: Reset and erase

    static func resetSettings() {
        domain.keys.filter(isSetting).forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    /// Everything on this iPhone; iCloud's copies stay, and iCloud sync is
    /// off here first, so they aren't emptied too.
    static func erase() {
        ICloudSync.shared.setEnabled(false)
        let d = UserDefaults.standard
        for key in domain.keys where key != ICloudSync.enabledKey { d.removeObject(forKey: key) }
        for key in ControlState.group?.persistentDomain(forName: "group.com.matthewdovi.TeamTalk-NG")?.keys.map({ $0 }) ?? [] { ControlState.group?.removeObject(forKey: key) }
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrSynchronizable: kCFBooleanFalse!] as CFDictionary)
        let fm = FileManager.default
        for folder in [URL.documentsDirectory, .applicationSupportDirectory, .cachesDirectory, .temporaryDirectory] {
            for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: item) }
        }
    }
}

/// Whether the app's settings can be read: not before the iPhone's first
/// unlock after a restart. Started then (by Siri or a Live Activity), the
/// app would find them empty and save that over them.
enum SettingsAccess {
    private static let probe = URL.applicationSupportDirectory.appending(path: "unlock-probe")

    static var readable: Bool {
        if FileManager.default.fileExists(atPath: probe.path) { return (try? Data(contentsOf: probe)) != nil }
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try? Data("ok".utf8).write(to: probe, options: .completeFileProtectionUntilFirstUserAuthentication)
        return true
    }
}

// MARK: - Screens

enum BackupScreens {
    static func transferOrReset() -> UIViewController {
        FormViewController(title: NSLocalizedString("Transfer or Reset", comment: "backup")) { vc in
            [
                FormSection(nil, footer: NSLocalizedString("Save your servers, passwords, settings and sound packs to a file, or bring them back from one.", comment: "backup"),
                            [.link(NSLocalizedString("Backup and Restore", comment: "backup"), open: { BackupViewController.make() })]),
                FormSection(nil, footer: NSLocalizedString("Servers, your NG Account and sound packs stay.", comment: "backup"), [
                    .button(NSLocalizedString("Reset All Settings", comment: "backup"), destructive: true, action: { [weak vc] view in
                        vc?.confirm(NSLocalizedString("Reset all settings?", comment: "backup"), nil, NSLocalizedString("Reset All Settings", comment: "backup"), from: view) {
                            Backup.resetSettings()
                            startAgain()
                        }
                    }),
                ]),
                FormSection(nil, footer: NSLocalizedString("Everything TeamTalk NG keeps on this iPhone goes: servers, settings, sound packs, recordings and messages. What's in iCloud stays, your Monitor's sign-up too; iCloud sync is turned off here.", comment: "backup"), [
                    .button(NSLocalizedString("Erase All Data & Settings", comment: "backup"), destructive: true, action: { [weak vc] view in
                        let erase = NSLocalizedString("Erase All Data & Settings", comment: "backup")
                        vc?.confirm(NSLocalizedString("Erase all data and settings?", comment: "backup"), nil, NSLocalizedString("Continue", comment: "backup"), from: view) {
                            vc?.confirm(NSLocalizedString("This can't be undone", comment: "backup"), NSLocalizedString("To keep anything, make a backup first.", comment: "backup"), erase, from: view) {
                                Task { @MainActor in
                                    ConnectedServerManager.shared.disconnectAll()
                                    AudioNetStore.shared.signOutAll()
                                    if NGAccountCenter.shared.isSignedIn { await NGAccountCenter.shared.signOut() }
                                    UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                                    Backup.erase()
                                    startAgain()
                                }
                            }
                        }
                    }),
                ]),
            ]
        }
    }

    /// The app as if just opened, with what's saved now.
    static func startAgain() {
        ConnectedServerManager.shared.disconnectAll()
        saveControlCenterServers(loadLocalServers())
        SoundPackStore.shared.reloadFromDisk()
        MonitorCenter.shared.reload()
        NotificationCenter.default.post(name: .iCloudSettingsDidApply, object: nil)
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.rootViewController = UIStoryboard(name: "Main", bundle: nil).instantiateInitialViewController()
    }

    /// What a backup has, to choose from.
    static func restore(_ backup: Backup.Contents) -> UIViewController {
        var parts = backup.has
        let has = backup.has
        return FormViewController(title: NSLocalizedString("Restore a Backup", comment: "backup")) { vc in
            var rows = [FormRow]()
            if has.servers { rows.append(.toggle(NSLocalizedString("Servers", comment: "serverlist"), get: { parts.servers }, set: { parts.servers = $0 })) }
            if has.passwords { rows.append(.toggle(NSLocalizedString("Server Passwords", comment: "backup"), get: { parts.passwords }, set: { parts.passwords = $0 })) }
            if has.settings { rows.append(.toggle(NSLocalizedString("Settings", comment: "serverlist"), get: { parts.settings }, set: { parts.settings = $0 })) }
            if has.soundPacks { rows.append(.toggle(NSLocalizedString("Sound Packs", comment: "sound pack"), get: { parts.soundPacks }, set: { parts.soundPacks = $0 })) }
            return [
                FormSection(nil, [.info(NSLocalizedString("Made", comment: "backup"), backup.created.formatted(date: .abbreviated, time: .shortened))]),
                FormSection(nil, footer: NSLocalizedString("Each replaces what the app has of it now. You're disconnected from every server.", comment: "backup"), rows),
                FormSection(nil, [.button(NSLocalizedString("Restore", comment: "backup"), destructive: true, action: { [weak vc] view in
                    guard !parts.none else { return }
                    vc?.confirm(NSLocalizedString("Restore this backup?", comment: "backup"), nil, NSLocalizedString("Restore", comment: "backup"), from: view) {
                        ConnectedServerManager.shared.disconnectAll()
                        Backup.restore(backup, parts)
                        startAgain()
                        announce(NSLocalizedString("Backup restored", comment: "backup"))
                    }
                })]),
            ]
        }
    }
}

final class BackupViewController: FormViewController, UIDocumentPickerDelegate {
    static func make() -> BackupViewController {
        var parts = Backup.Parts()
        return BackupViewController(title: NSLocalizedString("Backup and Restore", comment: "backup")) { vc in
            [
                FormSection(nil, footer: NSLocalizedString("With Server Passwords on, anyone who has the file can read them. NG Account and iCloud sync aren't part of a backup.", comment: "backup"), [
                    .toggle(NSLocalizedString("Servers", comment: "serverlist"), get: { parts.servers }, set: { parts.servers = $0 }),
                    .toggle(NSLocalizedString("Server Passwords", comment: "backup"), get: { parts.passwords }, set: { parts.passwords = $0 }),
                    .toggle(NSLocalizedString("Settings", comment: "serverlist"), get: { parts.settings }, set: { parts.settings = $0 }),
                    .toggle(NSLocalizedString("Sound Packs", comment: "sound pack"), get: { parts.soundPacks }, set: { parts.soundPacks = $0 }),
                    .button(NSLocalizedString("Make a Backup", comment: "backup"), action: { [weak vc] view in
                        guard let vc, !parts.none else { return }
                        do {
                            let sheet = UIActivityViewController(activityItems: [try Backup.make(parts)], applicationActivities: nil)
                            sheet.popoverPresentationController?.sourceView = view ?? vc.view
                            vc.present(sheet, animated: true)
                        } catch { vc.showError(error) }
                    }),
                ]),
                FormSection(nil, [.button(NSLocalizedString("Restore a Backup", comment: "backup"), action: { [weak vc] _ in
                    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType("com.matthewdovi.teamtalk-ng.backup") ?? .data], asCopy: true)
                    picker.delegate = vc as? BackupViewController
                    vc?.present(picker, animated: true)
                })]),
            ]
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        do { navigationController?.pushViewController(BackupScreens.restore(try Backup.read(url)), animated: true) } catch { showError(error) }
    }
}
