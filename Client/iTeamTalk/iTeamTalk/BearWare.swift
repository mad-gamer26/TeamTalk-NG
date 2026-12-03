/*
 * BearWare.dk's services, as TeamTalk's other clients use them: the public
 * server list, join codes, and logging in with a BearWare.dk account.
 */

import UIKit

enum BearWare {
    struct Problem: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// Tests answer themselves.
    static var fetch: (URL) async throws -> Data = { try await URLSession.shared.data(from: $0).0 }

    private static func get(_ page: String, _ items: [String: String]) async throws -> Data {
        var url = URLComponents(string: "https://www.bearware.dk/teamtalk/\(page).php")!
        let all = items.merging(["client": "TeamTalkNG", "version": AppInfo.getAppVersion(), "dllversion": TEAMTALK_VERSION, "os": "iOS"]) { a, _ in a }
        url.queryItems = all.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try await fetch(url.url!)
    }

    // MARK: Servers

    private static func servers(_ data: Data) -> [Server] {
        let reader = ServerParser(), parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.servers.filter { !$0.ipaddr.isEmpty }
    }

    static func publicServers(official: Bool, unofficial: Bool) async throws -> [Server] {
        servers(try await get("tt5servers", ["official": official ? "1" : "0", "unofficial": unofficial ? "1" : "0"]))
    }

    static func server(joinCode: String) async throws -> Server {
        let code = joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let server = servers(try await get("tt5servers", ["action": "joincode", "joincode": code])).first else {
            throw Problem(text: NSLocalizedString("There's no server with that join code.", comment: "public servers"))
        }
        return server
    }

    /// Adds it to my servers, under a name none of them has.
    static func add(_ server: Server) {
        let names = loadLocalServers().map(\.name)
        let name = server.name.isEmpty ? server.ipaddr : server.name
        var unique = name, n = 2
        while names.contains(unique) {
            unique = "\(name) \(n)"
            n += 1
        }
        saveServerToList(server, named: unique)
    }

    // MARK: The account

    private final class Fields: NSObject, XMLParserDelegate {
        var fields = [String: String](), name = ""
        func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) { name = e }
        func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { name = "" }
        func parser(_ p: XMLParser, foundCharacters s: String) { fields[name, default: ""] += s }
    }

    private static func fields(_ data: Data) -> [String: String] {
        let reader = Fields(), parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.fields
    }

    private static let service = "TeamTalk NG BearWare.dk"
    static var username: String? { Secret.get(service, "username") }

    static func signIn(_ username: String, password: String) async throws {
        let f = fields(try await get("weblogin", ["service": "bearware", "action": "auth", "username": username, "password": password]))
        guard let name = f["username"], !name.isEmpty, let token = f["token"] else {
            throw Problem(text: NSLocalizedString("BearWare.dk didn't accept that username and password.", comment: "bearware"))
        }
        Secret.set(name, service, "username")
        Secret.set(token, service, "token")
    }

    static func signOut() {
        Secret.set(nil, service, "username")
        Secret.set(nil, service, "token")
    }

    /// The username the server should see, proven with its access token.
    static func login(accessToken: String) async throws -> String {
        guard let username, let token = Secret.get(service, "token") else {
            throw Problem(text: NSLocalizedString("Sign in to your BearWare.dk account first, in Settings, General.", comment: "bearware"))
        }
        let f = fields(try await get("weblogin", ["service": "bearware", "action": "clientauth", "username": username, "token": token, "accesstoken": accessToken]))
        guard let name = f["username"], !name.isEmpty else {
            throw Problem(text: NSLocalizedString("BearWare.dk didn't confirm the account.", comment: "bearware"))
        }
        return name
    }

    // MARK: Screens

    static func accountScreen() -> UIViewController {
        var name = "", password = ""
        return FormViewController(title: NSLocalizedString("BearWare.dk Account", comment: "bearware")) { vc in
            if let username {
                return [FormSection(nil, [.info(NSLocalizedString("Username", comment: "server entry"), username),
                                          .button(NSLocalizedString("Sign Out", comment: "audionet"), destructive: true, action: { [weak vc] _ in
                                              signOut()
                                              vc?.refresh()
                                          })])]
            }
            return [FormSection(nil, footer: NSLocalizedString("For servers that take BearWare.dk accounts.", comment: "bearware"), [
                .text(NSLocalizedString("Username", comment: "server entry"), get: { name }, set: { name = $0 }, keyboard: .emailAddress),
                .text(NSLocalizedString("Password", comment: "server entry"), get: { password }, set: { password = $0 }, secure: true),
                .button(NSLocalizedString("Sign In", comment: "audionet"), action: { [weak vc] _ in
                    Task { @MainActor in
                        do {
                            try await signIn(name, password: password)
                            password = ""
                            vc?.refresh()
                            announce(NSLocalizedString("Signed in", comment: "bearware"))
                        } catch { vc?.showError(error) }
                    }
                }),
            ])]
        }
    }

    /// `added`: after one was added to my servers.
    static func serversScreen(added: @escaping () -> Void) -> UIViewController {
        var code = "", name = "", people = 0, official = true, unofficial = false
        var list: [Server]?, problem: String?
        func load(_ vc: FormViewController?) {
            list = nil
            problem = nil
            let (o, u) = (official, unofficial)
            Task { @MainActor [weak vc] in
                do {
                    let found = try await publicServers(official: o, unofficial: u)
                    if (o, u) == (official, unofficial) { list = found }
                } catch { problem = error.localizedDescription }
                vc?.refresh()
            }
        }
        func add(_ server: Server, _ vc: FormViewController?) {
            BearWare.add(server)
            announce(String(format: NSLocalizedString("%@ added to your servers", comment: "public servers"), server.name))
            added()
            vc?.navigationController?.popViewController(animated: true)
        }
        let screen = FormViewController(title: NSLocalizedString("Public Servers", comment: "public servers")) { vc in
            let shown = (list ?? []).filter { (name.isEmpty || $0.name.localizedCaseInsensitiveContains(name)) && $0.stats_usercount >= people }
            let rows: [FormRow] = shown.map { s in
                let online = s.stats_usercount == 1 ? NSLocalizedString("1 person", comment: "public servers")
                    : String(format: NSLocalizedString("%d people", comment: "public servers"), s.stats_usercount)
                return .button([s.name, online, s.stats_country, s.stats_motd].filter { !$0.isEmpty }.joined(separator: ", "), action: { [weak vc] _ in add(s, vc) })
            }
            return [
                FormSection(nil, footer: NSLocalizedString("A server's owner can give you a join code instead of its address.", comment: "public servers"), [
                    .text(NSLocalizedString("Join Code", comment: "public servers"), get: { code }, set: { code = $0 }),
                    .button(NSLocalizedString("Add Server", comment: "serverlist"), action: { [weak vc] _ in
                        Task { @MainActor in
                            do { add(try await server(joinCode: code), vc) } catch { vc?.showError(error) }
                        }
                    }),
                ]),
                FormSection(NSLocalizedString("Search", comment: "public servers"), [
                    .text(NSLocalizedString("Name", comment: "server entry"), get: { name }, set: { name = $0 }),
                    .number(NSLocalizedString("At Least This Many People Online", comment: "public servers"), range: 0...100_000, get: { people }, set: { people = $0 }),
                    .button(NSLocalizedString("Search", comment: "public servers"), action: { [weak vc] _ in vc?.refresh() }),
                    .toggle(NSLocalizedString("Official Servers", comment: "public servers"), get: { official }, set: { [weak vc] in official = $0; load(vc) }),
                    .toggle(NSLocalizedString("Unofficial Servers", comment: "public servers"), get: { unofficial }, set: { [weak vc] in unofficial = $0; load(vc) }),
                ]),
                FormSection(NSLocalizedString("Public Servers", comment: "public servers"), !rows.isEmpty ? rows
                    : [.note(problem ?? (list == nil ? NSLocalizedString("Loading", comment: "public servers") : NSLocalizedString("No servers match.", comment: "public servers")))]),
            ]
        }
        load(screen)
        return screen
    }
}

extension Server {
    /// Logs in with the BearWare.dk account.
    var usesBearWare: Bool { username.lowercased() == "bearware" || username.lowercased().hasSuffix("@bearware.dk") }

    /// The same one for Siri, Control Center, Live Activities and backups.
    var key: String { syncID.isEmpty ? name : syncID }

    /// Its tt:// link, with the login.
    var link: String {
        var url = URLComponents()
        url.scheme = "tt"
        url.host = ipaddr
        let items = [("tcpport", String(tcpport)), ("udpport", String(udpport)), ("encrypted", encrypted ? "true" : "false"), ("username", username),
                     ("password", password), ("channel", channel), ("chanpasswd", chanpasswd)]
        url.queryItems = items.filter { !$0.1.isEmpty }.map { URLQueryItem(name: $0.0, value: $0.1) }
        // The others read + as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.string ?? ""
    }

    // MARK: The channel I was last in

    private var lastChannelKey: String { "lastChannel-\(key)" }
    var lastChannel: String? {
        get { UserDefaults.standard.string(forKey: lastChannelKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastChannelKey) }
    }
}
