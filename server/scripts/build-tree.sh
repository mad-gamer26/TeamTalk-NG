#!/bin/sh
# A copy of the sources for building releases on another machine (the PC,
# the Mac): the service's workspace plus the app's crates/ng-relay (which the
# phone and the Monitor share), without the conformance suite, which needs
# the app's core and BearWare's SDK. Usage: server/scripts/build-tree.sh OUT_DIR
set -eu
out=${1:?usage: build-tree.sh OUT_DIR}
root=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$root/.." && pwd)
rm -rf "$out"
mkdir -p "$out"
# (Uncommitted changes too: a build of the working tree.)
(cd "$root" && git archive HEAD) | tar -x -C "$out"
(cd "$root" && git diff HEAD --relative --binary) | (cd "$out" && git apply --allow-empty 2>/dev/null || true)
rm -rf "$out/crates/ng-relay"
(cd "$repo" && git archive HEAD crates/ng-relay) | tar -x -C "$out"
(cd "$repo" && git diff HEAD --relative=crates/ng-relay --binary) |
  (cd "$out/crates/ng-relay" && git apply --allow-empty 2>/dev/null || true)
rm -rf "$out/conformance" "$out/.cargo"
sed -i.bak 's/members = \["conformance", "crates\/\*"\]/members = ["crates\/*"]/' "$out/Cargo.toml"
for f in "$out"/crates/*/Cargo.toml; do
  sed -i.bak -e '/^conformance = /d' -e 's|path = "../../../crates/ng-relay"|path = "../ng-relay"|' "$f"
done
find "$out" -name '*.bak' -delete
# Tests that use the suite aren't part of a release build.
rm -f "$out/crates/ng-monitor/tests/end_to_end.rs"
echo "build tree in $out"
