# NG service: design

The owner's choices (2026-11-17/18) are in docs/plan.md. This is how the
rewrite meets them.

## Goals

- **Secure**: credentials and messages exposed to as few parties as
  possible; anyone who doesn't want to trust the main service can run their
  own Monitor without losing notifications.
- **Convenient**: a self-hosted Monitor is one command to install (a
  PowerShell or sh script from the internet, like AudioNet's) and one code
  typed into TeamTalk NG to pair. No port forwarding, domain or certificate.
- **The old app keeps working** against the main service, unchanged.
- **Tested to the edges**: the conformance suite (black box) plus unit,
  property and fuzz tests for every module.

## Pieces

One Rust workspace, two programs built from the same engine:

- **`ng-service`**: the main service on mad-gamer.com. The `/v1` API exactly
  as ngmon has it (docs/spec.md), NG Account, sync, the sound pack catalog,
  push (APNs, FCM), the hosted Monitor for people who don't run their own,
  and the **relay** for self-hosted ones.
- **`ng-monitor`**: the self-hosted Monitor. Only monitoring: TeamTalk
  sessions, events, conversations, credentials, quiet periods, the
  notifications' contents. It runs on Windows, macOS, Linux x64 and Linux
  ARM64, in the background (a Windows service or a task at sign-in, launchd,
  systemd). NG Account and sound packs stay on the main service.

Crates:
- `ng-tt`: the TeamTalk protocol (line format, sessions, server state,
  events). Pure Rust, no SDK, so it builds everywhere; fuzzed.
- `ng-store`: SQLite with numbered migrations (reads ngmon's schema as
  migration 0, so the live database moves over in place).
- `ng-monitor-core`: the Monitor engine (sessions, events, conversations,
  notifications, pause and quiet, sweeps), shared by both programs, with
  an injectable clock.
- `ng-push`: notification texts, sealing, APNs and FCM senders, the relay's
  push path.
- `ng-account`, `ng-sync`, `ng-packs`: the main service's NG Account,
  sync and catalog.
- `ng-relay`: pairing codes, SPAKE2 pairing, Noise IK sessions and the
  relay's frames (crates/ng-relay; 15 tests: forged, damaged, replayed and
  reordered messages, wrong codes, impostors, random input).
- `ng-service`, `ng-monitor`: the programs (HTTP API, WebSocket, commands,
  setup).

## The tunnel and pairing

The home Monitor connects **out** to the main service over a WebSocket
(`/v2/relay/monitor`), authenticated with its own key. A phone reaches it
through the main service (`/v2/relay/app/{monitor}`); the main service
only passes frames along. Inside, the phone and the Monitor talk over an
end-to-end encrypted channel the relay can't read or change.

- **Keys**: each Monitor and each app install has a long-term X25519 key
  pair (the app's in the Keychain; the Monitor's in its data folder, private
  to its user).
- **Pairing**: `ng-monitor` shows a short pairing code (and a link the
  iPhone can open). The app and the Monitor run a PAKE (SPAKE2) over the
  relay with that code, which proves both sides know it without the relay
  being able to guess it offline, then exchange their public keys under the
  shared secret. A code works once, for 10 minutes, and three wrong tries
  end it.
  The Monitor then answers `paired` and `{"monitor_id", "name"}`, the
  address the phone uses from then on (not secret: the session's handshake
  proves the Monitor's key, so a wrong address only fails).
- **Sessions**: Noise `IK` over the relay: the phone knows the Monitor's
  key from pairing; the Monitor learns the phone's in the first message and
  accepts it only if it's one it paired with (so one Monitor serves several
  phones). Forward secrecy, mutual authentication, and no way for the relay
  to read, change, replay or reorder messages, or to pretend to be either
  side. Messages of any size go as 64 KiB pieces.
- **Requests**: the same API as `/v1` (methods, paths, JSON bodies, status
  codes, and the WebSocket's messages) carried as framed messages inside the
  channel, so the app's Monitor screens work the same against the hosted or
  a home Monitor.
- **Notifications**: the home Monitor writes and seals each notification
  with the install's push key (as ngmon does), then asks the main service
  to deliver it: `{target, sealed payload}`. The main service sees which
  phone and when, never the text. Per-Monitor rate limits; a phone only
  accepts pushes from Monitors it paired with (the payload says which).

## Security of the main service

- Credentials sealed at rest (as now), and never in logs, exports or API
  replies.
- Strict limits on every input (sizes, rates, counts), timeouts everywhere,
  no unbounded queues.
- No outbound connections to private addresses from the hosted Monitor.
- `#![forbid(unsafe_code)]` everywhere; dependencies audited (cargo-deny).
- The fixed bugs in docs/old-bugs.md.

## Installing a self-hosted Monitor

- Windows: `irm https://…/install-monitor.ps1 | iex`. Mac and Linux:
  `curl -fsSL https://…/install-monitor.sh | sh`. The script downloads the
  latest release for the machine from TeamTalk NG's GitHub releases,
  checks its SHA-256 and signature, installs it for the current user,
  starts it in the background, and runs `ng-monitor setup`.
- `ng-monitor setup` connects to the main service, shows the pairing code,
  and says what to do: in TeamTalk NG, Settings → Monitor → Use my own
  Monitor, then type the code.
- The same script updates (when run again) or uninstalls (`-Uninstall` /
  `--uninstall`).

## The central service, slimmed down (decided 2026-11-18)

The owner ended the hosted Monitor and server sync, so the central service
holds nobody's TeamTalk credentials. It does three things only:

1. **Sound packs.** Accounts (email and password, as before) exist only to
   publish, update and withdraw packs; they survive reinstalling the app or
   a new device. Publishing is immediate (the owner can remove a pack). The
   public catalog is also written as static files (`[catalog] dir`, `url`):
   `packs.json` in the format TeamTalk NG has always read
   (`{"packs": [{id, name, author, description, version, download_url}]}`)
   and each pack's zip under `packs/`, named by a fingerprint of its sounds,
   for a plain web server at ttng-soundpacks.mad-gamer.com.
2. **The push gateway** for home Monitors: sealed notifications only.
3. **The relay** between phones and home Monitors (end to end encrypted).

The old hosted Monitor routes and `/v1/sync` answer 410 Gone with a plain
message (the old app shows it). `ng-service purge-hosted --yes` deletes
everything they kept (monitored servers and passwords, events,
conversations, push registrations, synced records, installs), keeping
accounts, their sessions and packs, and rewrites the database file so the
deleted data isn't left on disk. Server lists sync through iCloud instead.
The Monitor API itself lives on in `ng-monitor` (`api::monitor_router`),
reached only through the relay; its conformance tests remain the record of
the old service (run against the old binary).
