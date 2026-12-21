#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Step 2 of 2 for Deno: build the deno executable FROM SOURCE against the V8 of step 1.
#   output: $DIST_DIR/deno/<abi>/jniLibs/<abi>/libdeno.so   (a PIE executable with a lib*.so name)
#
# usage: build_deno.sh <arm64-v8a|x86_64> <dir with librusty_v8.a and src_binding.rs>
#
# Deno normally makes its V8 snapshot inside its build script, which cannot work when cross-compiling. So,
# as Termux does: (a) build the snapshot code as an Android program, (b) run it here on Android's own libc
# (bionic_runtime.sh; arm64 through qemu-user), (c) build deno with that snapshot.
# STATUS: the patches apply to the pinned sources; the build itself is verified only by CI runs.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
ABI="${1:?usage: build_deno.sh <abi> <v8 dir>}"
V8_OUT="$(cd "${2:?usage: build_deno.sh <abi> <v8 dir>}" && pwd)"
source "$(dirname "${BASH_SOURCE[0]}")/deno_common.sh"
[ -s "$V8_OUT/librusty_v8.a" ] && [ -s "$V8_OUT/src_binding.rs" ] || die "no V8 build in $V8_OUT (run build_deno_v8.sh)"

W="$BUILD_DIR/work/$ABI/deno-build"
OUT="$DIST_DIR/deno/$ABI"
rm -rf "$W" "$OUT"; mkdir -p "$W/snapshot-out" "$OUT/jniLibs/$ABI" "$OUT/metadata"
setup_deno_toolchain
fetch_extract deno "$W/deno"
prepare_v8_crate "$W/v8"
apply_patches "$W/deno" "$ROOT/patches/deno"
printf '\n[patch.crates-io]\nv8 = { path = "../v8" }\n' >> "$W/deno/Cargo.toml"

# C and C++ dependencies built with cmake need the NDK toolchain file.
cat > "$W/android.toolchain.cmake" <<CMAKE
set(ANDROID_ABI "$ABI")
set(ANDROID_PLATFORM "android-$ANDROID_API_LEVEL")
include("$NDK/build/cmake/android.toolchain.cmake")
CMAKE
export "CMAKE_TOOLCHAIN_FILE_$HOST_U=$W/android.toolchain.cmake"
export CMAKE_POLICY_VERSION_MINIMUM=3.5
# compiler-rt builtins (__clear_cache and friends) and 16 KB pages. Not RUSTFLAGS: that would replace
# the flags Deno's own .cargo/config.toml sets.
export "CARGO_TARGET_${HOST_U^^}_RUSTFLAGS=-C link-arg=$("$TARGET_CC" -print-libgcc-file-name) -C link-arg=-Wl,-z,max-page-size=16384"
export "RUSTY_V8_ARCHIVE_${HOST_U^^}=$V8_OUT/librusty_v8.a"
export "RUSTY_V8_SRC_BINDING_PATH_${HOST_U^^}=$V8_OUT/src_binding.rs"
export DENO_SKIP_CROSS_BUILD_CHECK=1

cd "$W/deno" || exit 1
rustup target add "$HOST"

say "(a) snapshot generator for $HOST"
cp -a cli/snapshot "$W/snapshot.orig"
mkdir cli/snapshot/src
mv cli/snapshot/build.rs cli/snapshot/src/main.rs
mv cli/snapshot/shared.rs cli/snapshot/src/shared.rs
rm cli/snapshot/lib.rs
patch -p1 --fuzz=0 --batch --forward --no-backup-if-mismatch -i "$ROOT/patches/deno/snapshot/deno-snapshot-build-generator.diff"
CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
  cargo build --release --target "$HOST" --manifest-path cli/snapshot/Cargo.toml

say "(b) generate the snapshot on bionic"
bash "$ROOT/scripts/build/bionic_runtime.sh" "$ABI"
gen="$W/deno/target/$HOST/release/deno_snapshots"
run=()
[ "$ABI" = "arm64-v8a" ] && run=(qemu-aarch64-static)
env -i PATH="$PATH" HOME="$W" ANDROID_ROOT=/system ANDROID_DATA="$W" \
  LD_LIBRARY_PATH="$TOOLCHAIN/sysroot/usr/lib/$HOST" \
  OUT_DIR="$W/snapshot-out" TARGET="$HOST" "${run[@]}" "$gen"
[ -s "$W/snapshot-out/CLI_SNAPSHOT.bin" ] || die "the snapshot generator produced no CLI_SNAPSHOT.bin"

say "(c) deno $(manifest_version deno) for $HOST"
rm -rf cli/snapshot; cp -a "$W/snapshot.orig" cli/snapshot
patch -p1 --fuzz=0 --batch --forward --no-backup-if-mismatch -i "$ROOT/patches/deno/snapshot/0003-use-prebuilt-snapshot.patch"
export DENO_PREBUILT_CLI_SNAPSHOT="$W/snapshot-out/CLI_SNAPSHOT.bin"
cargo build --release --target "$HOST" -p deno --bin deno

finalize_runtime_binary "target/$HOST/release/deno" "$OUT/jniLibs/$ABI" libdeno.so "$TOOLCHAIN" "$HOST"
patch_digests deno rusty-v8 > "$OUT/metadata/deno-patches.sha256"
cp "$ROOT/patches/rusty-v8/LICENSE.V8" "$ROOT/patches/rusty-v8/LICENSE.rusty_v8" "$ROOT/patches/LICENSE.termux-packages.md" "$OUT/metadata/"
echo "$DENO_NDK_VERSION" > "$OUT/metadata/ndk-version.txt"
say "done: $OUT"
