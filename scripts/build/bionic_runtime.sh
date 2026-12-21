#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Put Android's dynamic linker and system libraries (from an official emulator system image) into /system,
# so that THIS Linux machine can run an Android executable (arm64 ones through qemu-user). Needed once, to
# let Deno generate its V8 snapshot. Build tool only, never shipped.
#
# usage: bionic_runtime.sh <arm64-v8a|x86_64>
# It writes /system with sudo, so it only runs on CI (or with ALLOW_SYSTEM_DIR=1).
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
ABI="${1:?usage: bionic_runtime.sh <abi>}"
[ "${CI:-}" = "true" ] || [ "${ALLOW_SYSTEM_DIR:-}" = "1" ] || die "refusing to write /system outside CI (ALLOW_SYSTEM_DIR=1 overrides)"
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$ANDROID_HOME" ] || die "set ANDROID_HOME"

API="${BIONIC_API:-28}"     # newest images keep the linker inside APEX containers
"$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "system-images;android-$API;default;$ABI" < <(yes) >&2
img="$ANDROID_HOME/system-images/android-$API/default/$ABI/system.img"
[ -f "$img" ] || die "no system.img at $img"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
if [ "$(head -c 4 "$img" | od -An -tx1 | tr -d ' \n')" = "3aff26ed" ]; then   # Android sparse image
  simg2img "$img" "$T/system.raw"; img="$T/system.raw"
fi
prefix=""
debugfs -R "stat /bin/linker64" "$img" 2>/dev/null | grep -q Inode || prefix="/system"   # system-as-root images
mkdir "$T/lib64"
debugfs -R "dump $prefix/bin/linker64 $T/linker64" "$img"
debugfs -R "rdump $prefix/lib64 $T" "$img" >/dev/null
[ -s "$T/linker64" ] && [ -s "$T/lib64/libc.so" ] || die "could not extract linker64 / libc.so from $img"
sudo mkdir -p /system/bin /system/lib64
sudo cp "$T/linker64" /system/bin/linker64
sudo cp -r "$T/lib64/." /system/lib64/
sudo chmod 755 /system/bin/linker64
say "bionic runtime (API $API, $ABI) is in /system"
