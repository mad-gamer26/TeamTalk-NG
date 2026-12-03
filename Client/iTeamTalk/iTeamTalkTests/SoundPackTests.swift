import XCTest
@testable import TeamTalk_NG

@MainActor
final class SoundPackTests: XCTestCase {
    let store = SoundPackStore.shared
    let sound = Bundle.main.url(forResource: "logged_on", withExtension: "wav")!

    override func setUp() async throws {
        try store.deleteAllCustomPacks()
        store.blockedPublishers = [:]
        CloudPacks.testRoot = nil
        UserDefaults.standard.removeObject(forKey: "cloudPacks")
        UserDefaults.standard.removeObject(forKey: "cloudPacksDeleted")
    }

    override func tearDown() async throws { try await setUp() }

    private func temporary(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    func testEveryEventHasADefaultSoundAndASwitch() {
        XCTAssertEqual(Set(Sounds.allCases.map(\.defaultSoundName)).count, 28)
        for s in Sounds.allCases {
            XCTAssertNotNil(store.soundURL(for: s, packID: SoundPackStore.defaultSoundPackID), s.defaultSoundName)
            XCTAssertTrue(s.isEnabled)
            s.isEnabled = false
            XCTAssertNil(getSoundFile(s))
            s.isEnabled = true
        }
    }

    func testDuplicateKeepsTheSounds() throws {
        let pack = try store.createPack(named: "Mine")
        try store.replaceSound(.user_TYPING, in: pack.id, with: sound)
        let copy = try store.duplicatePack(pack.id, name: "Copy")
        XCTAssertEqual(store.customSoundFiles(in: copy.id).map(\.name), ["typing.wav"])
        let fromDefault = try store.duplicatePack(SoundPackStore.defaultSoundPackID, name: "Like the default")
        XCTAssertTrue(fromDefault.isOwn)
        XCTAssertTrue(store.customSoundFiles(in: fromDefault.id).isEmpty)
    }

    func testAFileThatIsNotASoundChangesNothing() throws {
        let pack = try store.createPack(named: "Mine")
        try store.replaceSound(.logged_IN, in: pack.id, with: sound)
        let text = temporary("words.wav")
        try Data("not a sound".utf8).write(to: text)
        XCTAssertThrowsError(try store.replaceSound(.logged_IN, in: pack.id, with: text))
        XCTAssertTrue(store.hasCustomSound(.logged_IN, in: pack.id))
    }

    func testOlderNamesForTalkingSounds() throws {
        let zip = temporary("Old pack.zip")
        try ZIPArchive.write(entries: [ZIPArchiveEntry(filename: "on.wav", data: Data(contentsOf: sound))], to: zip)
        let pack = try store.importPackArchive(from: zip)
        XCTAssertEqual(pack.name, "Old pack")
        XCTAssertEqual(store.customSoundFiles(in: pack.id).map(\.name), ["vox_me_enable.wav"])
    }

    /// The catalog, a download with the right checksum, one with a wrong
    /// one, and a blocked publisher.
    func testCatalog() async throws {
        let zip = temporary("pack.zip"), list = temporary("packs.json")
        try ZIPArchive.write(entries: [ZIPArchiveEntry(filename: "logged_on.wav", data: Data(contentsOf: sound))], to: zip)
        func entry(_ id: String, _ sha: String, _ who: String) -> [String: Any] {
            ["id": id, "name": id, "author": who, "description": "", "version": "1", "official": false, "publisher": who, "sha256": sha, "download_url": zip.absoluteString]
        }
        try JSONSerialization.data(withJSONObject: ["packs": [entry("bad", String(repeating: "0", count: 64), "Ann"), entry("other", "", "Ben")]]).write(to: list)
        let live = SoundPackStore.catalogURL
        SoundPackStore.catalogURL = list
        defer { SoundPackStore.catalogURL = live }
        let packs = try await store.catalog()
        XCTAssertEqual(packs.map(\.id), ["bad", "other"])
        do {
            _ = try await store.downloadCatalogPack(packs[0])
            XCTFail("a wrong checksum was accepted")
        } catch {}
        store.blockedPublishers[packs[1].blockKey] = "Ben"
        let shown = try await store.catalog().map(\.id)
        XCTAssertEqual(shown, ["bad"])
    }

    /// One device's packs through iCloud Drive to another, changed, deleted.
    func testICloudDrive() async throws {
        let root = temporary("Sound packs")
        CloudPacks.testRoot = root
        let pack = try store.createPack(named: "Mine")
        try store.replaceSound(.logged_IN, in: pack.id, with: sound)
        await CloudPacks.shared.sync()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(pack.id)/logged_on.wav").path))

        // A new device takes it, and leaves it in iCloud.
        try store.deleteAllCustomPacks()
        UserDefaults.standard.removeObject(forKey: "cloudPacks")
        await CloudPacks.shared.sync()
        XCTAssertEqual(store.pack(for: pack.id)?.name, "Mine")
        XCTAssertTrue(store.hasCustomSound(.logged_IN, in: pack.id))

        // Deleted by hand: gone from iCloud.
        CloudPacks.shared.deletedByHand(pack.id)
        try store.deletePack(pack.id)
        await CloudPacks.shared.sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(pack.id).path))

        // Deleted on another device: gone here.
        let second = try store.createPack(named: "Second")
        await CloudPacks.shared.sync()
        try FileManager.default.removeItem(at: root.appendingPathComponent(second.id))
        await CloudPacks.shared.sync()
        XCTAssertNil(store.pack(for: second.id))
    }
}
