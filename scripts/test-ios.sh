#!/bin/bash
# Tests what TeamTalk NG's buttons do by calling the same functions, in the
# Simulator, against a throwaway TeamTalk server on this Mac. No UI tests.
#   scripts/test-ios.sh [TestClass[/testName] ...]
# TT5SRV: BearWare's server; TTNG_SIM: the Simulator (default: one made for this).
set -euo pipefail
export PATH=/opt/homebrew/bin:$PATH
root=$(cd "$(dirname "$0")/.." && pwd)
srv=${TT5SRV:-$HOME/Documents/Code/teamtalk-ng/sdk/macos/Server/tt5srv}
name="TeamTalk NG tests"
sim=${TTNG_SIM:-$(xcrun simctl list devices available | sed -n "s/^ *$name (\([0-9A-F-]*\)).*/\1/p" | head -1)}
[ -n "$sim" ] || sim=$(xcrun simctl create "$name" "iPhone 17")
work=$(mktemp -d)
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 - "$work" "$port" <<'PY'
import sys
work, port = sys.argv[1:]
def user(name, kind, rights):
    return (f"<user><username>{name}</username><password>{name}-pw</password><user-type>{kind}</user-type>"
            f"<user-rights>{rights}</user-rights><note /><userdata>0</userdata><init-channel />"
            "<audiocodec-bps-limit>0</audiocodec-bps-limit><channel-operator /></user>")
users = user("admin", 2, 0) + user("alice", 1, 259591) + user("bob", 1, 259591)
open(f"{work}/tt5srv.xml", "w").write(f"""<?xml version="1.0" encoding="UTF-8"?>
<teamtalk version="5.2"><general><server-name>TTNG Test</server-name><motd>Welcome</motd>
<max-users>100</max-users><auto-save>false</auto-save><bind-ip>127.0.0.1</bind-ip>
<tcpport>{port}</tcpport><udpport>{port}</udpport><upnp>false</upnp><login-attempts>0</login-attempts>
<max-logins-per-ipaddr>0</max-logins-per-ipaddr><user-timeout>10</user-timeout><login-delay-msec>0</login-delay-msec></general>
<file-storage><files-root>{work}/files</files-root><max-diskusage>1000000000</max-diskusage><channel-diskquota>100000000</channel-diskquota></file-storage>
<logging><server-log-maxsize>-1</server-log-maxsize></logging><users>{users}</users></teamtalk>""")
PY
mkdir "$work/files"
"$srv" -nd -wd "$work" >/dev/null 2>&1 & server=$!
trap 'kill $server 2>/dev/null || true; rm -rf "$work"' EXIT
cd "$root/Client/iTeamTalk"
xcodegen generate -q
only=(); for t in "$@"; do only+=("-only-testing:iTeamTalkTests/$t"); done
# TEST_RUNNER_ variables reach the tests without the prefix.
TEST_RUNNER_TTNG_PORT=$port xcodebuild test -project iTeamTalk.xcodeproj -scheme iTeamTalk \
    -destination "id=$sim" -derivedDataPath "$HOME/Library/Caches/ttng-tests" ARCHS=arm64 \
    CODE_SIGN_IDENTITY=- ${only[@]+"${only[@]}"} >"$HOME/Library/Caches/ttng-tests.log" 2>&1 || true
grep -E "error:|Test Case .*(passed|failed)|Executed|\*\* (TEST|BUILD)" "$HOME/Library/Caches/ttng-tests.log" |
    grep -v "warning:" | sort -u | head -80
grep -q "\*\* TEST SUCCEEDED" "$HOME/Library/Caches/ttng-tests.log"
