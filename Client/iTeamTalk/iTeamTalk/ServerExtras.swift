/*
 * A server's own certificates and volumes, the keyboard shortcuts' list, and
 * the first start.
 */

import UIKit
import UniformTypeIdentifiers

extension Server {
    private func ownKey(_ setting: String) -> String { "\(setting)-\(key)" }

    /// Its own master volume or microphone gain, in percent, or else Settings'.
    func volume(_ setting: String) -> Int {
        let d = UserDefaults.standard
        return (d.object(forKey: ownKey(setting)) ?? d.object(forKey: setting)) as? Int ?? DEFAULT_AUDIO_LEVEL_PERCENT
    }

    /// Changed while connected: its own once several servers are connected.
    func setVolume(_ setting: String, _ percent: Int, several: Bool) {
        let d = UserDefaults.standard
        d.set(percent, forKey: several || d.object(forKey: ownKey(setting)) != nil ? ownKey(setting) : setting)
    }
}

/// For encrypted servers: the authority whose certificate the server must
/// have, and a certificate of mine for servers that ask for one.
final class CertificatesViewController: FormViewController, UIDocumentPickerDelegate {
    private var importing: ReferenceWritableKeyPath<Server, String>?
    private var server: Server!

    static func make(_ server: Server) -> CertificatesViewController {
        let screen = CertificatesViewController(title: NSLocalizedString("Certificates", comment: "server entry")) { vc in
            let parts: [(String, ReferenceWritableKeyPath<Server, String>)] = [
                (NSLocalizedString("Certificate Authority", comment: "server entry"), \.cacertdata),
                (NSLocalizedString("Client Certificate", comment: "server entry"), \.certdata),
                (NSLocalizedString("Client Private Key", comment: "server entry"), \.certprivkeydata),
            ]
            var sections = parts.map { name, path -> FormSection in
                var rows: [FormRow] = [.button(String(format: NSLocalizedString("Import %@ from Files", comment: "server entry"), name), action: { [weak vc] _ in
                    (vc as? CertificatesViewController)?.pick(path)
                })]
                if !server[keyPath: path].isEmpty {
                    rows.append(.button(String(format: NSLocalizedString("Remove %@", comment: "server entry"), name), destructive: true, action: { [weak vc] _ in
                        server[keyPath: path] = ""
                        vc?.refresh()
                    }))
                }
                return FormSection(name, rows)
            }
            sections.append(FormSection(nil, footer: NSLocalizedString("For encrypted servers that need them. Each is a .pem file.", comment: "server entry"), [
                .toggle(NSLocalizedString("Check the Server's Certificate", comment: "server entry"), get: { server.certverifypeer }, set: { server.certverifypeer = $0 }),
            ]))
            return sections
        }
        screen.server = server
        return screen
    }

    private func pick(_ path: ReferenceWritableKeyPath<Server, String>) {
        importing = path
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .text], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, let importing else { return }
        guard let pem = try? String(contentsOf: url, encoding: .utf8), pem.contains("-----BEGIN") else {
            return showMessage(NSLocalizedString("That isn't a PEM certificate or key.", comment: "server entry"))
        }
        server[keyPath: importing] = pem
        refresh()
        announce(String(format: NSLocalizedString("Imported %@", comment: "server entry"), url.lastPathComponent))
    }
}

enum Welcome {
    /// The first start: nothing is set up, here or in iCloud.
    static var needed: Bool {
        let d = UserDefaults.standard
        return !d.bool(forKey: "setUp") && loadLocalServers().isEmpty && (d.string(forKey: PREF_GENERAL_NICKNAME) ?? "").isEmpty
    }

    static func screen(added: @escaping () -> Void) -> UIViewController {
        let d = UserDefaults.standard
        d.set(true, forKey: "setUp")
        return FormViewController(title: NSLocalizedString("Welcome to TeamTalk NG", comment: "welcome")) { _ in
            [FormSection(nil, footer: NSLocalizedString("You can change all of these later in Settings.", comment: "welcome"), [
                .text(NSLocalizedString("Nickname", comment: "preferences"), get: { d.string(forKey: PREF_GENERAL_NICKNAME) ?? "" }, set: { d.set($0, forKey: PREF_GENERAL_NICKNAME) }),
                .choice(NSLocalizedString("Gender", comment: "preferences"),
                        [NSLocalizedString("Male", comment: "preferences"), NSLocalizedString("Female", comment: "preferences"), NSLocalizedString("Neutral", comment: "preferences")],
                        get: preferredGenderIndex, set: { d.set($0, forKey: PREF_GENERAL_GENDER) }),
                .toggle(NSLocalizedString("Voice Activation", comment: "preferences"), get: { SoundActions.voiceActivated }, set: { d.set($0, forKey: PREF_VOICE_ACTIVATION) }),
            ]),
            FormSection(nil, [.link(NSLocalizedString("Find a Server to Start With", comment: "welcome"), open: { BearWare.serversScreen(added: added) })])]
        }
    }
}

extension Shortcut {
    /// "Command Shift P".
    private var spoken: String {
        let names: [(UIKeyModifierFlags, String)] = [(.control, "Control"), (.alternate, "Option"), (.shift, "Shift"), (.command, "Command")]
        return (names.filter { modifiers.contains($0.0) }.map(\.1) + [key == "\r" ? "Return" : key.uppercased()]).joined(separator: " ")
    }

    static func screen() -> UIViewController {
        FormViewController(title: NSLocalizedString("Keyboard Shortcuts", comment: "shortcuts")) { _ in
            [FormSection(nil, footer: NSLocalizedString("On a server, with a keyboard. Those for a person act on the one VoiceOver is on.", comment: "shortcuts"),
                         all.map { .info($0.title, $0.spoken) })]
        }
    }
}
