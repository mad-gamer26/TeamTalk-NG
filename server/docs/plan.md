# NG service: the rewrite of ngmon

The Monitor, NG Account (sign-up, sessions, email codes, sync), the sound
pack catalog and push notifications (APNs, FCM), rewritten with tests that
cover every edge case. Started 2026-11-17.

## Decisions (the owner's, 2026-11-17)

- **The old app keeps working.** The old TeamTalk NG apps (iPhone, Android)
  call 28 of ngmon's 39 routes. The new service answers that API (`/v1`)
  exactly as ngmon does: the same paths, JSON fields, status codes and error
  texts. It stays until the new app is in the stores.
- **Every piece of live data moves over**: devices, Monitor servers,
  conversations and messages, events, NG Accounts and sessions, sync records,
  sound packs and their files, push registrations. The migration runs on a
  copy of the live database first.
- **Self-hosting with a push relay.** Anyone can run their own service. Its
  notifications reach phones through the main service, sealed with a key
  only the phone has, so the main service never sees their credentials or
  messages.
- **Self-hosting** (2026-11-18): the app reaches a home Monitor through a
  tunnel via the main service, end-to-end encrypted between phone and
  Monitor. A home Monitor does monitoring only (NG Account and the sound
  pack catalog stay central). It runs on Windows, Mac, Linux x64 and
  Linux ARM, installed by a PowerShell or sh script from the internet. The
  code and releases live in TeamTalk NG's GitHub repo (pushing needs the
  owner's go-ahead). See docs/design.md.
- **Rollout side by side.** The new service runs on its own subdomain (the
  DNS and nginx changes are asked for first), TeamTalk NG on the owner's
  phone uses it, and then it takes over ttmonitor.mad-gamer.com. The old
  binary, database and key stay for rollback.

## How it's tested

1. **Conformance suite (black box).** Every route, through HTTP and the
   WebSocket, with every field, limit and error. It runs against any build
   (`NG_BIN`) and is made to pass on the *old* ngmon first, so it records how
   ngmon really behaves. The new service must then pass it unchanged.
2. **Unit and property tests** for each module: the sync merge (property
   tests over random histories on several devices), the TeamTalk protocol
   parser (fuzzed), push sealing, pack versions, rate limits, expiry sweeps.
3. **Controlled time.** A clock the tests move: codes and sessions
   expiring, pauses and quiet periods running out, dormant sign-ups, phone
   checks, the outage notice after a minute.
4. **Real and fake peers.** A real tt5srv (several, with different
   rights, one-login accounts, bans, disconnects); fake APNs and FCM
   endpoints that record pushes and answer with errors (410, 400, 429, 5xx,
   timeouts); an outbox for mail; a fake relay.
5. **Migration** from a copy of the live database, compared field by
   field, then the conformance suite run on the migrated data.
6. **Load and failure**: hundreds of monitored servers, servers that hang,
   reconnect storms, a full disk, restarts in the middle of a sync.

## Order of work

1. Inventory: docs/spec.md, every route, record, rule and background job of
   ngmon (from its source and by running it).
2. Conformance suite against the old ngmon.
3. The new service, module by module, each with its tests: storage and
   migrations; NG Account; sync; packs and catalog; push (APNs, FCM, relay);
   Monitor (TeamTalk sessions, events, conversations, admin, pause and
   quiet); the API and WebSocket; admin commands.
4. Self-hosting and the relay.
5. Migration tool, rehearsed on a copy of live data.
6. Side by side on a new subdomain; the owner's phone uses it.
7. Switch ttmonitor.mad-gamer.com; keep the old one for rollback.

## Home Monitor choices (the owner's, 2026-11-18)

- Windows: a Windows service (always running; the install script asks for
  administrator permission once). Mac: launchd; Linux: systemd.
- TeamTalk NG uses one Monitor or the other: TeamTalk NG's (hosted) or my
  own, chosen in Settings → Monitor.
- A home Monitor may watch servers on the local network (private
  addresses); the hosted one still refuses them.
- Each phone or iPad pairs with its own code (its own key; removable alone).
