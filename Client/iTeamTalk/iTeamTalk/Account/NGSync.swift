/*
 * Which of the app's saved values are settings. (NG Account synced servers
 * and settings until 2026-11-18; iCloud sync does now.)
 */

import Foundation

extension Notification.Name {
    /// The saved server list was saved (by this app).
    static let localServersSaved = Notification.Name("LocalServersSaved")
}

enum NGSync {
    /// Saved in the app's settings but not settings, or synced another way.
    private static let notSettings: Set<String> = [
        SERVER_LIST_KEY,                   // synced as servers
        "settings.selectedSoundPackID",    // sound pack sync chooses the pack
        ICloudSync.enabledKey,
        "cloudPacks", "cloudPacksDeleted", "cloudPacksAccount", "rewrite_import_monitor", // each device's own
        PREF_GENERAL_GENDER_NEUTRAL_MIGRATED, PREF_GENERAL_GENDER_ORDER_MIGRATED,
    ]
    /// What iOS itself keeps in an app's settings.
    private static let systemPrefixes = ["Apple", "NS", "com.apple.", "WebKit", "AK", "PK", "MSV", "INNext", "_"]

    static let packKeys = ["ng_installed_catalog_packs", "ng_selected_sound_pack"]

    static func isSetting(_ key: String) -> Bool {
        !notSettings.contains(key) && !packKeys.contains(key) && !systemPrefixes.contains { key.hasPrefix($0) }
    }
}
