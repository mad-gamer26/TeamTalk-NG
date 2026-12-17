#!/bin/sh
# shellcheck disable=SC2016
# Tests install-monitor.sh against the release in dist/ (package-monitor.sh
# --local-only first), with a throwaway main service on this computer and a
# throwaway home folder: install, the code, running, update, a damaged
# download, uninstall with and without the data.
set -eu
export PATH="$HOME/.cargo/bin:$PATH"
cd "$(dirname "$0")/.."
root=$(pwd)
version=$(sed -n 's/^version = "\(.*\)"/\1/p' crates/ng-monitor/Cargo.toml | head -n 1)
dist="$root/dist/monitor-v$version"
[ -f "$dist/ng-monitor-linux-x64.tar.gz" ] || { echo "No release in $dist: run scripts/package-monitor.sh --local-only" >&2; exit 1; }
cargo build -q -p ng-service

work=$(mktemp -d)
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# The main service (the relay).
port=$(free_port)
mkdir -p "$work/service"
cat > "$work/service/ngmon.toml" <<EOF
listen = "127.0.0.1:$port"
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
relay="http://127.0.0.1:$port"
for _ in $(seq 100); do curl -fs "$relay/v1/info" >/dev/null && break; sleep 0.1; done

# The release files, served like GitHub would.
fport=$(free_port)
cp -r "$dist" "$work/files"
(cd "$work/files" && exec python3 -m http.server "$fport" --bind 127.0.0.1 >/dev/null 2>&1) &
pids="$pids $!"
for _ in $(seq 100); do curl -fs "http://127.0.0.1:$fport/SHA256SUMS" >/dev/null && break; sleep 0.1; done

fails=0
check() { # description, command...
  d=$1; shift
  if "$@"; then echo "ok   $d"; else echo "FAIL $d"; fails=$((fails + 1)); fi
}
home="$work/home"
mkdir -p "$home"
inst() { env -u XDG_DATA_HOME HOME="$home" NG_MONITOR_DOWNLOAD="http://127.0.0.1:$fport" NG_MONITOR_RELAY="$relay" sh "$work/files/install-monitor.sh" "$@"; }
mon() { env -u XDG_DATA_HOME HOME="$home" "$home/.local/bin/ng-monitor" "$@"; }
data="$home/.local/share/ng-monitor"

out=$(inst --no-service --no-pair 2>&1) || true
check "install sets the Monitor up" sh -c 'echo "$1" | grep -q "This Monitor is"' _ "$out"
check "the program is installed and linked" test -x "$data/bin/ng-monitor" -a -L "$home/.local/bin/ng-monitor"
check "the data folder is private" sh -c '[ "$(stat -c %a "$1")" = 700 ]' _ "$data"
check "the settings file is private" sh -c '[ "$(stat -c %a "$1/monitor.toml")" = 600 ]' _ "$data"
st=$(mon status)
check "status names the relay" sh -c 'echo "$1" | grep -q "relay $2"' _ "$st" "$relay"
check "status says not running" sh -c 'echo "$1" | grep -q "Not running"' _ "$st"

env -u XDG_DATA_HOME HOME="$home" "$home/.local/bin/ng-monitor" run 2>"$work/monitor.log" &
mpid=$!
pids="$pids $mpid"
for _ in $(seq 100); do mon status | grep -q "connected to the relay" && break; sleep 0.1; done
check "running, it reaches the relay" sh -c 'echo "$1" | grep -q "Running, connected to the relay"' _ "$(mon status)"

pair=$(timeout 3 env -u XDG_DATA_HOME HOME="$home" "$home/.local/bin/ng-monitor" pair 2>&1 || true)
check "pair shows a code" sh -c 'echo "$1" | grep -Eq "^    [A-Z0-9]{4}-[0-9]{4}-[0-9]{4}$"' _ "$pair"

out=$(inst --no-service --no-pair 2>&1) || true
check "running again updates" sh -c 'echo "$1" | grep -q "Updated to ng-monitor"' _ "$out"
check "an update keeps the Monitor" sh -c 'echo "$1" | grep -q "Monitor \""' _ "$out"

# A damaged download is refused, and the installed program is left alone.
before=$(sha256sum "$data/bin/ng-monitor")
cp "$work/files/ng-monitor-linux-x64.tar.gz" "$work/good.tgz"
printf 'x' >> "$work/files/ng-monitor-linux-x64.tar.gz"
out=$(inst --no-service --no-pair 2>&1) && rc=0 || rc=$?
check "a damaged download fails" test "$rc" -ne 0
check "it says the download is damaged" sh -c 'echo "$1" | grep -q "damaged"' _ "$out"
check "the installed program is untouched" test "$before" = "$(sha256sum "$data/bin/ng-monitor")"
cp "$work/good.tgz" "$work/files/ng-monitor-linux-x64.tar.gz"
mv "$work/files/ng-monitor-linux-x64.tar.gz.sha256" "$work/sha"
out=$(inst --no-service --no-pair 2>&1) && rc=0 || rc=$?
check "a missing checksum fails" test "$rc" -ne 0
mv "$work/sha" "$work/files/ng-monitor-linux-x64.tar.gz.sha256"

check "an unknown option fails" sh -c '! sh "$1" --frobnicate >/dev/null 2>&1' _ "$work/files/install-monitor.sh"

kill "$mpid" 2>/dev/null || true
out=$(inst --uninstall 2>&1)
check "uninstall removes the program" test ! -e "$data/bin/ng-monitor" -a ! -e "$home/.local/bin/ng-monitor"
check "uninstall keeps the data" test -f "$data/monitor.toml"
check "uninstall says where the data is" sh -c 'echo "$1" | grep -q -- "--delete-data"' _ "$out"

out=$(inst --no-service --no-pair 2>&1) || true
check "installing again uses the same Monitor" sh -c 'echo "$1" | grep -q "Updated to"' _ "$out"
inst --uninstall --delete-data >/dev/null 2>&1
check "uninstall --delete-data removes everything" test ! -e "$data"

if [ "$fails" -eq 0 ]; then echo "All passed."; else echo "$fails failed."; exit 1; fi
