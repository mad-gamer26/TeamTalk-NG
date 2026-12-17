# Legacy interface on the clean rewrite — reskin map

**Branch:** `rewrite-oldui` (from `rewrite-archive`, the pre-2026-12-03 rewrite).
`main` is untouched (the original UIKit app, the shipping line).

**Goal:** keep this branch's clean architecture — the Rust core (`crates/ttng-core`,
`ttng-ffi`, `ttng-sys`) + **SwiftUI** apps calling it — and reskin the SwiftUI so the
interface matches the **old iTeamTalk app people like**. Code stays original SwiftUI
(not BearWare's licensed UIKit source). The same core makes Windows/Mac/Android thin UIs.

## Old interface navigation model (what we reproduce)

- **Not connected:** a server list to connect — `ServerListViewController` (list),
  `ServerDetailViewController` (add/edit a server), `PublicServerViewController`
  (public server list), `WebLoginViewController` (web/OAuth login).
- **Connected:** `MainTabBarController` is the shell:
  - **Top:** a scrollable **"Connected Servers" tab bar** — one tab per connected
    server; you can be on several servers and switch between them.
  - **Bottom tab bar (per selected server):** **Channels** (the channel tree),
    **Chat** (channel text messages), **Settings** (preferences).
  - **Pushed detail screens:** channel detail, user detail, admin tools, sound
    events, sound devices, audio codec, text-to-speech, etc.
- **This tab shell is the signature of the old UI and does NOT exist in the rewrite**
  (rewrite is `NavigationStack`-only, no `TabView`). **Building it is the central task.**

## Screen-by-screen map (old UIKit  →  rewrite SwiftUI)

| Old screen (main, UIKit) | Rewrite view(s) (rewrite-oldui, SwiftUI) | Reskin work |
| --- | --- | --- |
| **Nav shell** `MainTabBarController` (top server-tabs + bottom Channels/Chat/Settings) | — (rewrite has no TabView) | **BUILD**: SwiftUI shell = `TabView` (Channels/Chat/Settings) + custom top connected-server tab bar, multi-server, over the rewrite `AppModel` |
| Server list `ServerListViewController` | `ServerListView` (393) + `HostsViews` | Reshape to old list layout/flow |
| Add/edit server `ServerDetailViewController` | `HostsViews` (host editor) | Match old server-detail form |
| Public servers `PublicServerViewController` | `PublicServersView` (in `HelpViews`) | Match |
| Web login `WebLoginViewController` | (none obvious) | **Check** — may need to add |
| Channel tree `ChannelListViewController` (1706) | `ServerView` (1298, holds the channel list) | Match old channel-tree layout + VoiceOver |
| Channel detail `ChannelDetailViewController` | `ChannelEditor`, `ChannelModerationViews` | Match |
| Chat `TextMessageViewController` | chat portion of `ServerView` / `ChatTemplates` | Match old chat screen |
| User detail `UserDetailViewController` | `PersonView` | Match |
| Preferences `PreferencesViewController` | `PreferencesViews` | Match old settings layout + sub-screens |
| Sound events `SoundEventsViewController` (1309) | `SoundsView`, `SoundPackViews` | Match + see sound-logic task below |
| Sound devices `SoundDevicesViewController` | `SoundSettingsView` | Match |
| Audio codec `AudioCodecViewController` | (in `ServerView`/channel editor?) | **Check** |
| Text-to-speech `TextToSpeechViewController`, `SpeechListViewController` | (none obvious) | **Check** — may need to add |
| Admin tools `AdminToolsViewController` (1346) | `AdminViews`, `ServerAdminViews` | Match |
| NG account `NGAccountViewController` | `NGAccountView` | Match |
| Monitor (List/Session/Settings) | `MonitorViews` | Match |
| Audio file streaming (in `MainTabBarController`) | `AudioNetViews`? / RecordingsView | **Check** |

Legend: **BUILD** = new work; **Match** = rewrite view exists, restyle to old layout;
**Check** = verify the rewrite has an equivalent, add if missing.

## The one big structural task

Build a SwiftUI navigation shell that reproduces the old layout: a `TabView`
(Channels / Chat / Settings) plus a custom top connected-server tab bar (multi-server),
driven by the rewrite's `AppModel`. The rewrite's existing screens become the content
of these tabs, restyled to the old app's look, flow and VoiceOver behavior.

## Sound logic (folds in here)

Align the core's sound events with **qtTeamTalk's** desktop logic (when each event
fires + defaults). The event set already exists (old app `UtilSound.swift` `Sounds`
enum: voice activation `voiceact_on/off`, `vox_enable/disable`, transmit
`vox_me_enable`, join/leave `newuser/removeuser`, login `logged_on`, etc.). Needs the
qtTeamTalk Qt-client source as the reference.

## Next steps (order)

1. Restore + build this branch on the Mac (Rust core + SwiftUI) → working baseline.
2. Build the nav shell (the BUILD row).
3. Reskin screens top-down (server list → channels → chat → settings → details).
4. Align sound logic with qtTeamTalk.
5. Keep Android/Windows/Mac as thin UIs over the same core.
