#!/bin/sh
# shellcheck disable=SC2029
# Tests install-monitor.sh for real on a Mac over ssh (MAC, signed in at
# the Mac so launchd agents run): a throwaway main service here on the
# tailnet, the release files served from here, then install with
# `curl | sh`, the launchd agent, pairing a pretend phone
# (examples/test-phone), an update, and uninstalling with --delete-data.
# It leaves nothing behind on the Mac.
#
#   scripts/package-monitor.sh && scripts/test-install-mac.sh
set -eu
export PATH="$HOME/.cargo/bin:$PATH"
cd "$(dirname "$0")/.."
root=$(pwd)
MAC="${MAC:-matthew@matthews-macbook-air}"
IP="${IP:-$(ip -4 -o addr show tailscale0 | awk '{print $4}' | cut -d/ -f1)}"
version=$(sed -n 's/^version = "\(.*\)"/\1/p' crates/ng-monitor/Cargo.toml | head -n 1)
dist="$root/dist/monitor-v$version"
[ -f "$dist/ng-monitor-macos-universal.tar.gz" ] || { echo "No Mac build in $dist: run scripts/package-monitor.sh" >&2; exit 1; }
cargo build -q -p ng-service -p ng-monitor --examples

work=$(mktemp -d)
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("'"$IP"'",0)); print(s.getsockname()[1])'; }
quiet() { grep --line-buffered -v -E 'post-quantum|store now|upgraded' || true; }
mac() { ssh "$MAC" "$@" </dev/null 2>&1 | quiet; }

port=$(free_port)
mkdir -p "$work/service"
cat > "$work/service/ngmon.toml" <<EOF
listen = "$IP:$port"
client_name = "Install test"
data_dir = "data"
packs_dir = "packs"
secret_key_file = "secret.key"
[push]
mode = "none"
[mail]
mode = "none"
EOF
(cd "$work/service" && exec "$root/target/debug/ng-service" --config ngmon.toml serve 2>service.log) &
pids="$pids $!"
relay="http://$IP:$port"
fport=$(free_port)
cp -r "$dist" "$work/files"
(cd "$work/files" && exec python3 -m http.server "$fport" --bind "$IP" >/dev/null 2>&1) &
pids="$pids $!"
files="http://$IP:$fport"
for _ in $(seq 100); do curl -fs "$relay/v1/info" >/dev/null && curl -fs "$files/SHA256SUMS" >/dev/null && break; sleep 0.1; done

app="\$HOME/Library/Application Support/NG Monitor"
env="NG_MONITOR_DOWNLOAD=$files NG_MONITOR_RELAY=$relay"
inst() { mac "$env; export NG_MONITOR_DOWNLOAD NG_MONITOR_RELAY; curl -fsSL $files/install-monitor.sh | sh -s -- $*"; }

fails=0
check() { if echo "$2" | grep -q -- "$3"; then echo "ok   $1"; else echo "FAIL $1"; echo "$2" | sed 's/^/     /'; fails=$((fails + 1)); fi; }

mac "launchctl bootout gui/\$(id -u)/com.mad-gamer.ng-monitor 2>/dev/null; rm -rf \"$app\" ~/Library/LaunchAgents/com.mad-gamer.ng-monitor.plist ~/.local/bin/ng-monitor" >/dev/null
out=$(inst --no-pair)
check "install sets it up" "$out" 'This Monitor is "'
check "it runs in the background" "$out" "It runs in the background"
out=$(mac "launchctl print gui/\$(id -u)/com.mad-gamer.ng-monitor | grep -E 'state =' | head -1; stat -f %Lp \"$app\"; stat -f %Lp \"$app/monitor.toml\"; ~/.local/bin/ng-monitor status")
check "launchd runs it" "$out" "state = running"
check "the data folder is private" "$out" "^700$"
check "the settings are private" "$out" "^600$"
check "it reaches the relay" "$out" "Running, connected to the relay"

mac "\$HOME/.local/bin/ng-monitor pair" > "$work/pair.out" &
pairpid=$!
code=""
for _ in $(seq 30); do code=$(grep -oE '[A-Z0-9]{4}-[0-9]{4}-[0-9]{4}' "$work/pair.out" || true); [ -n "$code" ] && break; sleep 1; done
if [ -n "$code" ]; then
  out=$(timeout 60 "$root/target/debug/examples/test-phone" "$relay" "$code" 2>&1 || true)
else
  out="no pairing code shown"
fi
for _ in $(seq 20); do kill -0 "$pairpid" 2>/dev/null || break; sleep 0.5; done
kill "$pairpid" 2>/dev/null || true
check "a phone pairs" "$out" "pairing: paired"
check "and reaches it through the relay" "$out" 'GET /v1/info -> 200'
check "the Monitor saw the phone pair" "$(cat "$work/pair.out")" "Paired with Test phone"

out=$(inst)
check "running it again updates" "$out" "Updated to ng-monitor"
check "and it reconnects" "$out" "Running, connected to the relay; 1 phone(s) paired"

out=$(inst --uninstall --delete-data; mac "launchctl print gui/\$(id -u)/com.mad-gamer.ng-monitor >/dev/null 2>&1 && echo agent-left; ls ~/Library/LaunchAgents/com.mad-gamer.ng-monitor.plist \"$app\" ~/.local/bin/ng-monitor 2>/dev/null; pgrep -x ng-monitor; echo checked")
check "uninstall removes everything" "$out" "removed"
if echo "$out" | grep -qE 'agent-left|plist|NG Monitor|^[0-9]+$|bin/ng-monitor'; then echo "FAIL something was left: $out"; fails=$((fails + 1)); else echo "ok   nothing is left"; fi

if [ "$fails" -eq 0 ]; then echo "All passed."; else echo "$fails failed."; exit 1; fi
