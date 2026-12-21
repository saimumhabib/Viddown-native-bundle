#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Step 1 of 2 for Deno: compile V8 FROM SOURCE for one Android ABI.
#   output: $DIST_DIR/deno-v8/<abi>/{librusty_v8.a, src_binding.rs}
# It takes hours, so it is a CI job of its own and its output is cached.
#
# usage: build_deno_v8.sh <arm64-v8a|x86_64>      needs rustup and LIBCLANG_PATH (clang >= 21)
#
# V8's build downloads Google's clang, gn/ninja and Debian sysroots (build tools, never shipped) and clones
# Chromium's android_platform and catapult helper scripts.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
ABI="${1:?usage: build_deno_v8.sh <abi>}"
source "$(dirname "${BASH_SOURCE[0]}")/deno_common.sh"
[ -n "${LIBCLANG_PATH:-}" ] || die "set LIBCLANG_PATH to the lib directory of clang 21 or newer"

W="$BUILD_DIR/work/$ABI/deno-v8"
OUT="$DIST_DIR/deno-v8/$ABI"
rm -rf "$W" "$OUT"; mkdir -p "$W" "$OUT"
setup_deno_toolchain
prepare_v8_crate "$W/v8"

cd "$W/v8" || exit 1
ln -sfn "$NDK" third_party/android_ndk     # or build.rs downloads a second NDK
export V8_FROM_SOURCE=1
export EXTRA_GN_ARGS="android_ndk_api_level=$ANDROID_API_LEVEL android_ndk_root=\"$NDK\" android_ndk_version=\"r28\" use_jumbo_build=true"
export BINDGEN_EXTRA_CLANG_ARGS="--target=$HOST$ANDROID_API_LEVEL --sysroot=$TOOLCHAIN/sysroot"
rustup target add "$HOST"
cargo build --release --features simdutf --target "$HOST"

cp "target/$HOST/release/gn_out/obj/librusty_v8.a" "target/$HOST/release/gn_out/src_binding.rs" "$OUT/"
say "done: $OUT"
