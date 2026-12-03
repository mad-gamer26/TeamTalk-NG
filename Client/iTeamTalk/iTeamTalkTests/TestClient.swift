import XCTest
@testable import TeamTalk_NG

/// Someone logged in to the throwaway server (scripts/test-ios.sh starts it).
/// Tests pass its `tt` to the functions the app's buttons call.
final class TestClient {
    let tt: UnsafeMutableRawPointer
    private var seen = [TTMessage]()

    struct Failed: Error, CustomStringConvertible { let description: String }

    static var port: INT32 {
        INT32(ProcessInfo.processInfo.environment["TTNG_PORT"] ?? "") ?? 0
    }

    /// Logs in (with "<name>-pw") and joins the root channel.
    init(_ name: String, join: Bool = true) throws {
        guard Self.port > 0 else { throw XCTSkip("No test server: run scripts/test-ios.sh") }
        tt = TT_InitTeamTalkPoll()!
        guard TT_Connect(tt, "127.0.0.1", Self.port, Self.port, 0, 0, FALSE) != FALSE else { throw Failed(description: "can't connect") }
        try wait("a connection") { $0.nClientEvent == CLIENTEVENT_CON_SUCCESS }
        try done(TT_DoLogin(tt, name, name, name + "-pw"))
        if join { try done(TT_DoJoinChannelByID(tt, TT_GetRootChannelID(tt), "")) }
    }

    deinit {
        TT_Disconnect(tt)
        TT_CloseTeamTalk(tt)
    }

    var id: INT32 { TT_GetMyUserID(tt) }
    var channel: INT32 { TT_GetMyChannelID(tt) }

    func user(_ id: INT32) -> User {
        var u = User()
        TT_GetUser(tt, id, &u)
        return u
    }

    private func pump(_ ms: INT32) {
        var m = TTMessage(), wait = ms
        if TT_GetMessage(tt, &m, &wait) != FALSE { seen.append(m) }
    }

    /// Waits for an event, and takes it out of those seen.
    @discardableResult
    func wait(_ what: String, seconds: Double = 5, _ match: (TTMessage) -> Bool) throws -> TTMessage {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let i = seen.firstIndex(where: match) { return seen.remove(at: i) }
            pump(50)
        } while Date() < end
        throw Failed(description: "timed out waiting for \(what)")
    }

    /// Waits until something is so.
    func until(_ what: String, seconds: Double = 5, _ so: () -> Bool) throws {
        let end = Date().addingTimeInterval(seconds)
        while !so() {
            if Date() > end { throw Failed(description: "timed out waiting until \(what)") }
            pump(20)
        }
    }

    /// Waits for the server to accept a command; throws what it said if it didn't.
    func done(_ command: INT32) throws {
        guard command > 0 else { throw Failed(description: "the command wasn't sent") }
        var m = try wait("the server's answer") {
            $0.nSource == command && ($0.nClientEvent == CLIENTEVENT_CMD_SUCCESS || $0.nClientEvent == CLIENTEVENT_CMD_ERROR)
        }
        if m.nClientEvent == CLIENTEVENT_CMD_ERROR {
            throw Failed(description: getClientErrorMsg(getClientErrorMsg(&m).pointee, strprop: ERRMESSAGE))
        }
    }

    /// A new temporary channel under the root, which this person joins.
    func makeChannel(_ name: String) throws -> INT32 {
        var c = Channel()
        c.nParentID = TT_GetRootChannelID(tt)
        c.nMaxUsers = 100
        c.audiocodec = newAudioCodec(DEFAULT_AUDIOCODEC)
        setChannelString(NAME, &c, name)
        try done(TT_DoJoinChannel(tt, &c))
        return channel
    }
}
