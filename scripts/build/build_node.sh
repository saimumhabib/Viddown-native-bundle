#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build Node.js FROM SOURCE (V8 included) for one Android ABI. The result is ONE executable that the app starts as a
# process, packaged under a lib*.so name so Android installs it into nativeLibraryDir (like the CPython launcher):
#   $DIST_DIR/node/<abi>/jniLibs/<abi>/libviddown_node.so   (+ metadata/)
#
# usage: build_node.sh <abi>      arm64-v8a | x86_64 | armeabi-v7a | x86
#
# How: Node's own `android-configure <ndk> <api> <arch>` sets up the NDK toolchain and runs Node's configure for Android.
# We do not edit that script (its text differs between Node versions). A small shim in front of configure.py appends our
# size/speed options from $NODE_EXTRA_CONFIGURE_FLAGS (a flag the pinned source does not know is dropped, not fatal);
# then `make`. Environment hygiene as in build_python.sh: the NDK variables are loaded in a subshell only to learn
# where the NDK is; Node's build then runs with a clean environment (its host tools must use the host compiler).
# 32-bit ABIs need a 32-bit host toolchain for V8's snapshot generator (gcc-multilib / g++-multilib).
#
# Environment: NODE_INTL=none|small-icu (default none: no ICU, about 30 MB smaller, no Intl / String.normalize).
# STATUS: written, NOT yet run. The first CI run decides.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

unset CC CXX AR AS LD NM RANLIB READELF STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS \
      PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR

ABI="${1:?usage: build_node.sh <abi>}"
HOST="$(abi_to_host "$ABI")"
JSRT="$ROOT/scripts/build/jsrt.py"
NODE_ARCH="$(python3 "$JSRT" node-arch "$ABI")"
W="$BUILD_DIR/work/$ABI/node"
OUT="$DIST_DIR/node/$ABI"
rm -rf "$OUT"; mkdir -p "$OUT/jniLibs/$ABI" "$OUT/metadata"

# Only CPython's Android/android-env.sh is needed to know the NDK (same pinned NDK as every other tool).
CPY="$BUILD_DIR/work/$ABI/cpython-env"
if [ ! -f "$CPY/Android/android-env.sh" ]; then
  python3 "$ROOT/scripts/fetch_source.py" --cache-dir "$CACHE_DIR" fetch cpython --out "$SRC_DIR" >&2 || die "cannot fetch cpython"
  mkdir -p "$CPY"
  tar -xf "$(python3 "$ROOT/scripts/manifest_get.py" archive cpython "$SRC_DIR")" -C "$CPY" --strip-components=1 --wildcards '*/Android/android-env.sh'
fi
fetch_extract node "$W"
NODEV="$(manifest_version node)"

# ---------------------------------------------------------------- 1. where is the NDK (subshell; nothing leaks out)
NDK_ROOT="$( (load_android_env "$HOST" "$CPY" >&2 && echo "$NDK_ROOT") )" || die "could not load the Android NDK environment"
[ -n "$NDK_ROOT" ] || die "the NDK environment did not name an NDK"
NDK_BIN="$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin"
[ -d "$NDK_BIN" ] || die "NDK toolchain directory not found: $NDK_BIN"
say "Node.js $NODEV for $ABI ($NODE_ARCH), NDK $NDK_ROOT, API $ANDROID_API_LEVEL"

cd "$W" || exit 1
for p in "$ROOT"/patches/node/*.patch; do      # optional hook for fixes found by CI; none are needed so far
  [ -e "$p" ] || continue
  say "applying $(basename "$p")"; patch -p1 -s -i "$p"
done

# ---------------------------------------------------------------- 2. configure options
[ -f android-configure ] || die "this Node.js source has no android-configure (is it still supported?)"
say "android-configure of this Node.js version (kept in the log on purpose):"
sed 's/^/    | /' android-configure >&2

./configure --help > "$W/configure-help.txt" 2>&1 || die "./configure --help failed"
wanted=("--with-intl=${NODE_INTL:-none}" --without-inspector --without-npm --without-corepack --without-report \
        --without-amaro --without-sqlite --disable-single-executable-application)
mapfile -t extra < <(python3 "$JSRT" filter-flags "$W/configure-help.txt" -- "${wanted[@]}")
export NODE_EXTRA_CONFIGURE_FLAGS="${extra[*]}"
say "extra configure flags: $NODE_EXTRA_CONFIGURE_FLAGS"
python3 "$JSRT" install-configure-shim "$W" || die "cannot put the configure shim in place (see above)"   # after --help: that needed the real script

# 16 KB-page-size aligned segments (Android 15+ devices, Google Play); the linker reads LDFLAGS when make links.
export LDFLAGS="-Wl,-z,max-page-size=16384"

# Host tools (torque, mksnapshot, ...) run on the build machine, so they need the host compiler. Without CC_host/CXX_host
# Node falls back to CC/CXX, which android-configure points at the NDK clang (at API 24 that fails on backtrace()).
# This must be set BEFORE configure: it also reads host_arch from CC_host. 32-bit targets need 32-bit host tools.
case "$ABI" in
  armeabi-v7a|x86) export CC_host="gcc -m32" CXX_host="g++ -m32" ;;
  *)               export CC_host="gcc" CXX_host="g++" ;;
esac
say "host compiler: $CC_host / $CXX_host"

# ---------------------------------------------------------------- 3. configure + build
chmod +x android-configure
./android-configure "$NDK_ROOT" "$ANDROID_API_LEVEL" "$NODE_ARCH"
[ -f config.gypi ] || die "android-configure finished but did not run Node's configure (no config.gypi); its text is in the log above"
if [ -n "$NODE_EXTRA_CONFIGURE_FLAGS" ] && [ -f config.status ] && ! grep -q -- "${extra[0]}" config.status; then
  say "WARNING: config.status does not show our extra flags; check that the shim was used"
fi
make -j "$(nproc)"

BIN="$W/out/Release/node"
[ -f "$BIN" ] || BIN="$W/node"
[ -f "$BIN" ] || die "the build finished but produced no node executable"

# ---------------------------------------------------------------- 4. strip, check, stage
cp "$BIN" "$OUT/jniLibs/$ABI/libviddown_node.so"
"$NDK_BIN/llvm-strip" --strip-unneeded "$OUT/jniLibs/$ABI/libviddown_node.so"
python3 "$JSRT" elf-check "$OUT/jniLibs/$ABI/libviddown_node.so" "$ABI" --report "$OUT/metadata/node-elf-$ABI.json" >&2 \
  || die "the node executable is not a valid Android $ABI executable (see above)"

{
  echo "node $NODEV for $ABI"
  echo "android-configure args: <ndk> $ANDROID_API_LEVEL $NODE_ARCH"
  echo "extra configure flags: $NODE_EXTRA_CONFIGURE_FLAGS"
  echo "linker flags: $LDFLAGS"
} > "$OUT/metadata/node-configure-$ABI.txt"
size="$(stat -c %s "$OUT/jniLibs/$ABI/libviddown_node.so")"
python3 - "$OUT/metadata/build.json" "$NODEV" "$ABI" "$NODE_EXTRA_CONFIGURE_FLAGS" "$size" <<'PY'
import json, sys
out, ver, abi, flags, size = sys.argv[1:6]
json.dump({"tool": "node", "node": ver, "abi": abi, "extra_configure_flags": flags.split(), "binary_bytes": int(size),
           "v8": "built from source as part of Node.js (deps/v8)", "openssl": "Node's bundled OpenSSL, built without assembly"},
          open(out, "w"), indent=2)
PY
say "done: $OUT ($size bytes)"
