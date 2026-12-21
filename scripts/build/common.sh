#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Shared helpers. Source this file; do not execute it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
SRC_DIR="${SRC_DIR:-$BUILD_DIR/sources}"
CACHE_DIR="${SOURCE_CACHE_DIR:-$ROOT/.cache/sources}"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
export ANDROID_API_LEVEL="${ANDROID_API_LEVEL:-24}"   # = minSdk of anything that consumes this bundle

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo "==> $*" >&2; }

abi_to_host() {
  case "$1" in
    arm64-v8a)   echo aarch64-linux-android ;;
    armeabi-v7a) echo arm-linux-androideabi ;;
    x86)         echo i686-linux-android ;;
    x86_64)      echo x86_64-linux-android ;;
    *) die "unknown ABI '$1' (use arm64-v8a, armeabi-v7a, x86, x86_64)" ;;
  esac
}

manifest_version() { python3 "$ROOT/scripts/manifest_get.py" version "$1"; }

# fetch_extract <component> <dest-dir>
# Fetches through the ordered, hash-verified source list (scripts/fetch_source.py),
# then unpacks with the top-level directory stripped. Provenance goes to $SRC_DIR.
fetch_extract() {
  local name="$1" dest="$2" archive
  say "fetching $name"
  python3 "$ROOT/scripts/fetch_source.py" --cache-dir "$CACHE_DIR" fetch "$name" --out "$SRC_DIR" >&2 \
    || die "could not fetch '$name' from any verified source (see log above)"
  archive="$(python3 "$ROOT/scripts/manifest_get.py" archive "$name" "$SRC_DIR")"
  rm -rf "$dest"; mkdir -p "$dest"
  tar -xf "$archive" -C "$dest" --strip-components=1
}

# load_android_env <HOST> <cpython-source-tree> [prefix]
# Re-uses CPython's own Android/android-env.sh so every component is built with exactly
# the NDK, API level and flags CPython is tested with. Source it ONCE per shell.
load_android_env() {
  export HOST="$1"
  export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  [ -n "$ANDROID_HOME" ] || die "set ANDROID_HOME to an Android SDK (with cmdline-tools/latest)"
  if [ -n "${3:-}" ]; then export PREFIX="$3"; fi
  # shellcheck disable=SC1091
  source "$2/Android/android-env.sh"
  # ndk and toolchain are defined by the sourced android-env.sh
  # shellcheck disable=SC2154
  export NDK_ROOT="$ndk" NDK_TOOLCHAIN="$toolchain"
}

# fetch_android_env <dir>: just CPython's Android/android-env.sh (the NDK + flags the other tools use).
fetch_android_env() {
  [ -f "$1/Android/android-env.sh" ] && return 0
  python3 "$ROOT/scripts/fetch_source.py" --cache-dir "$CACHE_DIR" fetch cpython --out "$SRC_DIR" >&2 || die "cannot fetch cpython"
  mkdir -p "$1"
  tar -xf "$(python3 "$ROOT/scripts/manifest_get.py" archive cpython "$SRC_DIR")" -C "$1" --strip-components=1 \
    --wildcards '*/Android/android-env.sh'
}

# apply_patches <source-tree> <patch-dir>: every *.patch / *.diff in name order, no fuzz, any failure is fatal.
apply_patches() {
  local p
  for p in "$2"/*.patch "$2"/*.diff; do
    [ -e "$p" ] || continue
    say "patch $(basename "$p")"
    patch -d "$1" -p1 --fuzz=0 --batch --forward --no-backup-if-mismatch -i "$p" >&2 \
      || die "patch does not match the source (upstream changed?): $p"
  done
}

# finalize_runtime_binary <binary> <jniLibs-dir> <lib-name> <ndk-toolchain> <host-triple>
# Strips the executable into <jniLibs-dir>/<lib-name> and checks that it only needs libraries Android has
# (plus libc++_shared.so, which is then shipped next to it).
finalize_runtime_binary() {
  local bin="$1" dir="$2" name="$3" tc="$4" host="$5" needed n headers
  [ -f "$bin" ] || die "expected build output missing: $bin"
  "$tc/bin/llvm-strip" -o "$dir/$name" "$bin"
  headers="$("$tc/bin/llvm-readelf" -h -d "$dir/$name")"
  case "$host" in
    aarch64-*) grep -q 'AArch64' <<<"$headers" || die "$name is not an arm64 binary" ;;
    x86_64-*)  grep -Eq 'X86-64|x86-64' <<<"$headers" || die "$name is not an x86_64 binary" ;;
  esac
  needed="$(sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p' <<<"$headers")"
  for n in $needed; do
    case "$n" in
      libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libz.so) ;;
      libc++_shared.so) cp "$tc/sysroot/usr/lib/$host/libc++_shared.so" "$dir/" ;;
      *) die "$name needs $n, which Android does not provide" ;;
    esac
  done
}

# patch_digests <patch-dir>...: provenance of the patches, written into the zip's metadata/.
patch_digests() {
  (cd "$ROOT/patches" && find "$@" -type f \( -name '*.patch' -o -name '*.diff' -o -name '*.h' \) | sort | xargs sha256sum)
}
