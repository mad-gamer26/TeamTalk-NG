# TeamTalk NG

TeamTalk NG is an iPhone and Android client for [TeamTalk 5](https://bearware.dk)
voice and text chat servers, built on BearWare.dk's TeamTalk 5 clients and SDK.
It adds an accessible, VoiceOver- and TalkBack-first interface, sound packs,
AudioNet audio, and **TeamTalk NG Monitor**: a service that stays logged in to your
servers while the app is closed and sends push notifications for logins,
logouts and private messages, which you can answer from the notification.

| Folder | What it is |
|---|---|
| `Client/iTeamTalk/` | The iPhone app (`project.yml`), its notification service extension, Control Center controls, Live Activities and tests |
| `Client/Android/` | The Android app. See [Client/Android/README.md](Client/Android/README.md) |
| `Client/iTeamTalk/iTeamTalk/Monitor/` | The app's side of TeamTalk NG Monitor |
| `Client/iTeamTalk/AudioNet/` | AudioNet's Swift interface, and the script that builds its engine |
| `Client/iTeamTalk/OwnMonitor/` | The library that talks to your own Monitor and writes MP3 recordings (Rust) |
| `Monitor/` | `ngmon`, the Monitor service (Rust). See [Monitor/README.md](Monitor/README.md) |

## Building the app

The app needs the **TeamTalk 5 SDK for iOS** from
[bearware.dk](https://bearware.dk), which is not included here. Put its
`TeamTalk.h` and `libTeamTalk5.a` in `Library/TeamTalk_DLL/` at the top of
this repository:

```
Library/TeamTalk_DLL/TeamTalk.h
Library/TeamTalk_DLL/libTeamTalk5.a
```

The library must be built with FFmpeg (BearWare's own option), or audio files
and AudioNet can't be sent to a channel. No changes to it are needed.

For the Simulator, put its library in `Library/TeamTalk_DLL/Simulator/`.

Then, with Rust and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
installed:

```sh
cd Client/iTeamTalk
AudioNet/build-audionet-core.sh /path/to/AudioNet
OwnMonitor/build.sh
xcodegen generate
```

Open `iTeamTalk.xcodeproj`, choose your own development team and bundle IDs
(the app, `iTeamTalkNotifications` and `iTeamTalkControls`, plus the app
group), and build. MP3 recording uses LAME, which is under the LGPL.

`scripts/test-ios.sh` tests what the app's buttons do, in the Simulator,
against a throwaway TeamTalk server. The sound pack, account and Monitor tests
also need TeamTalk NG's service (`TTNG_SERVICE_BIN`), and are skipped without it.

Push notifications from the Monitor need your own APNs key and Monitor
deployment; the app points at the service in `MonitorService.baseURL`
(`Client/iTeamTalk/iTeamTalk/Monitor/MonitorClient.swift`).

## Building the Android app

See [Client/Android/README.md](Client/Android/README.md). It uses TeamTalk 5.22a
for Android, built with this project's changes, which is not included here either.

## Building the Monitor service

```sh
cd Monitor
cargo build --release
cargo test
```

[Monitor/README.md](Monitor/README.md) covers its settings, API, tests
against a real TeamTalk server, and deploying it.

## License

Files with the BearWare.dk copyright header are BearWare.dk's and remain
under the TeamTalk 5 SDK License Agreement ([License.txt](License.txt)).
Everything else is under the MIT license. See [LICENSE](LICENSE).
