#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Shared by build_deno_v8.sh and build_deno.sh. Source it after common.sh with ABI set.
# The recipe follows Termux's deno package (MIT), see patches/README.md.

# V8 needs a newer NDK than CPython does.
DENO_NDK_VERSION="${DENO_NDK_VERSION:-28.2.13676358}"

case "$ABI" in arm64-v8a|x86_64) ;; *) die "Deno is built for arm64-v8a and x86_64 only" ;; esac
HOST="$(abi_to_host "$ABI")"
HOST_U="${HOST//-/_}"

setup_deno_toolchain() {
  export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  [ -n "$ANDROID_HOME" ] || die "set ANDROID_HOME to an Android SDK (with cmdline-tools/latest)"
  NDK="$ANDROID_HOME/ndk/$DENO_NDK_VERSION"
  # not `yes | sdkmanager`: with pipefail the SIGPIPE of `yes` would fail the script
  [ -e "$NDK/source.properties" ] \
    || "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "ndk;$DENO_NDK_VERSION" < <(yes) >&2
  TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
  TARGET_CC="$TOOLCHAIN/bin/$HOST$ANDROID_API_LEVEL-clang"
  [ -x "$TARGET_CC" ] || die "NDK compiler missing: $TARGET_CC"
  export ANDROID_NDK_HOME="$NDK" ANDROID_NDK_ROOT="$NDK"
  export "CC_$HOST_U=$TARGET_CC" "CXX_$HOST_U=$TARGET_CC++" "AR_$HOST_U=$TOOLCHAIN/bin/llvm-ar"
  export "CARGO_TARGET_${HOST_U^^}_LINKER=$TARGET_CC"
  export "BINDGEN_EXTRA_CLANG_ARGS_$HOST_U=--target=$HOST$ANDROID_API_LEVEL --sysroot=$TOOLCHAIN/sysroot"
}

prepare_v8_crate() {  # prepare_v8_crate <dir>
  fetch_extract rusty-v8 "$1"
  apply_patches "$1" "$ROOT/patches/rusty-v8"
}
