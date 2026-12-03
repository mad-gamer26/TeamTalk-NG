#!/bin/bash
# Installs the app on your iPhone over Tailscale, when it isn't on the Mac's
# network: builds it, and serves a page (to your tailnet only) whose link
# installs it. Run on the Mac with the login keychain unlocked.
#   scripts/install-ios-remotely.sh        build and serve
#   scripts/install-ios-remotely.sh stop   stop serving
set -euo pipefail
export PATH=/opt/homebrew/bin:$PATH
tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale
out=$HOME/ttng-ota
port=8767
stop() {
    "$tailscale" serve --https=443 off >/dev/null 2>&1 || true
    pkill -f "ttng-ota-server" || true
}
if [ "${1:-}" = stop ]; then stop; exit; fi

cd "$(dirname "$0")/../Client/iTeamTalk"
host=$("$tailscale" status --self --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcodegen generate -q
xcodebuild -project iTeamTalk.xcodeproj -scheme iTeamTalk -configuration Release -destination "generic/platform=iOS" \
    -derivedDataPath "$work/build" -archivePath "$work/app.xcarchive" -allowProvisioningUpdates archive >"$work/log" 2>&1 \
    || { grep -E "error:|FAILED" "$work/log" | sort -u; exit 1; }
cat >"$work/export.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>method</key><string>debugging</string><key>signingStyle</key><string>automatic</string>
<key>thinning</key><string>&lt;none&gt;</string></dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$work/app.xcarchive" -exportPath "$work/export" -exportOptionsPlist "$work/export.plist" \
    -allowProvisioningUpdates >"$work/log" 2>&1 || { grep -E "error:|FAILED" "$work/log" | sort -u; exit 1; }

info=$(echo "$work"/app.xcarchive/Products/Applications/*.app/Info.plist)
read_info() { /usr/libexec/PlistBuddy -c "Print :$1" "$info"; }
id=$(read_info CFBundleIdentifier) version=$(read_info CFBundleShortVersionString) build=$(read_info CFBundleVersion)
mkdir -p "$out"
cp "$work"/export/*.ipa "$out/TeamTalkNG.ipa"
t=$(date +%s)
rm -f "$out"/manifest*.plist
cat >"$out/manifest-$t.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>https://$host/TeamTalkNG.ipa?t=$t</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>$id</string><key>bundle-version</key><string>$version</string><key>kind</key><string>software</string><key>title</key><string>TeamTalk NG</string></dict>
</dict></array></dict></plist>
PLIST
cat >"$out/index.html" <<HTML
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Install TeamTalk NG</title></head>
<body><main><h1>TeamTalk NG</h1><p>Version $version, build $build.</p>
<p><a href="itms-services://?action=download-manifest&amp;url=https%3A%2F%2F$host%2Fmanifest-$t.plist">Install TeamTalk NG</a></p>
<p>Then choose Install. It replaces the TeamTalk NG you have and keeps your servers and settings.</p></main></body></html>
HTML
stop
# What was asked for is in ~/Library/Logs/ttng-ota.log.
nohup python3 -c '
import functools, http.server, sys
h = http.server.SimpleHTTPRequestHandler
h.extensions_map = {".html": "text/html; charset=utf-8", ".plist": "text/xml", ".ipa": "application/octet-stream", "": "application/octet-stream"}
log = h.log_message
h.log_message = lambda self, f, *a: log(self, f + " %s", *a, self.headers.get("User-Agent") if hasattr(self, "headers") else "")
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), functools.partial(h, directory=sys.argv[3])).serve_forever()
' ttng-ota-server $port "$out" >"$HOME/Library/Logs/ttng-ota.log" 2>&1 </dev/null &
"$tailscale" serve --bg --https=443 "http://127.0.0.1:$port" >/dev/null
echo "Build $build is ready at https://$host"
