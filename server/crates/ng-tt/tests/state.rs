//! A server as the Monitor sees it: every kind of line, and every event
//! that comes out (docs/spec.md "TeamTalk state and events").

use ng_tt::line::Line;
use ng_tt::state::{Event, MessageKind, ServerState, User, normalize_path};

fn feed(s: &mut ServerState, lines: &str) -> Vec<Event> {
    lines
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .flat_map(|l| s.apply(&Line::parse(l).unwrap()))
        .collect()
}

/// Logged in as user 3 ("Monitor"), with Alice (5) in Lobby, a Music
/// channel under Lobby, and the root.
fn logged_in() -> ServerState {
    let mut s = ServerState::default();
    let ev = feed(
        &mut s,
        r#"teamtalk userid=3 maxusers=1000 usertimeout=60 protocol="5.14"
        begin id=1
        accepted userid=3 nickname="Monitor" username="mon" usertype=1 userrights=259591
        serverupdate servername="Test" motd="Hello" version="5.22.0" usertimeout=60
        addchannel chanid=1 parentid=0 name="" topic=""
        addchannel chanid=2 parentid=1 name="Lobby" topic="Chat"
        addchannel chanid=3 parentid=2 name="Music" protected=1 operators=[5]
        loggedin userid=3 nickname="Monitor" username="mon"
        loggedin userid=5 nickname="Alice" username="alice" statusmode=0
        adduser userid=5 chanid=2 nickname="Alice"
        ok
        end id=1"#,
    );
    assert!(ev.is_empty(), "the login's listing isn't news: {ev:?}");
    s
}

#[test]
fn what_the_login_listed() {
    let s = logged_in();
    assert_eq!(s.me.user_id, 3);
    assert_eq!((s.me.user_type, s.me.user_rights), (1, 259591));
    assert_eq!(s.info.name, "Test");
    assert_eq!(s.info.motd, "Hello");
    assert_eq!((s.info.max_users, s.info.user_timeout), (1000, 60));
    assert_eq!(s.info.protocol, "5.14");
    assert_eq!(s.info.properties["servername"], "Test");
    assert_eq!(s.channels[&1].path, "/");
    assert_eq!(s.channels[&2].path, "/Lobby/");
    assert_eq!(s.channels[&3].path, "/Lobby/Music/");
    assert!(s.channels[&3].password_protected);
    assert_eq!(s.channels[&3].operators, vec![5]);
    assert_eq!(s.users[&5].channel_id, Some(2));
    assert!(!s.syncing);
    let snap = s.snapshot();
    assert_eq!(
        snap.channels.iter().map(|c| c.id).collect::<Vec<_>>(),
        [1, 2, 3],
        "by id"
    );
}

#[test]
fn logins_and_logouts_except_the_monitors_own() {
    let mut s = logged_in();
    let ev = feed(
        &mut s,
        "loggedin userid=7 nickname=\"Bob\" username=\"bob\" clientname=\"TeamTalk\" version=\"5.8\" usertype=1 statusmode=256 statusmsg=\"hi\" ipaddr=\"1.2.3.4\" packetprotocol=2",
    );
    let Event::LoggedIn { user } = &ev[0] else {
        panic!("{ev:?}")
    };
    assert_eq!(
        (user.nickname.as_str(), user.client_name.as_str(), user.version.as_str()),
        ("Bob", "TeamTalk", "5.8")
    );
    assert_eq!(
        (
            user.status_mode,
            user.status_msg.as_str(),
            user.ip_address.as_str(),
            user.packet_protocol
        ),
        (256, "hi", "1.2.3.4", 2)
    );
    assert!(
        feed(&mut s, "loggedin userid=3 nickname=\"Monitor\"").is_empty(),
        "not its own"
    );
    let ev = feed(&mut s, "loggedout userid=7");
    assert!(matches!(&ev[0], Event::LoggedOut { user } if user.username == "bob"));
    assert!(!s.users.contains_key(&7));
    // Someone it never saw: still an event, with what's known.
    let ev = feed(&mut s, "loggedout userid=99");
    assert!(matches!(&ev[0], Event::LoggedOut { user } if user.id == 99 && user.username.is_empty()));
    assert!(feed(&mut s, "loggedin").is_empty(), "without a userid: nothing");
}

#[test]
fn display_names() {
    let mut u = User {
        id: 4,
        ..Default::default()
    };
    assert_eq!(u.display_name(), "User 4");
    u.username = "bob".into();
    assert_eq!(u.display_name(), "bob");
    u.nickname = "   ".into();
    assert_eq!(u.display_name(), "bob", "a blank nickname doesn't count");
    u.nickname = "Bobby".into();
    assert_eq!(u.display_name(), "Bobby");
    assert_eq!(u.reference().nickname, "Bobby");
}

#[test]
fn joining_leaving_and_moving() {
    let mut s = logged_in();
    let ev = feed(&mut s, "adduser userid=5 chanid=3");
    assert!(matches!(&ev[0], Event::Joined { channel_id: 3, channel_path, .. } if channel_path == "/Lobby/Music/"));
    assert_eq!(s.users[&5].channel_id, Some(3));
    // Left a channel they're no longer in (moved already): their channel stays.
    let ev = feed(&mut s, "removeuser userid=5 chanid=2");
    assert!(matches!(&ev[0], Event::Left { channel_id: 2, .. }));
    assert_eq!(s.users[&5].channel_id, Some(3));
    let ev = feed(&mut s, "removeuser userid=5 chanid=3");
    assert!(matches!(&ev[0], Event::Left { channel_path, .. } if channel_path == "/Lobby/Music/"));
    assert_eq!(s.users[&5].channel_id, None);
    // Unknown people leaving: nothing.
    assert!(feed(&mut s, "removeuser userid=42 chanid=2").is_empty());
    // The monitor itself.
    let ev = feed(&mut s, "adduser userid=3 chanid=2");
    assert!(matches!(&ev[0], Event::Joined { user, .. } if user.id == 3));
    assert_eq!(s.me.channel_id, Some(2));
    feed(&mut s, "removeuser userid=3 chanid=2");
    assert_eq!(s.me.channel_id, None);
}

#[test]
fn updates_only_when_something_changed() {
    let mut s = logged_in();
    assert!(feed(&mut s, "updateuser userid=5 nickname=\"Alice\" chanid=2").is_empty());
    let ev = feed(&mut s, "updateuser userid=5 statusmsg=\"busy\"");
    assert!(matches!(&ev[0], Event::UserUpdated { user } if user.status_msg == "busy"));
    let ev = feed(&mut s, "updateuser userid=5 chanid=0");
    assert!(matches!(&ev[0], Event::UserUpdated { user } if user.channel_id.is_none()));
}

#[test]
fn channels_added_changed_and_removed() {
    let mut s = logged_in();
    let ev = feed(
        &mut s,
        "addchannel chanid=4 parentid=3 name=\"Jazz\" topic=\"t\" maxusers=10 type=4",
    );
    let Event::ChannelAdded { channel } = &ev[0] else {
        panic!()
    };
    assert_eq!(
        (channel.path.as_str(), channel.max_users, channel.channel_type),
        ("/Lobby/Music/Jazz/", 10, 4)
    );
    // Renaming a parent renames every path under it.
    let ev = feed(&mut s, "updatechannel chanid=2 name=\"Hall\"");
    assert!(matches!(&ev[0], Event::ChannelUpdated { channel } if channel.path == "/Hall/"));
    assert_eq!(s.channels[&4].path, "/Hall/Music/Jazz/");
    let ev = feed(&mut s, "removechannel chanid=4");
    assert!(
        matches!(&ev[0], Event::ChannelRemoved { channel_id: 4, channel_path } if channel_path == "/Hall/Music/Jazz/")
    );
    assert!(!s.channels.contains_key(&4));
    assert!(feed(&mut s, "removechannel").is_empty());
    assert!(
        feed(&mut s, "updatechannel name=\"x\"").is_empty(),
        "no chanid: nothing"
    );
}

#[test]
fn paths_by_name_without_case() {
    let s = logged_in();
    for p in ["/lobby/music/", "lobby/MUSIC", " /Lobby/Music ", "Lobby/Music/"] {
        assert_eq!(s.channel_by_path(p), Some(3), "{p}");
    }
    assert_eq!(s.channel_by_path("/"), Some(1));
    assert_eq!(s.channel_by_path(""), Some(1));
    assert_eq!(s.channel_by_path("/Nope/"), None);
    assert_eq!(normalize_path("  //a/b//  "), "/a/b/");
    assert_eq!(normalize_path("///"), "/");
    assert_eq!(s.channel_path(999), "/", "unknown: the root");
}

#[test]
fn a_parent_loop_doesnt_hang() {
    let mut s = logged_in();
    feed(
        &mut s,
        "addchannel chanid=10 parentid=11 name=\"A\"\naddchannel chanid=11 parentid=10 name=\"B\"",
    );
    let p = s.channel_path(10);
    assert!(p.len() < 400, "stops after 64 levels: {p}");
}

#[test]
fn the_monitors_own_channel() {
    let mut s = logged_in();
    let ev = feed(&mut s, "joined chanid=3 name=\"Music\" parentid=2");
    assert!(matches!(&ev[0], Event::MyChannel { channel_id: Some(3) }));
    assert_eq!(s.me.channel_id, Some(3));
    let ev = feed(&mut s, "left chanid=3");
    assert!(matches!(&ev[0], Event::MyChannel { channel_id: None }));
}

#[test]
fn kicks() {
    let mut s = logged_in();
    s.me.channel_id = Some(2);
    let ev = feed(&mut s, "kicked kickerid=5 chanid=2");
    assert!(matches!(&ev[0], Event::Kicked { by: Some(b), channel_id: Some(2) } if b.nickname == "Alice"));
    assert_eq!(s.me.channel_id, None);
    let ev = feed(&mut s, "kicked kickerid=0 chanid=0");
    assert!(matches!(
        &ev[0],
        Event::Kicked {
            by: None,
            channel_id: None
        }
    ));
    let ev = feed(&mut s, "kicked kickerid=77");
    assert!(matches!(&ev[0], Event::Kicked { by: Some(b), channel_id: None } if b.nickname == "User 77"));
}

#[test]
fn messages_of_every_kind() {
    let mut s = logged_in();
    s.me.channel_id = Some(2);
    let ev = feed(&mut s, "messagedeliver type=1 srcuserid=5 destuserid=3 content=\"hi\"");
    let Event::Message { message: m } = &ev[0] else {
        panic!()
    };
    assert_eq!(
        (m.kind, m.outgoing, m.intercepted, m.text.as_str()),
        (MessageKind::User, false, false, "hi")
    );
    assert_eq!(m.to.as_ref().unwrap().id, 3);
    // Someone else's private message, seen by an admin: intercepted.
    let ev = feed(
        &mut s,
        "messagedeliver type=1 srcuserid=5 destuserid=8 content=\"psst\"",
    );
    assert!(matches!(&ev[0], Event::Message { message } if message.intercepted));
    // The monitor's own.
    let ev = feed(
        &mut s,
        "messagedeliver type=1 srcuserid=3 destuserid=5 content=\"mine\"",
    );
    assert!(matches!(&ev[0], Event::Message { message } if message.outgoing && !message.intercepted));
    // Channel: its own channel, another (intercepted), and from itself elsewhere.
    let ev = feed(&mut s, "messagedeliver type=2 srcuserid=5 chanid=2 content=\"c\"");
    assert!(
        matches!(&ev[0], Event::Message { message } if message.kind == MessageKind::Channel && !message.intercepted && message.channel_path.as_deref() == Some("/Lobby/"))
    );
    let ev = feed(&mut s, "messagedeliver type=2 srcuserid=5 chanid=3 content=\"c\"");
    assert!(matches!(&ev[0], Event::Message { message } if message.intercepted));
    let ev = feed(&mut s, "messagedeliver type=2 srcuserid=3 chanid=3 content=\"c\"");
    assert!(matches!(&ev[0], Event::Message { message } if !message.intercepted));
    let ev = feed(&mut s, "messagedeliver type=3 srcuserid=5 content=\"all\"");
    assert!(
        matches!(&ev[0], Event::Message { message } if message.kind == MessageKind::Broadcast && message.to.is_none())
    );
    // Custom and unknown kinds: nothing.
    assert!(feed(&mut s, "messagedeliver type=4 srcuserid=5 content=\"x\"").is_empty());
    assert!(feed(&mut s, "messagedeliver type=9 srcuserid=5 content=\"x\"").is_empty());
    assert!(feed(&mut s, "messagedeliver srcuserid=5 content=\"x\"").is_empty());
    // A number as content is text.
    let ev = feed(&mut s, "messagedeliver type=3 srcuserid=5 content=42");
    assert!(matches!(&ev[0], Event::Message { message } if message.text == "42"));
}

#[test]
fn message_parts_are_joined_per_sender_and_target() {
    let mut s = logged_in();
    let ev = feed(
        &mut s,
        r#"messagedeliver type=1 srcuserid=5 destuserid=3 content="Hel" more=1
        messagedeliver type=3 srcuserid=5 content="Broad" more=1
        messagedeliver type=1 srcuserid=5 destuserid=3 content="lo " more=1
        messagedeliver type=3 srcuserid=5 content="cast" more=0
        messagedeliver type=1 srcuserid=5 destuserid=3 content="there""#,
    );
    let texts: Vec<String> = ev
        .iter()
        .map(|e| match e {
            Event::Message { message } => message.text.clone(),
            _ => panic!(),
        })
        .collect();
    assert_eq!(texts, ["Broadcast", "Hello there"]);
}

#[test]
fn unfinished_parts_go_when_the_sender_leaves() {
    let mut s = logged_in();
    feed(
        &mut s,
        "messagedeliver type=1 srcuserid=5 destuserid=3 content=\"lost\" more=1",
    );
    feed(&mut s, "loggedout userid=5");
    let ev = feed(
        &mut s,
        "loggedin userid=5 nickname=\"Alice\"\nmessagedeliver type=1 srcuserid=5 destuserid=3 content=\"fresh\"",
    );
    assert!(
        ev.iter()
            .any(|e| matches!(e, Event::Message { message } if message.text == "fresh"))
    );
}

#[test]
fn the_server_updating_itself() {
    let mut s = logged_in();
    let ev = feed(
        &mut s,
        "serverupdate servername=\"New\" maxusers=5 usertimeout=30 extra=\"x\" id=9",
    );
    let Event::ServerUpdated { info } = &ev[0] else {
        panic!()
    };
    assert_eq!((info.name.as_str(), info.max_users, info.user_timeout), ("New", 5, 30));
    assert_eq!(info.properties["extra"], "x");
    assert!(!info.properties.contains_key("id"), "a command id isn't a property");
}

#[test]
fn the_monitor_logged_out_clears_the_server() {
    let mut s = logged_in();
    assert!(feed(&mut s, "loggedout").is_empty());
    assert!(s.users.is_empty() && s.channels.is_empty());
    assert_eq!(s.me.channel_id, None);
}

#[test]
fn a_new_greeting_starts_over() {
    let mut s = logged_in();
    feed(&mut s, "teamtalk userid=9 usertimeout=20");
    assert!(s.users.is_empty() && s.channels.is_empty() && s.syncing);
    assert_eq!((s.me.user_id, s.info.user_timeout), (9, 20));
    // While syncing, nothing is news.
    assert!(feed(&mut s, "loggedin userid=5 nickname=\"Alice\"").is_empty());
    feed(&mut s, "ok");
    assert!(!feed(&mut s, "loggedin userid=6 nickname=\"Bob\"").is_empty());
    s.reset();
    assert!(s.users.is_empty() && !s.syncing);
}

#[test]
fn events_serialize_as_the_api_has_them() {
    let mut s = logged_in();
    let ev = feed(&mut s, "kicked kickerid=0 chanid=0");
    assert_eq!(
        serde_json::to_value(&ev[0]).unwrap(),
        serde_json::json!({ "type": "kicked" })
    );
    let ev = feed(&mut s, "left");
    assert_eq!(
        serde_json::to_value(&ev[0]).unwrap(),
        serde_json::json!({ "type": "my_channel" })
    );
    let user = serde_json::to_value(&s.users[&5]).unwrap();
    assert!(user.get("ip_address").is_none(), "an empty IP address is left out");
    assert_eq!(user["channel_id"], 2);
    let status = serde_json::to_value(ng_tt::state::ConnectionStatus::SteppedAside).unwrap();
    assert_eq!(status, "stepped_aside");
}
