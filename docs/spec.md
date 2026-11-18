# ngmon as it is: the contract the rewrite keeps

Taken from ngmon's source (~/ngmon/src-build, 2026-11-17) and checked by
running it (the conformance suite). The new service must behave the same on
every point marked here, unless docs/plan.md says otherwise.

Errors are JSON `{"error": "<text>"}` with the status given (see api.rs
ApiError; texts are what the apps show, so they're part of the contract).

## NG Account API (account_api.rs)

Auth: `Authorization: Bearer <token>` of an NG Account session. Missing
token: 401 "Sign in to your NG Account". Unknown or ended token: 401 "You're
signed out of your NG Account. Sign in again." Routes marked *open* need no
token; *maybe* routes use a token when given, ignoring a bad one.

Install fields (flattened into verify, signin, reset): `install_id`
(characters other than ASCII letters, digits and `-` dropped; at most 64;
empty becomes "unknown"), `device_name` (trimmed, at most 100 characters;
empty becomes "iPhone"), `claim_token` (optional: the Monitor sign-up this
install had before NG Account, to merge into the account).

Signed-in reply: `{token, session_id, account, device_id, push_key}`.

| Route | Auth | Body / query | Reply |
|---|---|---|---|
| POST /v1/account/signup | open | `{email, password}` | 202, empty; mails a code (rate limited per address) |
| POST /v1/account/verify | open | `{email, code}` + install | signed-in reply |
| POST /v1/account/signin | open | `{email, password}` + install | signed-in reply |
| POST /v1/account/forgot | open | `{email}` | 202 (same for unknown emails) |
| POST /v1/account/reset | open | `{email, code, password}` + install | signed-in reply |
| GET /v1/account | token | | `{account, session_id, device_id, sync_rev, packs: {used_bytes, limit_bytes}}` |
| POST /v1/account/password | token | `{current, new}` | 204 |
| POST /v1/account/signout | token | | 204 (ends this session) |
| POST /v1/account/release-monitors | token | | `{token, device_id, push_key, name}`: the account's monitors move to a new own sign-up kept by the app; `name` is the service's name |
| POST /v1/account/delete | token | `{password}` | 204; then unused pack files are cleared |
| GET /v1/account/sessions | token | | `{sessions: [Session + current: bool]}` |
| DELETE /v1/account/sessions/{id} | token | | 204 |
| GET /v1/account/export | token | | the JSON below, `Content-Disposition: attachment; filename="NG Account.json"` |
| GET /v1/sync?since=N | token | since (default 0, negative as 0) | `{rev, reset, records}`; `reset` true when since > rev (all records sent again) |
| POST /v1/sync | token | `{changes: [Change]}` at most 500 (400 "Send at most 500 changes at a time"); body up to 8 MiB | the apply result (`applied`, `rev`, …); when anything applied, other installs are told (sync_changed with this install excluded) |
| GET /v1/packs | token | | `{packs, used_bytes, limit_bytes}` |
| POST /v1/packs | token | `{local_id, name}`: local_id trimmed, at most 100 chars; empty: 400 "Say which of your packs this is" | the pack (made or the existing one for that local_id) |
| PATCH /v1/packs/{id} | token | PackChange | the pack; installs told |
| DELETE /v1/packs/{id} | token | | 204; unused files cleared; installs told |
| PUT /v1/packs/{id}/files/{name} | token | the bytes, up to 26 MiB | the pack; installs told |
| DELETE /v1/packs/{id}/files/{name} | token | | the pack; unused files cleared; installs told |
| GET /v1/packs/{id}/files/{name} | maybe | | the bytes; Content-Type by extension (wav audio/wav, mp3 audio/mpeg, caf audio/x-caf, aiff/aif audio/aiff, m4a audio/mp4, aac audio/aac, else application/octet-stream); `Cache-Control: private, max-age=3600` |
| GET /v1/packs/{id}/pack.zip | maybe | | zip of the sounds; file name = pack name with only alphanumerics, space, `-`, `_` kept (empty: "Sound Pack"), `.zip` |
| GET /v1/catalog?q=&sort= | open | sort `popular` or anything else (= new) | `{packs: [{id, name, author, description, version, official, installs, updated, size, files, download_path: "/v1/packs/{id}/pack.zip"}]}` |
| POST /v1/catalog/{id}/installed | open | | 204; counted once per client address |
| POST /v1/catalog/{id}/report | token | `{reason}` | 204 |

Export: `{exported (ms), account, devices (the sessions), monitored_servers
(the device's servers), synced (all sync records, with password, chanpasswd
and certprivkeydata removed from each record's data), sound_packs, note:
"Passwords are left out of this file."}`.

## Errors (api.rs)

`HubError` → status: NotFound 404, Invalid 400, Refused 409, Unauthorized
401, TooMany 429, Unavailable 503, TeamTalk command refused by the server
(`Command::Server`) 422, other command failures (not connected, timed out)
503, Internal 500 with "Something went wrong in the monitor" (the detail
only logged). Body `{"error": text}`. JSON bodies that don't parse: axum's
own 400/415/422 replies (check in the conformance suite).

Client address (rate limits, install counts): the `X-Real-IP` header when
the peer is loopback (behind nginx), else the peer's IP.

## NG Account rules (accounts.rs)

- **Tables**: accounts (id, email unique, password_hash argon2, owner →
  devices.id, created, failed_logins, locked_until); sessions (id, account,
  token_hash unique, install_id, name, created, last_seen); email_codes
  (email+purpose key, code_hash = hash("email\ncode"), password_hash for a
  sign-up, expires, attempts).
- **Email**: trimmed, lower case; at most 254 bytes; no whitespace; one
  `@` split with a non-empty user part and a domain containing `.`, not
  starting or ending with `.`. Otherwise 400 "Enter your email address,
  like name@example.com".
- **Password**: 8 to 200 characters (chars, not bytes). Under 8: 400
  "Choose a password of at least 8 characters"; over 200: 400 "That password
  is too long". Argon2 default parameters, random 16-byte salt.
- **Codes**: 6 digits, zero padded; 15 minutes; 5 wrong tries, then
  gone. One code per email and purpose (a new one replaces the old).
  The typed code is trimmed. Missing, expired or used up: 401 "That code has
  expired. Ask for a new one." (and the code is deleted). Wrong: 401 "That
  code is not right. Check the email and try again." (attempt counted). A
  right one is used up.
- **Rate limits** (sliding hour, in memory, so lost on restart): codes 20
  per client address and 5 per email; failed sign-ins 50 per address. Over:
  429 "Too many codes asked for. Wait a while, then try again." or "Too many
  tries. Wait a while, then try again.".
- **Mail off** (`mail.mode = none`): signup and forgot give 503 "NG
  Accounts are not available on this monitor yet". A send failure deletes
  the code: 503 "The email could not be sent. Check the address, or try
  again later.".
- **Sign up**: email and password checked; an existing account: 409
  "There's already an NG Account with that email. Sign in instead, or reset
  its password."; the password is hashed now and kept with the code.
- **Verify**: the code checked first; then, if the account exists by now:
  409 "There's already an NG Account with that email. Sign in instead.".
  The owner sign-up is the claimable one (below) or a new device named "NG
  Account {email}" with a random push key, default prefs and an unusable
  token. Then a session starts; the hub reconciles.
- **Sign in**: unknown email: 401 "That email and password don't match an
  NG Account" (counts toward the address limit, checked *before* answering:
  over it, 429). Locked: 429 "Too many wrong passwords. Wait 15 minutes, or
  reset your password." Wrong password: failed_logins + 1; at 10, locked for
  15 minutes and the count reset; the address limit is checked; 401. Right:
  failures reset, the install's claim merged in, a session started.
- **Forgot**: mail must be on; email checked; an unknown email still counts
  against the limits and answers 202 like a real one.
- **Reset**: password checked and hashed first, then the code; no account:
  404 "There's no NG Account with that email". Sets the password (clearing
  failures and lock), ends **every** session, merges the claim, starts a
  session.
- **Change password**: new checked; wrong current: 409 "Your current
  password isn't right" (not 401: the apps treat 401 as signed out). Ends
  every other session.
- **Account gone** (a token whose account was deleted): 401 "That NG
  Account no longer exists".
- **Sessions**: one per install per account (signing in again replaces
  it). Token: 32 random bytes, base64url without padding; only its hash is
  stored. Listed newest last_seen first. Ending one deletes the install's
  push target on the account's owner device. Ending an unknown one: 404
  "That device is already signed out". Sessions unused for 400 days are
  ended by the sweep; expired codes are deleted by it.
- **Delete account**: wrong password: 409 "That password isn't right".
  Removes sync records, private packs (public ones stay, without an owner),
  sessions, codes for the email, push targets of the owner, the account, and
  the owner device (with its monitors). Then unused pack files are cleared.
- **Release monitors**: a new device "Monitors from {email}" with a new
  token and push key and the owner's prefs; all the owner's servers move to
  it. Reply has the token, the device ID, the push key (base64) and the
  service's name.
- **Claim**: an install's `claim_token` names a device by its token hash;
  it's claimable unless it already owns an account. Sign-in and reset merge
  it into the account's owner (merge_devices). Verify uses it as the owner.
- **Starting a session** wakes the owner device (it stops being dormant)
  and returns the push key base64 (standard, with padding).

## Monitor API (api.rs)

All requests: body limit 64 KiB (except sync 8 MiB and pack files 26
MiB). Auth (`Authed`): `Authorization: Bearer` with either an NG Account
session token (the device is the account's owner) or a device's own token
(sign-up without NG Account). Missing: 401 "This device is not paired with
the monitor"; unknown: 401 "This device is no longer paired with the
monitor". Using a token touches last_seen (at most once a minute) and wakes
a dormant device (its servers are monitored again).

Servers belong to a device; another device's server answers 404 "No such
server" (the same as a missing one).

| Route | Body / query | Reply |
|---|---|---|
| GET /v1/info | open | `{service: "ngmon", name, version (crate version), api: 1}` |
| POST /v1/register | open; `{device_name}` | `{device_id, token, push_key, name, api: 1}`; rate limited per address (`limits.registrations_per_address_per_hour`): 429 with the refusal text |
| GET /v1/me | | the Device JSON |
| PATCH /v1/me | `{name}` (trimmed) | 204 |
| DELETE /v1/me | | 204: an account's owner device only loses its servers; a plain device is removed with everything |
| PUT /v1/me/push | `{apns_token?, fcm_token?, sandbox, app_ref, install_id, topic}` | 204 (see Push registration) |
| POST /v1/me/merge | `{token}` (trimmed) of another sign-up | 204: folds it into this one |
| GET /v1/me/prefs | | Prefs |
| PUT /v1/me/prefs | Prefs | the Prefs |
| GET /v1/servers | | `{servers: [ServerSummary], seq: last event seq}` |
| POST /v1/servers | ServerInput | 201 `{id}` |
| GET /v1/servers/{id} | | the server's view (state: channels, users, me…) |
| GET /v1/servers/{id}/config | | ServerConfig without passwords |
| PUT /v1/servers/{id} | ServerInput | 204; empty `password` and `channel_password` keep the stored ones |
| DELETE /v1/servers/{id} | | 204 |
| POST /v1/servers/{id}/messages | MessageTarget (flattened) + `text` | 204 |
| POST /v1/servers/{id}/actions | Action | 204 |
| POST /v1/servers/{id}/pause | `{minutes}` (default 720; clamped 1 to 720): the monitor logs out for that long. With `install_id` (non-empty) + `seconds` (default 120, clamped 30 s to 12 h): that install gets no pushes about the server, the monitor stays (see Quiet) | 204 |
| DELETE /v1/servers/{id}/pause | `?install_id=` ends that install's quiet; without it, ends the pause | 204 |
| POST /v1/servers/{id}/admin | `{command, params: {}}` | `{lines}`: the TeamTalk reply lines |
| GET /v1/conversations | `?server_id=` | `{conversations}` |
| GET /v1/servers/{id}/conversations/{c}/messages | `?before=&limit=` (default 100, clamped 1 to 500) | `{conversation, messages, seq}` (seq: every event up to it is in the history) |
| DELETE /v1/servers/{id}/conversations/{c} | | 204 |
| POST /v1/servers/{id}/conversations/{c}/read | | 204 |
| GET /v1/events | `?since=&server_id=&limit=` (default 200, clamped 1 to 1000) | `{events, last_seq, gap}`; without since: the most recent; gap true when since > 0 and since + 1 < the oldest kept seq |
| GET /v1/ws | `?since=` | WebSocket (below) |

A conversation of another server: 404 "No such conversation".

ServerInput: name (required), host (required, trimmed), tcp_port (default
10333), encrypted, nickname, username, password, status_msg, status_mode
(only the gender bits kept: GENDER_BITS), channel, channel_password, enabled
(default true).

### WebSocket /v1/ws

Server → client JSON messages:
- `{"type":"reset","seq":last}`: when since > last (the log was started
  over), when since is older than the oldest kept event (since > 0 and since
  + 1 < first), or when more than 2000 were missed; and when the live stream
  lagged.
- `{"type":"event","event":E}`: missed events first (batches of 500,
  this device's servers only), then live ones with seq > last; events of
  other devices' servers are skipped.
- `{"type":"ready","seq":last}` once caught up.
- `{"type":"sync","rev":r}`: only when the socket was opened with an NG
  Account session token, for changes by another install of the same owner;
  rev 0 when sync notices were missed.
- `{"type":"pong","seq":last}`: answering any text message containing
  `"ping"`.
- WebSocket Ping frames every 25 s.
Other client messages are ignored; a closed socket ends it.

### Sync notices

`sync_changed(owner, rev, from_install)`: a broadcast for open sockets,
and a silent push `{"aps": {content-available}, "ttng": {"sync": rev}}` to
every push target of the owner except from_install. Rev 0 is sent for pack
changes.

### Phone checks

Once a day per push target (PHONE_CHECK_EVERY_MS), a background push;
Apple's "unregistered" marks the target gone.

## Storage (store.rs) and its rules

SQLite, WAL, `secure_delete=ON`, busy timeout 5 s. AUTOINCREMENT ids:
removed servers and devices' ids are never reused. The migration must read
every column below (columns were added over time; the old ones still
exist: devices.apns_token, apns_sandbox, app_ref).

- **meta** (key, value): `servers_version`, raised on every change to
  servers or devices that the running monitor must notice (also changes
  made from the command line).
- **servers**: id, name, host, tcp_port, encrypted, nickname, username,
  password, status_msg, channel, channel_password, enabled, owner,
  status_mode. Passwords stored sealed: `"sealed:" + base64(nonce12 ‖
  ChaCha20-Poly1305(ciphertext ‖ tag))` with the key from secret.key; old
  plain ones are sealed at start (then VACUUM). A wrong key reads as "".
  Never sent to apps (`password`, `channel_password` skipped when
  serialized).
- **devices** ("sign-ups"): id, name, token_hash unique, push_key (32
  bytes), prefs (JSON), created, last_seen, dormant_since, (old:
  apns_token, apns_sandbox, app_ref). JSON: `{id, name, has_push, prefs,
  created, last_seen, dormant}`.
- **push_targets**: id, device_id, install_id, app_ref, apns_token (the
  FCM token when android), sandbox, updated, gone_at, checked, android,
  topic; unique (device_id, install_id). Registering a token deletes any
  other row holding the same token. Old per-device tokens were moved here.
- **events**: seq (given by the hub, increasing), server_id, time, event
  (JSON). Kept: the newest 5000 per server, trimmed when seq % 200 == 0.
  Events whose JSON no longer parses are skipped when read.
- **conversations**: id, server_id, user_id, nickname, username, started,
  active. **messages**: id, conversation_id, server_id, outgoing, text,
  time, read (outgoing ones are read).

Conversation rules: one active conversation per (server, user ID, same
username). A message from a user ID whose active conversation has another
username (the ID was given out again) ends that one and starts a new one.
A logout ends it. After the monitor logs in again, active conversations
whose (user ID, username) isn't present end. Only conversations with at
least one message are listed, newest message first, with last_text,
last_time, last_outgoing and unread (count of unread). Messages page by
id: `before` (exclusive), newest `limit`, returned oldest first. Deleting
removes it and its messages; a later message starts a new one. mark_read
marks all read.

Event reads: `events_since(since)` ascending, owner's servers only (a
server's events go when it's removed). Recent: the newest `limit`, returned
oldest first.

**Merging sign-ups** (merge_devices into ← from): servers move, push
targets of an install known to both keep `from`'s (into's deleted), the
rest move; `from` is deleted; into's last_seen = max(last_seen, now) and it
wakes.

**Sweep** (hourly): codes expired, idle sessions ended (see NG Account);
devices not seen for 180 days deleted with everything (never an account's
owner); devices not seen for 14 days go dormant, or after 1 day when they
have push targets and every one is gone (uninstalled). Dormant devices'
servers aren't monitored until the app is back (any authenticated request
wakes it).

## Monitor engine (hub.rs)

**Registering**: per client address, `limits.registrations_per_address_per_hour`
(live: 20); over: 429 "Too many new sign-ups from your network; try again
later". Name trimmed, 100 chars, empty → "iPhone". Token 32 random bytes
base64url; push key 32 random bytes (sent base64 standard); default
Prefs. Token stored as sha256 hex (`hash`).

**Merge** (POST /v1/me/merge): an unknown token: 404 "That sign-up does not
exist (it may be merged already)"; its own token: nothing; else
merge_devices then reconcile.

**Validation of a server** (add and update): host trimmed and non-empty
(400 "The server address is missing"); tcp_port non-zero (400 "The TCP
port is missing"); name ≤ 100 chars, host ≤ 255 bytes, nickname ≤ 100
chars (400 "A setting is too long"); the host must resolve and, unless
`allow_private_hosts`, not be a private, loopback or local address (400
with the resolver's or the check's text; see tt/conn.rs resolve).
Add: at most `limits.servers_per_device` per device (409 "You can monitor
up to N servers"), `limits.servers_total` overall (409 "The monitor is full
right now; try again later"); 201 `{id}`. Update: 404 for another's server;
an empty password keeps the stored one; an empty channel password keeps the
stored one only when the channel is unchanged.

**Sending a message**: text trimmed at the end; blank: 400 "The message is
empty". Not logged in: 409 "The monitor is not logged in to that server
right now". To a user: they must be logged in now and not the monitor itself,
and with conversation_id the conversation must be the user's current active
one with the same username; otherwise 409 "That person has logged out, so
this conversation has ended". To a channel: the given one or the monitor's
own (none: 409 "The monitor is not in a channel; join one first"); unknown:
404 "No such channel". Broadcast: as is. Long texts are split in parts of
MAX_MESSAGE_PART characters with `more=1` on all but the last. A private
message sent is recorded as an outgoing Message event (the server doesn't
echo it); channel and broadcast come back from the server.

**Actions**: join by channel_id, or by channel path (unknown: 404 "There is
no channel {path}"), neither: 400 "Say which channel to join"; password
only sent when non-empty. leave; move (userid, chanid); kick (userid, chanid
when given = from that channel, else from the server); ban (userid);
nickname (trimmed; empty: 400 "Enter a nickname"; on success remembered for
later logins and stored in the server's settings); status (when the given
mode has no gender bits, the stored gender is kept; on success the gender
and message are stored). A server's refusal of a command: 422 with its
message; not connected: 409 "The monitor is not connected to that server"
(no session) or 503 (session down).

**Admin commands** (POST …/admin), only these, each with only these
params (else 400 "{command} does not take {k}"; unknown command: 400
"{command} is not a server management command"; a value of the wrong JSON
kind: 400 "{k} has the wrong kind of value"):
- listaccounts, listbans: index, count, chanid
- newaccount: username, password, usertype, userrights, note, initchan,
  userdata, audiocodeclimit, cmdflood, opchannels
- delaccount: username
- ban, unban: userid, ipaddr, username, chanid, channel, type, bantype
  (`bantype` is sent as `type`)
- updateserver: servername, motdraw, maxusers, maxloginattempts,
  maxiplogins, logindelay, usertimeout, autosave, tcpport, udpport,
  voicetxlimit, videotxlimit, mediafiletxlimit, desktoptxlimit,
  totaltxlimit, logevents
- querystats, saveconfig: none
Reply: the server's reply lines except `ok`, as JSON (Line::to_json: the
line's name in `type`, but a ban line's own `type` field overwrites it).

**Recording events**: each gets the next seq (one counter for the whole
service, starting from the database's last), now as time; stored;
private messages (not intercepted) kept in conversations (incoming by the
sender, outgoing by the recipient); a logout ends the user's conversation;
then notifications (below); then broadcast to sockets.

**Notifications** (`notify`): only for LoggedIn, LoggedOut, Message, Kicked,
Connection. A Connection event isn't pushed as it happens: only by the
outage check, a minute (DOWN_NOTICE_AFTER) after the monitor lost a logged
in server, if it's still down and nothing changed meanwhile (stepped aside
and paused don't count). Server name: the configured name, else the one
the server gives. For each push target of the owner that isn't quiet for
this server: notification_for(prefs) (push.rs), with `conversation_id`
added for private messages; sealed with the device's push key when
`push.encrypt`.

**Pause** (old app): the monitor logs out of the server until the time
(clamped 1 to 720 minutes) or until resumed; checked every 3 s. **Quiet**
(new app): see the per-install rules (`quiet`, `unquiet`, hold).

**Summary** (GET /v1/servers): `{id, name, host, tcp_port, encrypted,
enabled, nickname, username, status, reason? (omitted when none),
status_since, server_name, user_count, unread_private_messages}`, sorted
by id. **View** (GET /v1/servers/{id}): `{server: summary, state: snapshot,
seq}`.

## Push notifications (push.rs)

**Prefs** (per device, JSON with defaults for missing fields): logins
(`all` default, `watched`, `none`), logouts (same), watched (names),
private_messages (true), channel_messages (`all`, `mentions` default,
`none`), mention_words, broadcasts (true), connection (true),
muted_servers (ids), muted_until (ms or null), ignored (names), plus
`background` (see the struct). Names match a username exactly without case,
or a nickname in lower case, trimmed; empty entries never match.

**notification_for**: nothing while muted_until is in the future or the
server is muted. Then:
- LoggedIn/LoggedOut: skipped for ignored people and by logins/logouts
  (watched: only listed people). Title the server name, body "{display name}
  logged in" / "{display name} logged out" (since 2026-11-18; before, "User
  logged in: {display name}"), category
  TTNG_PRESENCE, sound logged_on.wav / logged_off.wav, data `{server_id,
  event: logged_in|logged_out, user_id, nickname, username}`.
- Message (incoming only, not from ignored people): private (not
  intercepted) when private_messages: title server, body "Private message
  from {nickname}: {text}", thread "server-{id}-pm-{user id}", category
  TTNG_PRIVATE_MESSAGE, sound user_msg.wav, data `{…, event:
  private_message, user_id, nickname, username}` (+ conversation_id from
  the hub). Channel (not intercepted): `all`, `none`, or `mentions` = the
  text (lower case) contains the monitor's nickname or a mention word: body
  "Channel message from {nickname}: {text}", thread "server-{id}-channel",
  TTNG_CHANNEL_MESSAGE, channel_msg.wav, data `{event: channel_message,
  channel_id, user_id}`. Broadcast when broadcasts: "Broadcast message from
  {nickname}: {text}", TTNG_BROADCAST, broadcast_msg.wav, data `{event:
  broadcast, user_id}`. Text cut to 1200 chars + "…".
- Kicked by nobody from the server (the same account logged in
  elsewhere): nothing. Otherwise when connection: "Server connectivity:
  {by} kicked the monitor from its channel / the server", or "Server
  connectivity: The monitor was kicked from its channel / the server",
  TTNG_CONNECTION, serverlost.wav, data `{event: kicked}`.
- Connection Disconnected/LoginFailed (only from the outage check) when
  connection: "Server connectivity: The monitor lost the server[: reason]",
  data `{event: connection_lost}`.
Default thread "server-{id}"; data always has server_id.

**Payload**: `aps` = `{thread-id, category, sound, mutable-content: 1,
alert}`. Sealed (push.encrypt and a mode other than none): alert `{title:
"TeamTalk NG", body: "New activity on a monitored server"}`, and `ttng:
{v: 1, ref: app_ref, sealed}` with the content `{title, subtitle, body,
data, thread, category, sound}` sealed by the device's push key. Not
sealed: alert `{title, body, subtitle when not empty}` and `ttng: {v, ref,
content}`. Seal format: base64(nonce12 ‖ ciphertext ‖ tag), ChaCha20-Poly1305,
which is CryptoKit's `SealedBox(combined:)`.

**Silent check**: `{"aps": {"content-available": 1}}`, background type,
priority 5. Sync notice: the same with `ttng: {sync: rev}`.

**APNs**: token auth (ES256 JWT with kid and iss=team, iat; reused 40
minutes); `POST {base}/3/device/{token}`; base = endpoint, else sandbox or
production by the target; headers apns-topic (the target's topic when in
`extra_topics`, else `topic`), apns-push-type alert/background,
apns-priority 10/5; 20 s timeout. 410, or a body with BadDeviceToken or
Unregistered: the token is gone (target marked gone_at). Other failures
logged.

**FCM** (Android targets): service account JSON (private_key RS256,
client_email, token_uri default Google's, project_id from config or the
file); OAuth token reused 50 minutes; `POST
{base}/v1/projects/{p}/messages:send` with a data-only message `{token,
data: {ttng: <ttng JSON as a string>}, android: {priority: HIGH|NORMAL}}`
(a check without ttng: `{check: true}`). 404 or UNREGISTERED: gone.

**Delivery**: an unbounded queue, each push sent on its own task;
`mode = none` drops them. Targets are Android or Apple by `android`; in
`apns` mode Android targets are sent by FCM when configured.

**RateLimit**: per key, sliding hour, in memory; over 100,000 keys, stale
ones are dropped.

## Sync (sync.rs)

Records per account: (kind, key) → {rev, deleted, data (JSON), updated}.
Kinds: `server` (at most 500 live) and `setting` (at most 1000). The
account revision (sync_revs) rises by one per applied change.

- **Pull** `since`: records with rev > since, ascending; with since 0,
  deleted records are left out. Secrets (`password`, `chanpasswd`,
  `certprivkeydata`, strings) are sealed at rest and opened when read (a
  wrong key gives "").
- **Push**: every change checked first (any failure: the whole request
  fails, nothing applied): kind known (400 "Nothing called \"x\" is
  synced"), key 1 to 200 bytes (400 "A synced record needs a key of up to
  200 characters"), base_rev ≥ 0 (400 "A revision cannot be negative"); not
  deleted: data present (400 "A synced record needs its data"), a server's
  data an object (400 "A synced server is an object"), data ≤ 64 KiB
  serialized (400 "That record is too large to sync").
  Then in order, in one transaction: base_rev must equal the record's
  current rev (0 when there's none). Otherwise skipped, and the current
  record (when there is one) is listed in `conflicts`; a change with a
  wrong base_rev for a record that doesn't exist is silently dropped. A new
  live record beyond the kind's limit: 409 "An NG Account can sync at most
  {N} of these", and the whole push is rolled back. Applied: rev + 1, stored
  (deleted ones without data), listed in `applied` with the data as sent
  (not sealed), the new rev, updated = now.
  Reply `{rev, applied, conflicts}`.
- Deleting an account deletes its records and revision.
- The app's merge on conflict: the account wins (ttng-services sync.rs).

## Sound packs (packs.rs)

**Tables**: packs (id = 12 random bytes base64url, owner = account id or
NULL, local_id, name, author, description, public, official, hidden,
version (int), created, updated, installs, sounds_changed, versioned);
pack_files (pack, name, hash, size; key pack+name); pack_reports (pack,
account, reason, created; key pack+account, a report again replaces);
accounts.publishing_blocked. Files on disk at packs_dir/{hash[0..2]}/{hash},
hash = sha256 hex of the bytes, written atomically, stored once however
many packs use them.

**Pack JSON**: `{id, local_id, name, author, description, public, official,
hidden, version (a STRING of the number), created, updated, installs, size
(sum), files: [{name, hash, size}] (by name)}`; owner never sent.

**Text fields** (`clean`): trimmed, control characters dropped except
`\n`, cut to a length in characters: name 80, author 60, description 1000,
report reason 1000.

**Backup** (POST /v1/packs): the existing pack with that local_id for the
account, else a new private one named clean(name, 80). At most 200 packs
per account (409 "An NG Account can keep at most 200 sound packs").

**Owner only** (change, delete, upload, remove file): another's or missing:
404 "You have no sound pack like that".

**Change**: name/author/description/public each optional (missing keeps).
Publishing (public true) needs a name (400 "Give the pack a name before
publishing it"), an author (400 "Say who made the pack (the name people
see) before publishing it"), at least one file (400 "Back up the pack's
sounds before publishing it"), and, when not already public, an account
not blocked from publishing (409 "This NG Account can't publish sound
packs"). updated = now. Becoming public: version 1 the first time
(version 0); after being unpublished, version + 1 only if its sounds changed
since the last version; versioned = now.

**Files**: names `{sound}.{ext}` where sound is one of SOUND_NAMES (the
desktop's 30 sound names plus `on`, `off`; case sensitive), ext one of mp3,
wav, caf, aiff, aif, m4a, aac (lower-cased when stored). No extension: 400
"A sound file needs its extension, like .wav"; unknown sound: 400 "A sound
pack has no sound called \"x\""; other extension: 400 "Sounds can be MP3,
WAV, CAF, AIFF, M4A or AAC files". Content must match the type (RIFF…WAVE;
caff; FORM…AIFF/AIFC; m4a ftyp at 4; mp3 ID3 or an MPEG frame sync; aac
ID3, ADTS sync or ftyp); empty or wrong: 400 "{name} isn't a {EXT} sound".
Over 25 MiB: 409 "A sound pack can be at most 25 MB". One file per sound:
uploading `logged_on.mp3` replaces `logged_on.wav`. Pack total over 25 MiB:
409 "A sound pack can be at most 25 MB"; account total over 250 MiB: 409
"Your NG Account's sound packs can take at most 250 MB" (the replaced
file's size not counted). Removing a missing file: nothing changes, 200
with the pack.

**Versions** (pack_changed, on upload and on removing a file):
sounds_changed = updated = now; a public pack's version + 1 unless the last
new version was under 5 minutes ago (those changes join it).

**Reading**: a file or the zip: public and not hidden, or the owner's (with
a token); otherwise 404 "There's no sound pack like that"; a missing file:
404 "That pack has no such sound". The zip (zip.rs): every file at the top
level, stored by name.

**Catalog**: public, not hidden, matching q (trimmed; LIKE %q% on name,
author or description, with %, _ and \ escaped), Official first, then
newest updated, or with sort=popular most installs then newest; at most
500.

**Installs**: counted for public packs; once per client address and pack
per hour (in memory).

**Blocking an account** (`ngmon account block ID`): it can't publish
any more and **all its packs are unpublished at once**; unblocking only
lets it publish again (nothing is republished). Unknown id: the command
fails "There is no account {id}".

**Reports**: only published packs (404 "There's no published pack like
that").

**Garbage**: files no pack refers to are deleted at start, after deleting
an account or a pack, and after removing a file.

**Deleting an account**: private packs go; public ones stay with owner
NULL (release_packs).

## TeamTalk sessions (tt/conn.rs)

One task per monitored, active server (enabled, not paused, owner not
dormant). Plain TCP, or TLS accepting any certificate (TeamTalk servers use
self-signed ones; SNI = the host, or "teamtalk" when it isn't a valid
name).

- **Resolve**: 10 s; "Looking up {host} timed out", "There is no server
  called {host}"; unless allow_private_hosts, only public addresses (not
  loopback, private, link-local, unspecified, broadcast, multicast,
  documentation, 0/8, 100.64/10, 192.0.0/24, 198.18/15, 240/4; IPv6
  loopback, unspecified, multicast, fc00::/7, fe80::/10, 2001:db8::/32;
  v4-mapped as v4): "{host} is a private or local address; the monitor can
  only reach servers on the internet".
- **Connect**: 15 s ("Connecting to {host}:{port} timed out" / "Could not
  connect to {host}:{port}"); TLS failure "Encrypted connection failed (is
  the server really encrypted?)".
- **Greeting**: the first line must be `teamtalk` or `welcome` within 15 s
  ("Not a TeamTalk server (it said \"x\")", "The server closed the
  connection", "The server did not greet the monitor"). Status Connected.
  `usertimeout` from it (default 60).
- **Login**: `login nickname username password clientname version=5.22.0
  protocol=5.14 id=1`. An error in reply: LoginFailed with the server's
  message (retry in 5 min). No reply in 30 s: lost. On success: LoggedIn,
  then `changestatus` (when a status message or mode is set) and `join
  chanid [password]` for the configured channel (path matched without case
  against the channels listed before login; missing: logged and skipped).
- **Commands**: each gets the next `id`; lines between `begin id` and `end
  id` are its reply; an `error` line fails it (CommandError::Server number,
  message). 30 s without an end: Timeout. Not logged in: NotConnected.
- **Pings**: `ping` every ping_interval(usertimeout): t ≤ 15: max(t/4, 0.3 s);
  ≤ 30: 0.3125 t; ≤ 60: 0.5 t; ≤ 90: 0.625 t; else 0.75 t; the first within
  5 s; a lower usertimeout from serverupdate pings at once.
- **Lines**: up to 1 MiB (longer: lost, "line too long"), lossy UTF-8;
  blank lines and **unreadable lines are skipped** (logged), so a web
  server's reply reads as nothing and then "The server closed the
  connection". Every line goes to the state (below) as it comes.
- **Ending**: `loggedout` without userid ends the session: after a
  `kicked` with kickerid 0 and chanid 0 it was another login of the same
  account (Displaced), else "Logged out by the server". Stop sends `quit`.
- **Retries**: lost: 2 s doubling to 60 s (back to 2 s after a login that
  lasted a minute); login refused: 5 min; displaced: 2, 5, 10, then 15
  min (back to the start after an hour); displaced while held (the owner's
  app is on the server): wait until the hold ends (at most 12 h), status
  SteppedAside "You're connected to this server with the same account, so
  the monitor stepped aside. It logs in again when you disconnect."; not
  held: "Someone logged in with the same account, so the monitor stepped
  aside. It tries again in N minutes.". Commands while waiting fail at once
  (NotConnected). Stopped: Disconnected "Stopped".
- **Presence**: nickname and status changes are sent at once when logged
  in (`changenick`, `changestatus`) and used for later logins, without
  logging in again (when only nickname, status message or gender changed,
  or the owner). Any other settings change restarts the session.
- **Hold** (quiet): on while any install is quiet for the server.

## TeamTalk state and events (tt/state.rs)

Message types: user 1, channel 2, broadcast 3, custom 4 (ignored).
Message parts: at most 511 characters each (MAX_MESSAGE_PART).

**Event JSON** (tag `type`, snake_case): `connection {status, reason?}`,
`logged_in {user}`, `logged_out {user}`, `joined {user, channel_id,
channel_path}`, `left {…}`, `user_updated {user}`, `channel_added
{channel}`, `channel_updated {channel}`, `channel_removed {channel_id,
channel_path}`, `server_updated {info}`, `message {message}`, `kicked {by?,
channel_id?}`, `my_channel {channel_id?}`. Stored event: `{seq, server_id,
time, event}`. Status values: connecting, connected, logged_in,
disconnected, login_failed, stepped_aside, paused.

User `{id, nickname, username, status_mode, status_msg, client_name,
version, user_type, channel_id (null when none), packet_protocol,
ip_address (only when not empty)}`; display name = nickname (when not
blank), else username, else "User {id}". UserRef `{id, nickname (the
display name), username}`; an unknown id gives "User {id}". Channel `{id,
parent_id, name, path, topic, password_protected, max_users, channel_type,
operators}`; paths "/" for the root, "/A/B/" otherwise (64 levels at
most), recomputed for every channel on any channel change; lookup by path
without case after normalize_path (trimmed, slashes around trimmed,
"/x/"). ServerInfo `{properties (every serverupdate field but id, as
JSON), name, motd, version, protocol, max_users, user_timeout}`. Me
`{user_id, user_type, user_rights, channel_id}`. Snapshot `{info, me,
channels (by id), users (by id)}`.

**Lines → events**:
- `teamtalk`/`welcome`: state reset; syncing until `ok`; me.user_id,
  user_timeout (60), max_users, protocol. While syncing, only Connection
  events come out (the login's listing isn't news).
- `serverupdate`: properties merged; ServerUpdated.
- `accepted`: me (user id, type, rights) and my user record.
- `loggedin`: user upserted; LoggedIn unless it's the monitor.
- `loggedout userid`: user removed (with their unfinished message parts);
  LoggedOut unless it's the monitor. Without userid: channels and users
  cleared (the session ends).
- `updateuser`: user updated, channel_id from chanid (0 = none);
  UserUpdated only when something changed.
- `adduser userid chanid`: Joined (the monitor's own sets me.channel_id).
- `removeuser`: Left, only for a known user; their channel cleared when it
  was that one or chanid is 0.
- `addchannel`/`updatechannel`: ChannelAdded/ChannelUpdated (fields
  parentid, name, topic, protected, maxusers, type, operators);
  `removechannel`: ChannelRemoved with the path it had.
- `joined`: the monitor's channel (updated from the line); MyChannel.
  `left`: MyChannel none.
- `kicked kickerid chanid`: Kicked {by: the kicker unless 0, channel_id
  unless 0}; a channel kick clears the monitor's channel.
- `messagedeliver`: parts with `more=1` collected per (src, type, dest,
  chan) until the last; Message `{kind, from, to (private), channel_id and
  channel_path (channel), text, outgoing (from the monitor), intercepted
  (private: neither end is the monitor; channel: not the monitor's channel
  and not from it)}`.

## TeamTalk line format (tt/line.rs)

`name key=value key=value…`; values: integers, `"strings"` (escapes `\\`,
`\"`, `\n`, `\r`), lists `[1,2,3]`; a key without `=` is an empty string;
unreadable lines are a ParseError. Written the same way, `\r\n` ended.
JSON from a line: `{type: name, …params}` (ints, strings, int lists);
JSON to a value: integers (i64), strings, booleans as 0/1, arrays of
integers; anything else refused.

## Configuration (config.rs), TOML, unknown keys refused

listen (127.0.0.1:8650), data_dir (data; database data_dir/ngmon.sqlite),
secret_key_file (secret.key; made on first start, readable only by the
service), packs_dir (packs), client_name ("TeamTalk NG Monitor": what
other TeamTalk users see), allow_private_hosts (false), limits
{servers_per_device 10, servers_total 2000,
registrations_per_address_per_hour 20}, push {mode none|apns|fcm, encrypt
true, apns {key_file, key_id, team_id, topic (com.matthewdovi.TeamTalk-NG),
extra_topics, endpoint}, fcm {service_account_file, project_id, endpoint}},
mail {mode none|smtp|outbox, from ("TeamTalk NG <no-reply@example.com>"),
smtp {host, port 587, username, password_file}, outbox (folder)}.
Relative paths are relative to the config file. `ngmon init` writes a
sample.

Mail texts: sign-up subject "{code} is your TeamTalk NG code", body "Your
code to finish making your NG Account is:\n\n    {code}\n\nType it into
TeamTalk NG. It works for 15 minutes.\n\nIf you didn't try to make an NG
Account, you can ignore this email.\n"; reset subject "{code} is your
TeamTalk NG password reset code", body "Your code to choose a new NG
Account password is:\n\n    {code}\n\nType it into TeamTalk NG. It works
for 15 minutes.\n\nIf you didn't ask to reset your password, you can
ignore this email; your password hasn't changed.\n". Outbox mode writes
`{now}-{purpose}-{random}.json` with `{to, purpose, code, subject, body}`
(the tests read codes from it).

## Command line (main.rs) and background jobs

`ngmon [--config ngmon.toml] <command>`: init, serve, stats, servers,
device list|remove ID, account list|block ID|unblock ID (publishing),
pack list|reports|hide ID|show ID|assign ID EMAIL|official ID [--off]|
import-official ID NAME AUTHOR VERSION ZIP|replace-sounds ID ZIP|delete ID,
sweep, check-phones, push-test --device ID | --token T [--sandbox].

`serve`: opens the store (sealing old passwords), starts the push sender
(a token Apple or Google reports gone is marked gone), checks phones,
sweeps, starts every active session, clears unused pack files, then every
3 s: pauses and quiets that ran out, and servers changed elsewhere
(servers_version); every hour: phone checks and the sweep.
