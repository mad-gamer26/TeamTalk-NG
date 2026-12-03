#!/bin/sh
# Builds the library for iPhones and the Simulator: TTNGServices.xcframework
# beside this script (not kept in git). Only the functions in ownmonitor.h
# are exported, so nothing meets AudioNet's engine, which is Rust too.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/Library/Caches/ttng-ownmonitor}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
grep -oE '(ownmonitor|ttng)_[a-z0-9_]*\(' "$here/ownmonitor.h" | tr -d '(' | sed 's/^/_/' | sort -u > "$work/exports"
args=""
for t in aarch64-apple-ios:iphoneos:arm64-apple-ios17.0 aarch64-apple-ios-sim:iphonesimulator:arm64-apple-ios17.0-simulator; do
    triple=${t%%:*}; rest=${t#*:}; sdk=${rest%%:*}; target=${rest#*:}
    cargo build --release --manifest-path "$here/Cargo.toml" --target "$triple"
    mkdir -p "$work/$sdk"
    xcrun -sdk "$sdk" clang -target "$target" -r -nostdlib \
        -Wl,-force_load,"$CARGO_TARGET_DIR/$triple/release/libownmonitor.a" \
        -Wl,-exported_symbols_list,"$work/exports" -o "$work/$sdk/ownmonitor.o"
    xcrun ar rcs "$work/$sdk/libownmonitor.a" "$work/$sdk/ownmonitor.o"
    args="$args -library $work/$sdk/libownmonitor.a"
done
rm -rf "$here/TTNGServices.xcframework"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $args -output "$here/TTNGServices.xcframework" >/dev/null
echo "Built $here/TTNGServices.xcframework"
