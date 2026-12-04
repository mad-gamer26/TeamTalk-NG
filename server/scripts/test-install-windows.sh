#!/bin/sh
# shellcheck disable=SC2029
# Tests install-monitor.ps1 for real on a Windows PC over ssh (WIN, an
# administrator account): a throwaway main service here on the tailnet,
# the release files served from here, then install with `irm | iex`, the
# Windows service, pairing a pretend phone (examples/test-phone), an update,
# and uninstalling with -DeleteData. It leaves nothing behind on the PC.
#
#   scripts/package-monitor.sh && scripts/test-install-windows.sh
set -eu
export PATH="$HOME/.cargo/bin:$PATH"
cd "$(dirname "$0")/.."
root=$(pwd)
WIN="${WIN:-matthews-hp}"
IP="${IP:-$(ip -4 -o addr show tailscale0 | awk '{print $4}' | cut -d/ -f1)}"
version=$(sed -n 's/^version = "\(.*\)"/\1/p' crates/ng-monitor/Cargo.toml | head -n 1)
dist="$root/dist/monitor-v$version"
[ -f "$dist/ng-monitor-windows-x64.zip" ] || { echo "No Windows build in $dist: run scripts/package-monitor.sh" >&2; exit 1; }
cargo build -q -p ng-service -p ng-monitor --examples

work=$(mktemp -d)
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("'"$IP"'",0)); print(s.getsockname()[1])'; }
quiet() { grep --line-buffered -v -E 'post-quantum|store now|upgraded' || true; }
win() { ssh "$WIN" "$@" </dev/null 2>&1 | sed -u 's/\r$//' | quiet; }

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

cat > "$work/install.ps1" <<EOF
\$env:NG_MONITOR_DOWNLOAD = '$files'
\$env:NG_MONITOR_RELAY = '$relay'
Remove-Item 'C:\\Program Files\\NG Monitor', 'C:\\ProgramData\\NG Monitor' -Recurse -Force -ErrorAction SilentlyContinue
& ([scriptblock]::Create((irm '$files/install-monitor.ps1'))) -NoPair
\$s = Get-Service NGMonitor
"service: \$(\$s.Status) \$(\$s.StartType)"
"acl: \$(((Get-Acl 'C:\\ProgramData\\NG Monitor').Access | ForEach-Object { \$_.IdentityReference.Value }) -join ',')"
EOF
cat > "$work/update.ps1" <<EOF
\$env:NG_MONITOR_DOWNLOAD = '$files'
\$env:NG_MONITOR_RELAY = '$relay'
irm '$files/install-monitor.ps1' | iex
EOF
cat > "$work/uninstall.ps1" <<EOF
& ([scriptblock]::Create((irm '$files/install-monitor.ps1'))) -Uninstall -DeleteData
"left: service \$([bool](Get-Service NGMonitor -ErrorAction SilentlyContinue)) program \$(Test-Path 'C:\\Program Files\\NG Monitor') data \$(Test-Path 'C:\\ProgramData\\NG Monitor') path \$([Environment]::GetEnvironmentVariable('Path','Machine') -like '*NG Monitor*')"
EOF
for f in install update uninstall; do scp -q "$work/$f.ps1" "$WIN:ngm-$f.ps1" </dev/null 2>&1 | quiet; done
run_ps() { win "powershell -NoProfile -ExecutionPolicy Bypass -File \"%USERPROFILE%\\ngm-$1.ps1\""; }

fails=0
check() { if echo "$2" | grep -q -- "$3"; then echo "ok   $1"; else echo "FAIL $1"; echo "$2" | sed 's/^/     /'; fails=$((fails + 1)); fi; }

out=$(run_ps install)
check "install sets it up" "$out" 'This Monitor is "'
check "the service runs and starts with Windows" "$out" "service: Running Automatic"
check "only SYSTEM and administrators reach the data" "$out" "acl: NT AUTHORITY\\\\SYSTEM,BUILTIN\\\\Administrators$"

win '"C:\Program Files\NG Monitor\ng-monitor.exe" pair' > "$work/pair.out" &
pairpid=$!
code=""
for _ in $(seq 30); do code=$(grep -oE '[A-Z0-9]{4}-[0-9]{4}-[0-9]{4}' "$work/pair.out" || true); [ -n "$code" ] && break; sleep 1; done
if [ -n "$code" ]; then
  out=$(timeout 60 "$root/target/debug/examples/test-phone" "$relay" "$code" 2>&1 || true)
else
  out="no pairing code shown"
fi
# The pairing command ends once a phone paired (else stop it).
for _ in $(seq 20); do kill -0 "$pairpid" 2>/dev/null || break; sleep 0.5; done
kill "$pairpid" 2>/dev/null || true
check "a phone pairs" "$out" "pairing: paired"
check "and reaches it through the relay" "$out" 'GET /v1/info -> 200'
check "only the Monitor's part of the API" "$out" "GET /v1/accounts/me -> 404"
check "the Monitor saw the phone pair" "$(cat "$work/pair.out")" "Paired with Test phone"
out=$(win '"C:\Program Files\NG Monitor\ng-monitor.exe" phones')
check "the phone is listed" "$out" "1. Test phone"

out=$(run_ps update)
check "running it again updates" "$out" "Updated to ng-monitor"
check "and it reconnects" "$out" "Running, connected to the relay; 1 phone(s) paired"

out=$(run_ps uninstall)
check "uninstall removes everything" "$out" "left: service False program False data False path False"

win 'del "%USERPROFILE%\ngm-*.ps1"' >/dev/null
if [ "$fails" -eq 0 ]; then echo "All passed."; else echo "$fails failed."; exit 1; fi
