#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Cross-compile Node.js FROM SOURCE for Android, one ABI.
#   output: $DIST_DIR/node/<abi>/jniLibs/<abi>/libnode.so   (a PIE executable with a lib*.so name)
#
# usage: build_node.sh <arm64-v8a|x86_64>
#
# Android is not an official Node target: patches/node/ makes it build (see patches/README.md).
# STATUS: the patches apply to the pinned source; the cross-build itself is verified only by CI runs.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

ABI="${1:?usage: build_node.sh <abi>}"
case "$ABI" in arm64-v8a) NODE_ARCH=arm64 ;; x86_64) NODE_ARCH=x64 ;; *) die "Node is built for arm64-v8a and x86_64 only" ;; esac
HOST="$(abi_to_host "$ABI")"
W="$BUILD_DIR/work/$ABI/node-build"
OUT="$DIST_DIR/node/$ABI"
rm -rf "$W" "$OUT"; mkdir -p "$W" "$OUT/jniLibs/$ABI" "$OUT/metadata"

CPY="$BUILD_DIR/work/$ABI/cpython-env"
fetch_android_env "$CPY"
fetch_extract node "$W/src"
apply_patches "$W/src" "$ROOT/patches/node"

# V8's build tools run on this machine and need the clang that this V8 pins (hash-verified).
pin="$(python3 "$ROOT/scripts/build/v8_host_clang.py" "$W/src/deps/v8/DEPS")"
object="${pin% *}"; sum="${pin#* }"
archive="$ROOT/.cache/toolchains/$(basename "$object")"
mkdir -p "$(dirname "$archive")" "$W/llvm-host"
if ! echo "$sum  $archive" | sha256sum -c --status 2>/dev/null; then
  say "host clang $object"
  curl --fail --location --retry 3 -o "$archive" "https://commondatastorage.googleapis.com/chromium-browser-clang/$object"
  echo "$sum  $archive" | sha256sum -c --status || die "host clang: sha256 mismatch"
fi
tar -xf "$archive" -C "$W/llvm-host"

load_android_env "$HOST" "$CPY"
# android-env's CFLAGS/LDFLAGS are meant for autotools builds; gyp would hand some of them to host tools.
unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
export CFLAGS="-I$ROOT/patches/node/stubs"
if ((ANDROID_API_LEVEL < 28)); then CFLAGS+=" -Daligned_alloc=memalign"; fi   # not in bionic before API 28
export LDFLAGS="-Wl,-z,max-page-size=16384"                                   # 16 KB page devices
export CC_host="$W/llvm-host/bin/clang" CXX_host="$W/llvm-host/bin/clang++" LINK_host="$W/llvm-host/bin/clang++"
export GYP_DEFINES="target_arch=$NODE_ARCH v8_target_arch=$NODE_ARCH android_target_arch=$NODE_ARCH host_os=linux OS=android android_ndk_path=$NDK_ROOT"
export PATH="$NDK_TOOLCHAIN/bin:$PATH"

CONFIG_ARGS=(--dest-cpu="$NODE_ARCH" --dest-os=android --cross-compiling --openssl-no-asm --partly-static
             --with-intl=small-icu --without-npm --without-corepack --ninja)
cd "$W/src" || exit 1
say "configure Node $(manifest_version node) for $ABI"
./configure "${CONFIG_ARGS[@]}"
ninja -C out/Release -j "${NODE_JOBS:-$CPU_COUNT}" node

finalize_runtime_binary out/Release/node "$OUT/jniLibs/$ABI" libnode.so "$NDK_TOOLCHAIN" "$HOST"
printf '%s\n' "./configure ${CONFIG_ARGS[*]}" > "$OUT/metadata/node-configure-$ABI.txt"
patch_digests node > "$OUT/metadata/node-patches.sha256"
cp "$ROOT/patches/node/LICENSE.node-android" "$ROOT/patches/LICENSE.termux-packages.md" "$OUT/metadata/"
echo "${NDK_ROOT##*/}" > "$OUT/metadata/ndk-version.txt"
say "done: $OUT"
