#!/bin/sh
# Xcode pre-build phase: the Glass Act pin check, then Glass Act's own Rust AV1 build for this platform.
set -eu
# Xcode's script PATH has no Homebrew; rustup from Homebrew is keg-only.
PATH="/opt/homebrew/opt/rustup/bin:$PATH:${CARGO_HOME:-$HOME/.cargo}/bin"
export PATH
"$SRCROOT/scripts/check-glassact.sh"
# The Mac version (Mac Catalyst): Glass Act's build-rust knows macOS and iOS only, and Xcode calls a Catalyst build
# "macosx", so the Rust library is built here for the Catalyst target, into .build/rust/maccatalyst (project.yml's
# LIBRARY_SEARCH_PATHS for the Mac). Same cargo environment as build-rust's.
if [ "${IS_MACCATALYST:-NO}" = YES ]; then
    glass="$SRCROOT/../vendor/glassact"
    t=aarch64-apple-ios-macabi
    rustup target list --installed 2>/dev/null | grep -qx "$t" || rustup target add "$t"
    env -i HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} \
        IPHONEOS_DEPLOYMENT_TARGET=27.0 \
        cargo build --quiet --release --manifest-path "$glass/rust/av1/Cargo.toml" --target "$t"
    mkdir -p "$glass/.build/rust/maccatalyst"
    lib="$glass/rust/av1/target/$t/release/libglassact_av1.a"
    cmp -s "$lib" "$glass/.build/rust/maccatalyst/libglassact_av1.a" || cp "$lib" "$glass/.build/rust/maccatalyst/libglassact_av1.a"
    exit 0
fi
exec "$SRCROOT/../vendor/glassact/scripts/build-rust" --xcode
