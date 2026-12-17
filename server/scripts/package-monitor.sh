#!/bin/sh
# Builds the Monitor for all four platforms and packs a release in dist/:
#   ng-monitor-linux-x64.tar.gz, ng-monitor-linux-arm64.tar.gz,
#   ng-monitor-macos-universal.tar.gz, ng-monitor-windows-x64.zip
# each with a .sha256 beside it, plus SHA256SUMS and the two install scripts.
#
# Linux builds here (cargo-zigbuild, glibc 2.31 so older systems work too);
# the Mac and Windows builds run over ssh (MAC / WIN hosts) on a copy of the
# sources made by build-tree.sh. --local-only skips the Mac and Windows.
set -eu
export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
cd "$(dirname "$0")/.."
MAC="${MAC:-matthew@matthews-macbook-air}"
WIN="${WIN:-matthews-hp}"
only_local=no
[ "${1:-}" = --local-only ] && only_local=yes

version=$(sed -n 's/^version = "\(.*\)"/\1/p' crates/ng-monitor/Cargo.toml | head -n 1)
dist="dist/monitor-v$version"
rm -rf "$dist"
mkdir -p "$dist"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

pack_tar() { # name binary
  mkdir -p "$stage/$1"
  cp "$2" "$stage/$1/ng-monitor"
  chmod 755 "$stage/$1/ng-monitor"
  tar -C "$stage/$1" --owner=0 --group=0 -czf "$dist/$1.tar.gz" ng-monitor
}

echo "== Linux x64 and arm64"
for t in x86_64 aarch64; do
  cargo zigbuild --release -p ng-monitor --target "$t-unknown-linux-gnu.2.31"
done
pack_tar ng-monitor-linux-x64 target/x86_64-unknown-linux-gnu/release/ng-monitor
pack_tar ng-monitor-linux-arm64 target/aarch64-unknown-linux-gnu/release/ng-monitor

if [ "$only_local" = no ]; then
  scripts/build-tree.sh "$stage/tree" >/dev/null
  tar -C "$stage/tree" -czf "$stage/ngtree.tgz" .

  echo "== Mac (universal)"
  scp -q "$stage/ngtree.tgz" "$MAC:ngtree.tgz" </dev/null
  ssh "$MAC" 'export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"; mkdir -p ~/ng-build && tar -m -xzf ~/ngtree.tgz -C ~/ng-build && rm ~/ngtree.tgz && cd ~/ng-build &&
    cargo build --release -p ng-monitor --target aarch64-apple-darwin &&
    cargo build --release -p ng-monitor --target x86_64-apple-darwin &&
    lipo -create -output ng-monitor-universal target/aarch64-apple-darwin/release/ng-monitor target/x86_64-apple-darwin/release/ng-monitor &&
    codesign --force --sign - ng-monitor-universal'
  scp -q "$MAC:ng-build/ng-monitor-universal" "$stage/mac"
  pack_tar ng-monitor-macos-universal "$stage/mac"

  echo "== Windows x64"
  scp -q "$stage/ngtree.tgz" "$WIN:ngtree.tgz" </dev/null
  ssh "$WIN" 'if not exist "%USERPROFILE%\ngbuild" mkdir "%USERPROFILE%\ngbuild"' </dev/null >/dev/null
  ssh "$WIN" 'tar -m -xzf "%USERPROFILE%\ngtree.tgz" -C "%USERPROFILE%\ngbuild" && del "%USERPROFILE%\ngtree.tgz"' </dev/null
  ssh "$WIN" 'cd /d "%USERPROFILE%\ngbuild" && set PATH=%USERPROFILE%\.rustup\toolchains\stable-x86_64-pc-windows-msvc\bin;%PATH% && cargo build --release -p ng-monitor'
  scp -q "$WIN:ngbuild/target/release/ng-monitor.exe" "$stage/ng-monitor.exe"
  (cd "$stage" && rm -f win.zip && zip -q -X win.zip ng-monitor.exe)
  cp "$stage/win.zip" "$dist/ng-monitor-windows-x64.zip"
fi

cp scripts/install-monitor.sh scripts/install-monitor.ps1 "$dist/"
(cd "$dist" && for f in ng-monitor-*; do sha256sum "$f" > "$f.sha256"; done && sha256sum ng-monitor-* install-monitor.* | grep -v '\.sha256$' > SHA256SUMS)
echo "Release files in $dist:"
ls -l "$dist"
