#!/bin/sh
# A copy of the sources for building releases on another machine (the PC,
# the Mac): without the conformance suite, which needs TeamTalk NG's source
# tree beside it. Usage: scripts/build-tree.sh OUT_DIR
set -eu
out=${1:?usage: build-tree.sh OUT_DIR}
root=$(cd "$(dirname "$0")/.." && pwd)
rm -rf "$out"
mkdir -p "$out"
(cd "$root" && git archive HEAD) | tar -x -C "$out"
# Uncommitted changes too (a build of the working tree).
(cd "$root" && git diff HEAD --binary) | (cd "$out" && git apply --allow-empty 2>/dev/null || true)
rm -rf "$out/conformance" "$out/.cargo"
sed -i.bak 's/members = \["conformance", "crates\/\*"\]/members = ["crates\/*"]/' "$out/Cargo.toml"
for f in "$out"/crates/*/Cargo.toml; do
  sed -i.bak '/^conformance = /d' "$f"
done
find "$out" -name '*.bak' -delete
# Tests that use the suite aren't part of a release build.
rm -f "$out/crates/ng-monitor/tests/end_to_end.rs"
echo "build tree in $out"
