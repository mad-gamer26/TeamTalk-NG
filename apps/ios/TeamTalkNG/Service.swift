import Foundation
import UIKit
import UserNotifications

/// Where the Monitor and NG Account service is: the build's
/// TTNG_SERVICE_URL (the dev app: the development ngmon on the owner's Mac),
/// empty meaning the live service.
enum Service {
    static var base: String {
        #if DEBUG
        // UI tests in parallel lanes: each lane's own service (set at
        // -UITestReset, kept through the relaunches tt:// links cause).
        if let o = UserDefaults.standard.string(forKey: "uitestServiceURL"), !o.isEmpty { return o }
        #endif
        return (Bundle.main.object(forInfoDictionaryKey: "TTNGServiceURL") as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// The live service, for what has no address of its own.
    static var baseURL: URL { URL(string: base.isEmpty ? "https://ttmonitor.mad-gamer.com" : base)! }

    /// Shared with the notification extension (it opens sealed pushes).
    static var group: UserDefaults? {
        (Bundle.main.object(forInfoDictionaryKey: "TTNGAppGroup") as? String).flatMap { UserDefaults(suiteName: $0) }
    }

    /// The key that opens the Monitor's notifications (for the
    /// notification extension), and which Monitor it's for: "own" or "hosted".
    static func savePushKey(_ key: String, for kind: String) {
        group?.set(key, forKey: "pushKey")
        group?.set(kind, forKey: "pushKeyKind")
    }

    #if DEBUG
    /// UI tests: the key the notification extension uses now, and whose.
    static var currentPushKeyForTests: (key: String, kind: String) {
        (group?.string(forKey: "pushKey") ?? "", group?.string(forKey: "pushKeyKind") ?? "")
    }
    #endif

    static func hasPushKey(for kind: String) -> Bool {
        group?.string(forKey: "pushKeyKind") == kind && !(group?.string(forKey: "pushKey") ?? "").isEmpty
    }

    /// No Monitor in use any more.
    static func forgetPushKey() {
        for k in ["pushKey", "pushKeyKind", "ownMonitor", "hostedPushKey"] { group?.removeObject(forKey: k) }
    }

    /// Which Apple push environment this build uses: the sandbox for a
    /// development-signed build (one installed straight to a device), and
    /// production for TestFlight or the App Store. Read from the build's
    /// provisioning profile's `aps-environment` entitlement, so a Release
    /// build side-loaded to a device still reports the sandbox correctly and
    /// the Monitor's pushes are not rejected as production tokens. Falls back
    /// to the build type when there is no profile to read (an App Store build
    /// ships without one: production).
    static let sandbox: Bool = {
        func fallback() -> Bool {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              // The profile is CMS-signed; its plist is plain text inside.
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plist = String(text[start.lowerBound..<end.upperBound]).data(using: .isoLatin1),
              let obj = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dict = obj as? [String: Any],
              let entitlements = dict["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String
        else { return fallback() }
        return aps == "development"
    }()
}

/// Registers with Apple for the Monitor's notifications and hands the
/// device token to the Monitor.
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Gets the device token (and one that came before it was set).
    @MainActor static var tokenArrived: ((String) -> Void)? {
        didSet { if let t = pendingToken, let f = tokenArrived { pendingToken = nil; f(t) } }
    }
    @MainActor private static var pendingToken: String?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
            guard ok else { return }
            Task { @MainActor in application.registerForRemoteNotifications() }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            if let f = Self.tokenArrived { f(hex) } else { Self.pendingToken = hex }
        }
    }

    /// A notification while the app is open: shown and heard as usual,
    /// except the Monitor's about a server whose Monitor screen is open
    /// (its events are already there).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        let data = (info["data"] as? [String: Any])
            ?? (((info["ttng"] as? [String: Any])?["content"] as? [String: Any])?["data"] as? [String: Any])
        let id = (data?["server_id"] as? NSNumber)?.int64Value
        Task { @MainActor in
            if let id, AppModel.shared?.isShowingMonitor(id) == true {
                completionHandler([])
            } else {
                completionHandler([.banner, .list, .sound, .badge])
            }
        }
    }

    /// A notification was tapped: the screen it's about.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let info = response.notification.request.content.userInfo
        let open = info["ttngOpen"] as? [String: Any]
        let data = (info["data"] as? [String: Any])
            ?? (((info["ttng"] as? [String: Any])?["content"] as? [String: Any])?["data"] as? [String: Any])
        // Only what's needed, as plain values, onto the main actor.
        var plain: [AnyHashable: Any] = [:]
        if let open { plain["ttngOpen"] = open }
        if let data { plain["data"] = data }
        let box = UncheckedBox(plain)
        Task { @MainActor in
            BackgroundNotifications.open(box.value)
            completionHandler()
        }
    }

}

/// Hands a notification's plain values to the main actor.
private struct UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }
