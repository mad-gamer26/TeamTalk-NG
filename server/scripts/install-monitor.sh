#!/bin/sh
# Installs, updates or removes your own TeamTalk NG Monitor (Mac and Linux).
#
#   curl -fsSL https://ttmonitor.mad-gamer.com/install.sh | sh                  install or update
#   curl -fsSL https://ttmonitor.mad-gamer.com/install.sh | sh -s -- --uninstall
#
# It downloads the latest Monitor for this computer from TeamTalk NG's
# releases on GitHub, checks its SHA-256, installs it for you (no
# administrator needed), starts it in the background, and shows a code to
# type into TeamTalk NG.
#
# For testing: NG_MONITOR_DOWNLOAD (a folder URL with the release files
# instead of GitHub), NG_MONITOR_RELAY (another main service), and
# --no-service (don't install the background service).
set -eu

REPO="mad-gamer26/TeamTalk-NG"
action=install
setup_args=""
delete_data=no
for arg in "$@"; do
  case "$arg" in
    --uninstall) action=uninstall ;;
    --delete-data) delete_data=yes ;;
    --no-service) setup_args="$setup_args --no-service" ;;
    --no-pair) setup_args="$setup_args --no-pair" ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
fail() { printf 'Install failed: %s\n' "$*" >&2; exit 1; }

case "$(uname -s)" in
  Linux) os=linux; base="${XDG_DATA_HOME:-$HOME/.local/share}/ng-monitor" ;;
  Darwin) os=macos; base="$HOME/Library/Application Support/NG Monitor" ;;
  *) fail "this script is for Mac and Linux; on Windows use install-monitor.ps1" ;;
esac
case "$(uname -m)" in
  x86_64|amd64) arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) fail "$(uname -m) computers aren't supported" ;;
esac
[ "$os" = macos ] && arch=universal
bindir="$base/bin"
exe="$bindir/ng-monitor"
link="$HOME/.local/bin/ng-monitor"

if [ "$action" = uninstall ]; then
  if [ -x "$exe" ]; then
    "$exe" service uninstall >/dev/null || true
  fi
  rm -f "$exe" "$link"
  if [ "$delete_data" = yes ]; then
    rm -rf "$base"
    say "The Monitor and its data are removed."
  else
    say "The Monitor is removed. Its data (servers, paired phones, keys) stays in:"
    say "  $base"
    say "Run again with --uninstall --delete-data to remove it too."
  fi
  exit 0
fi

command -v curl >/dev/null 2>&1 || fail "curl is needed"
asset="ng-monitor-$os-$arch.tar.gz"
if [ -n "${NG_MONITOR_DOWNLOAD:-}" ]; then
  url="${NG_MONITOR_DOWNLOAD%/}"
  tag="(test build)"
else
  # The newest Monitor release (its tags start with monitor-v).
  tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases?per_page=50" \
    | grep -o '"tag_name": *"monitor-v[^"]*"' | head -n 1 | sed 's/.*"\(monitor-v[^"]*\)"/\1/') || true
  [ -n "$tag" ] || fail "couldn't find a Monitor release on GitHub"
  url="https://github.com/$REPO/releases/download/$tag"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
say "Downloading the TeamTalk NG Monitor $tag for $os ($arch)..."
curl -fsSL "$url/$asset" -o "$tmp/$asset" || fail "couldn't download $asset"
curl -fsSL "$url/$asset.sha256" -o "$tmp/$asset.sha256" || fail "couldn't download its checksum"
want=$(awk '{print $1}' "$tmp/$asset.sha256")
if command -v sha256sum >/dev/null 2>&1; then
  got=$(sha256sum "$tmp/$asset" | awk '{print $1}')
else
  got=$(shasum -a 256 "$tmp/$asset" | awk '{print $1}')
fi
[ "$want" = "$got" ] || fail "the download is damaged (its checksum doesn't match)"

mkdir -p "$bindir"
chmod 700 "$base"
tar -xzf "$tmp/$asset" -C "$tmp"
[ -f "$tmp/ng-monitor" ] || fail "the download has no ng-monitor"
# Replace it whole (a running Monitor keeps its old copy until restarted).
install -m 755 "$tmp/ng-monitor" "$exe.new" 2>/dev/null || { cp "$tmp/ng-monitor" "$exe.new"; chmod 755 "$exe.new"; }
mv -f "$exe.new" "$exe"
if [ "$os" = macos ]; then
  xattr -d com.apple.quarantine "$exe" 2>/dev/null || true
fi
mkdir -p "$HOME/.local/bin"
ln -sf "$exe" "$link"

relay_arg=""
[ -n "${NG_MONITOR_RELAY:-}" ] && relay_arg="--relay $NG_MONITOR_RELAY"

if "$exe" status 2>/dev/null | grep -q '^Monitor '; then
  # Already set up: an update. Restart it on the new version.
  case "$setup_args" in
    *--no-service*) ;;
    *) "$exe" service install >/dev/null ;;
  esac
  say "Updated to $("$exe" --version)."
  "$exe" status
else
  # shellcheck disable=SC2086
  "$exe" setup $relay_arg $setup_args </dev/null
fi
say ""
say "Commands: ng-monitor pair (another phone), ng-monitor phones, ng-monitor status."
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) say "(ng-monitor is in $HOME/.local/bin; add that folder to your PATH, or run \"$exe\".)" ;;
esac
