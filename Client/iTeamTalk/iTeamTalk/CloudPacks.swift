/*
 * Your own sound packs (made or imported) on all your devices, through the
 * app's iCloud Drive folder, one folder a pack: sent when they change here,
 * taken when they change on another device, gone everywhere when deleted.
 * While "Sync with iCloud" is on. The folder is the one builds 34 to 38 used.
 */

import CryptoKit
import Foundation

@MainActor
final class CloudPacks {
    static let shared = CloudPacks()

    /// What iCloud Drive keeps of a pack beside its sounds.
    private struct Info: Codable {
        var id: String
        var name: String
        var author: String
        var description: String
        var fingerprint: String
        var updated: Double
    }

    /// Tests: a plain folder in iCloud Drive's place.
    nonisolated(unsafe) static var testRoot: URL?

    private static let syncedKey = "cloudPacks"
    private static let deletedKey = "cloudPacksDeleted"
    private static let accountKey = "cloudPacksAccount"
    private let defaults = UserDefaults.standard
    private var busy = false
    private var again = false
    private var pending: Task<Void, Never>?
    private var query: NSMetadataQuery?

    private var isOn: Bool { Self.testRoot != nil || (ICloudSync.shared.isEnabled && FileManager.default.ubiquityIdentityToken != nil) }

    /// Each pack as last the same here and in iCloud.
    private var synced: [String: String] {
        get { defaults.dictionary(forKey: Self.syncedKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.syncedKey) }
    }

    /// Packs deleted on this device, to delete from iCloud too. Only these:
    /// any other pack in iCloud that isn't here is taken, never deleted.
    private var deleted: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.deletedKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.deletedKey) }
    }

    private init() {
        NotificationCenter.default.addObserver(forName: .soundPacksChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncSoon() }
        }
    }

    func deletedByHand(_ packID: String) {
        deleted.insert(packID)
    }

    func syncSoon() {
        guard isOn, Self.testRoot == nil else { return }
        if busy { again = true; return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { await self?.sync() }
        }
    }

    /// Takes what changed elsewhere, then sends what changed here.
    func sync() async {
        guard isOn else { return }
        if busy { again = true; return }
        busy = true
        defer {
            busy = false
            if again { again = false; syncSoon() }
        }
        guard let root = await Task.detached(operation: { Self.root() }).value else { return }
        watch()
        let store = SoundPackStore.shared
        // Another iCloud account: its empty folder doesn't mean the packs
        // here were deleted.
        let account = FileManager.default.ubiquityIdentityToken.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: false) }
        if defaults.data(forKey: Self.accountKey) != account {
            defaults.set(account, forKey: Self.accountKey)
            synced = [:]
            deleted = []
        }
        var known = synced
        let cloud = await Task.detached(operation: { Self.read(root) }).value
        // The folder couldn't be listed: that isn't the same as empty.
        guard let cloud else { return }

        for c in cloud.packs {
            let here = store.pack(for: c.id).map(Self.fingerprint)
            if here == c.fingerprint { known[c.id] = c.fingerprint; continue }
            // Changed here too: sent below.
            guard here == nil ? !deleted.contains(c.id) : here == known[c.id] else { continue }
            let from = root.appendingPathComponent(c.id, isDirectory: true), to = store.packDirectoryURL(for: c.id)
            let extensions = store.supportedExtensions
            // False while its sounds are still downloading: taken next time.
            guard await Task.detached(operation: { Self.take(from: from, to: to, extensions) }).value else { continue }
            store.adopt(SoundPack(id: c.id, name: c.name, author: c.author.isEmpty ? nil : c.author,
                                  createdAt: store.pack(for: c.id)?.createdAt ?? Date(), catalogID: nil, version: nil, description: c.description))
            known[c.id] = c.fingerprint
        }
        for (id, print) in known where !cloud.folders.contains(id) {
            // Deleted on another device, and not changed here since.
            if let pack = store.pack(for: id), Self.fingerprint(pack) == print { try? store.deletePack(id) }
            known[id] = nil
        }

        for pack in store.customPacks where pack.isOwn {
            let print = Self.fingerprint(pack)
            guard known[pack.id] != print else { continue }
            let info = Info(id: pack.id, name: pack.name, author: pack.author ?? "", description: pack.description ?? "",
                            fingerprint: print, updated: Date().timeIntervalSince1970)
            let files = store.customSoundFiles(in: pack.id), to = root.appendingPathComponent(pack.id, isDirectory: true)
            if await Task.detached(operation: { Self.send(info, files, to: to) }).value { known[pack.id] = print }
        }
        for id in deleted {
            let folder = root.appendingPathComponent(id, isDirectory: true)
            if cloud.folders.contains(id), store.pack(for: id) == nil {
                let gone = await Task.detached(operation: { Self.coordinated(writing: folder) { (try? FileManager.default.removeItem(at: $0)) != nil } }).value
                guard gone else { continue }
            }
            known[id] = nil
            deleted.remove(id)
        }
        synced = known
    }

    /// A pack's contents in one string: its words and its sounds.
    private static func fingerprint(_ pack: SoundPack) -> String {
        let sounds = SoundPackStore.shared.customSoundFiles(in: pack.id)
            .map { "\($0.name):\((try? FileManager.default.attributesOfItem(atPath: $0.url.path)[.size] as? Int) ?? 0)" }.sorted()
        let all = ([pack.name, pack.author ?? "", pack.description ?? ""] + sounds).joined(separator: "\n")
        return SHA256.hash(data: Data(all.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: The folder (off the main thread)

    nonisolated private static func root() -> URL? {
        let root = testRoot ?? FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents/Sound packs", isDirectory: true)
        if let root { try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        return root
    }

    /// The packs iCloud has here, and every pack's folder (a pack still
    /// downloading has one).
    nonisolated private static func read(_ root: URL) -> (packs: [Info], folders: Set<String>)? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        var packs = [Info]()
        for dir in dirs {
            let file = dir.appendingPathComponent("pack.json")
            if let data = try? Data(contentsOf: file), let info = try? JSONDecoder().decode(Info.self, from: data), info.id == dir.lastPathComponent {
                packs.append(info)
            } else {
                try? fm.startDownloadingUbiquitousItem(at: file)
            }
        }
        return (packs, Set(dirs.map { $0.lastPathComponent }))
    }

    nonisolated private static func take(from source: URL, to target: URL, _ extensions: [String]) -> Bool {
        var done = false
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &error) { source in
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
            // Not downloaded yet: ".name.wav.icloud".
            let waiting = items.filter { $0.pathExtension == "icloud" }
            guard waiting.isEmpty else {
                for w in waiting {
                    let name = String(w.deletingPathExtension().lastPathComponent.dropFirst())
                    try? fm.startDownloadingUbiquitousItem(at: source.appendingPathComponent(name))
                }
                return
            }
            let staging = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent)-cloud")
            try? fm.removeItem(at: staging)
            guard (try? fm.createDirectory(at: staging, withIntermediateDirectories: true)) != nil else { return }
            for f in items where extensions.contains(f.pathExtension.lowercased()) {
                guard (try? fm.copyItem(at: f, to: staging.appendingPathComponent(f.lastPathComponent))) != nil else { return }
            }
            try? fm.removeItem(at: target)
            done = (try? fm.moveItem(at: staging, to: target)) != nil
        }
        return done
    }

    nonisolated private static func send(_ info: Info, _ files: [(name: String, url: URL)], to folder: URL) -> Bool {
        coordinated(writing: folder) { folder in
            let fm = FileManager.default
            guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return false }
            let names = Set(files.map { $0.name } + ["pack.json"])
            for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !names.contains(old.lastPathComponent) {
                try? fm.removeItem(at: old)
            }
            for f in files {
                let to = folder.appendingPathComponent(f.name)
                try? fm.removeItem(at: to)
                guard (try? fm.copyItem(at: f.url, to: to)) != nil else { return false }
            }
            guard let data = try? JSONEncoder().encode(info) else { return false }
            return (try? data.write(to: folder.appendingPathComponent("pack.json"), options: .atomic)) != nil
        }
    }

    nonisolated private static func coordinated(writing url: URL, _ body: (URL) -> Bool) -> Bool {
        var done = false
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { done = body($0) }
        return done
    }

    // MARK: Hearing of changes from other devices

    private func watch() {
        guard query == nil, Self.testRoot == nil else { return }
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        q.predicate = NSPredicate(format: "%K CONTAINS %@", NSMetadataItemPathKey, "/Sound packs/")
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(forName: name, object: q, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cloudChanged() }
            }
        }
        query = q
        q.start()
    }

    private func cloudChanged() {
        guard let q = query else { return }
        q.disableUpdates()
        for case let item as NSMetadataItem in q.results {
            if let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
               item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String != NSMetadataUbiquitousItemDownloadingStatusCurrent {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
        }
        q.enableUpdates()
        syncSoon()
    }
}
