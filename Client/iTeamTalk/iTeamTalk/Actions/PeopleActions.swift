/*
 * What the buttons for people do. The screens and the tests
 * (iTeamTalkTests) call the same functions; each returns the commands sent
 * to the server, whose answers arrive as events.
 */

import Foundation

enum PeopleActions {
    static func move(_ users: [INT32], to channel: INT32, _ tt: UnsafeMutableRawPointer? = ttInst) -> [INT32] {
        users.map { TT_DoMoveUser(tt, $0, channel) }
    }
}
