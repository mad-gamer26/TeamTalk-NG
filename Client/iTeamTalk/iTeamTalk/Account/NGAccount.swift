/*
 * NG Account on this iPhone: signing in and out. The account is only for
 * publishing sound packs: the packs stay yours to change on any device.
 */

import Foundation
import Security
import UIKit

extension Notification.Name {
    /// Signed in or out.
    static let ngAccountChanged = Notification.Name("NGAccountChanged")
}

/// A secret in the keychain, on this device only.
enum Secret {
    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
    }

    static func get(_ service: String, _ account: String) -> String? {
        var q = query(service, account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `cloud`: in iCloud Keychain.
    static func set(_ value: String?, _ service: String, _ account: String, cloud: Bool = false) {
        var q = query(service, account)
        SecItemDelete(q as CFDictionary)
        guard let value else { return }
        q[kSecAttrSynchronizable as String] = cloud ? kCFBooleanTrue : kCFBooleanFalse
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

final class NGAccountCenter {
    static let shared = NGAccountCenter()

    /// Where builds 34 to 38 kept the sign-in too.
    private static let service = "TeamTalk NG account"

    private var token: String?
    private(set) var email: String?

    private init() {
        token = Secret.get(Self.service, "token")
        email = token == nil ? nil : Secret.get(Self.service, "email") ?? UserDefaults.standard.string(forKey: "ngEmail")
    }

    var isSignedIn: Bool { token != nil }

    /// The API, signed in when this iPhone is.
    var api: NGAccountAPI { NGAccountAPI(baseURL: MonitorService.baseURL, token: token) }
    private var anonymous: NGAccountAPI { NGAccountAPI(baseURL: MonitorService.baseURL, token: nil) }

    private func save(token: String?, email: String?) {
        self.token = token
        self.email = email
        Secret.set(token, Self.service, "token")
        Secret.set(email, Self.service, "email")
        UserDefaults.standard.removeObject(forKey: "ngEmail")
    }

    /// The sign-in from when the account had the monitors too.
    func keep(_ old: MonitorAccount) {
        if token == nil { save(token: old.token, email: old.email) }
    }

    private var install: NGInstall { NGInstall(installID: MonitorInstall.id, deviceName: UIDevice.current.name) }

    // MARK: Signing up and in

    /// Start making an account; a code is emailed to finish with.
    func signUp(email: String, password: String) async throws {
        try await anonymous.signUp(email: email, password: password)
    }

    @MainActor
    func verify(email: String, code: String) async throws {
        signedIn(try await anonymous.verify(email: email, code: code, install: install))
    }

    @MainActor
    func signIn(email: String, password: String) async throws {
        signedIn(try await anonymous.signIn(email: email, password: password, install: install))
    }

    func forgotPassword(email: String) async throws {
        try await anonymous.forgotPassword(email: email)
    }

    @MainActor
    func resetPassword(email: String, code: String, password: String) async throws {
        signedIn(try await anonymous.resetPassword(email: email, code: code, password: password, install: install))
    }

    @MainActor
    private func signedIn(_ r: NGSignedIn) {
        save(token: r.token, email: r.account.email)
        NGPackSync.shared.syncSoon()
        NotificationCenter.default.post(name: .ngAccountChanged, object: nil)
        announce(String(format: NSLocalizedString("Signed in as %@", comment: "ng account"), r.account.email))
    }

    // MARK: Signing out and deleting

    @MainActor
    func signOut() async {
        try? await api.signOut()
        sessionEnded()
    }

    /// With `packsToo`, the packs it published leave the catalog first;
    /// otherwise they stay, owned by nobody.
    @MainActor
    func deleteAccount(password: String, packsToo: Bool) async throws {
        if packsToo {
            for p in try await signed({ try await $0.packs() }).packs {
                try await signed { try await $0.deletePack(p.id) }
            }
        }
        try await api.deleteAccount(password: password)
        sessionEnded()
    }

    /// Signed out, here or from another device.
    @MainActor
    func sessionEnded() {
        guard isSignedIn else { return }
        save(token: nil, email: nil)
        NGPackSync.shared.signedOut()
        NotificationCenter.default.post(name: .ngAccountChanged, object: nil)
    }

    /// Run a signed-in request; a sign-in that ended signs this iPhone out.
    func signed<T>(_ work: (NGAccountAPI) async throws -> T) async throws -> T {
        do {
            return try await work(api)
        } catch NGAccountError.signedOut {
            await sessionEnded()
            throw NGAccountError.signedOut
        }
    }
}
