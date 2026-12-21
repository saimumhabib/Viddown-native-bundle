#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build Deno FROM SOURCE (Rust, `cargo build --locked`) for one Android ABI. ONE executable, packaged under a lib*.so
# name so Android installs it into nativeLibraryDir:
#   $DIST_DIR/deno/<abi>/jniLibs/<abi>/libviddown_deno.so   (+ metadata/, licenses/)
#
# usage: build_deno.sh <abi>      arm64-v8a | x86_64 | armeabi-v7a | x86
#
# V8 is NOT built here. Deno links Google's V8 through the `v8` crate (rusty_v8); the Deno project publishes that
# static library per target, built with V8's own optimised toolchain. Building V8 ourselves without that toolchain
# would give a bigger and slower binary, so (as decided for this repo) we use the official library. This script checks
# FIRST that the release matching the pinned Deno actually has a library for this ABI; if it has not, the ABI is
# skipped with a clear message (exit 0, `built=false` in $GITHUB_OUTPUT) instead of failing after an hour.
#
# Size / speed: fat LTO, one codegen unit, opt-level s (JavaScript runs inside V8, the Rust code around it is glue),
# stripped. Override with DENO_OPT_LEVEL=3 for speed over size. Linker: NDK clang, 16 KB-page aligned segments.
#
# Environment hygiene (see build_python.sh): the NDK's generic CC/CFLAGS/LDFLAGS must NOT be set while cargo runs,
# because Deno's build scripts are compiled for THIS machine. Only target-specific variables are exported.
# STATUS: written, NOT yet run. Expect fixes after the first CI run.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

unset CC CXX AR AS LD NM RANLIB READELF STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS \
      PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR

ABI="${1:?usage: build_deno.sh <abi>}"
HOST="$(abi_to_host "$ABI")"
JSRT="$ROOT/scripts/build/jsrt.py"
RUST_TARGET="$(python3 "$JSRT" rust-target "$ABI")"
W="$BUILD_DIR/work/$ABI/deno"
OUT="$DIST_DIR/deno/$ABI"
rm -rf "$OUT"; mkdir -p "$OUT/jniLibs/$ABI" "$OUT/metadata" "$OUT/licenses/deno-crates"
github_output() { [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1" >> "$GITHUB_OUTPUT"; }

CPY="$BUILD_DIR/work/$ABI/cpython-env"
if [ ! -f "$CPY/Android/android-env.sh" ]; then
  python3 "$ROOT/scripts/fetch_source.py" --cache-dir "$CACHE_DIR" fetch cpython --out "$SRC_DIR" >&2 || die "cannot fetch cpython"
  mkdir -p "$CPY"
  tar -xf "$(python3 "$ROOT/scripts/manifest_get.py" archive cpython "$SRC_DIR")" -C "$CPY" --strip-components=1 --wildcards '*/Android/android-env.sh'
fi
fetch_extract deno "$W"
DENOV="$(manifest_version deno)"
cd "$W" || exit 1
[ -f Cargo.lock ] || die "the Deno source has no Cargo.lock"

# ---------------------------------------------------------------- 1. is there an official V8 library for this ABI?
V8V="$(python3 "$JSRT" v8-version Cargo.lock)" || die "cannot read the v8 crate version from Cargo.lock"
say "Deno $DENOV links the v8 crate $V8V; looking for its static library for $RUST_TARGET"
rc=0
python3 "$JSRT" v8-check "$V8V" "$ABI" --out "$OUT/metadata/v8-assets.json" || rc=$?
case "$rc" in
  0) ;;
  3) say "SKIPPED: Deno for $ABI cannot be built (no official V8 library for $RUST_TARGET in rusty_v8 v$V8V)"
     echo "deno $DENOV for $ABI: skipped, rusty_v8 v$V8V publishes no static V8 library for $RUST_TARGET" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
     github_output "built=false"; exit 0 ;;
  *) die "could not check the V8 library (exit $rc)" ;;
esac

for p in "$ROOT"/patches/deno/*.patch; do     # optional hook for fixes found by CI; none are needed so far
  [ -e "$p" ] || continue
  say "applying $(basename "$p")"; patch -p1 -s -i "$p"
done

# ---------------------------------------------------------------- 2. Rust toolchain exactly as the Deno source asks (rust-toolchain.toml)
command -v rustup >/dev/null || die "rustup is not installed"
rustup toolchain install --profile minimal >&2 || true       # reads rust-toolchain.toml (older rustup installs on first use)
rustup target add "$RUST_TARGET" >&2 || die "cannot add the Rust target $RUST_TARGET"
RUSTC_V="$(rustc --version)"; CARGO_V="$(cargo --version)"
say "$RUSTC_V / $CARGO_V"

# ---------------------------------------------------------------- 3. NDK compilers as TARGET-SPECIFIC variables, then cargo
# NOTE: errexit is ignored inside a subshell that is followed by `||`, so every step here says `|| exit 1` itself.
(
  load_android_env "$HOST" "$CPY" >&2 || exit 1
  [ -n "${CC:-}" ] || { echo "ERROR: the NDK environment did not set CC" >&2; exit 1; }
  T_CC="$CC"; T_CXX="$CXX"; T_AR="$AR"; T_NDK="$NDK_ROOT"
  unset CC CXX AR AS LD NM RANLIB READELF STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
  tu="${RUST_TARGET//-/_}"; TU="${tu^^}"
  export "CC_$tu=$T_CC" "CXX_$tu=$T_CXX" "AR_$tu=$T_AR"
  export "CARGO_TARGET_${TU}_LINKER=$T_CC"
  export "CARGO_TARGET_${TU}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384"
  export ANDROID_NDK="$T_NDK" ANDROID_NDK_HOME="$T_NDK" ANDROID_NDK_ROOT="$T_NDK"   # cmake-based -sys crates look here
  export CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_OPT_LEVEL="${DENO_OPT_LEVEL:-s}" \
         CARGO_PROFILE_RELEASE_STRIP=symbols CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_INCREMENTAL=false
  say "cargo build --release --locked --target $RUST_TARGET (opt-level ${DENO_OPT_LEVEL:-s}, fat LTO)"
  cargo build --release --locked --target "$RUST_TARGET" --bin deno || exit 1
  # licences of every crate that ends up in the binary (name, version, SPDX expression)
  { echo "# Rust crates linked into deno ($RUST_TARGET), from Cargo.lock: name version | licence"
    cargo tree --locked --offline --target "$RUST_TARGET" -e normal --prefix none --format '{p} | {l}' | sort -u
  } > "$OUT/licenses/deno-crates/CRATES.txt" || exit 1
) || die "cargo build failed (see the log above)"

BIN="$W/target/$RUST_TARGET/release/deno"
[ -f "$BIN" ] || die "the build finished but produced no deno executable"

# ---------------------------------------------------------------- 4. check, stage
cp "$BIN" "$OUT/jniLibs/$ABI/libviddown_deno.so"
python3 "$JSRT" elf-check "$OUT/jniLibs/$ABI/libviddown_deno.so" "$ABI" --report "$OUT/metadata/deno-elf-$ABI.json" >&2 \
  || die "the deno executable is not a valid Android $ABI executable (see above)"
size="$(stat -c %s "$OUT/jniLibs/$ABI/libviddown_deno.so")"
python3 - "$OUT/metadata/build.json" "$DENOV" "$ABI" "$RUST_TARGET" "$V8V" "$RUSTC_V" "$CARGO_V" "${DENO_OPT_LEVEL:-s}" "$size" \
          "$(python3 "$JSRT" sha256 Cargo.lock)" "$OUT/metadata/v8-assets.json" <<'PY'
import json, sys
out, ver, abi, target, v8, rustc, cargo, opt, size, lock_sha, v8_json = sys.argv[1:12]
json.dump({"tool": "deno", "deno": ver, "abi": abi, "rust_target": target, "rustc": rustc, "cargo": cargo,
           "cargo_profile": {"lto": "fat", "codegen-units": 1, "opt-level": opt, "strip": "symbols"},
           "crates": "all pinned by the source's Cargo.lock (sha256 below), built with --locked",
           "cargo_lock_sha256": lock_sha, "binary_bytes": int(size),
           "v8": {"crate": v8, "how": "static library published by the Deno project (rusty_v8), NOT built here",
                  "assets": json.load(open(v8_json))["assets"]}},
          open(out, "w"), indent=2)
PY
github_output "built=true"
say "done: $OUT ($size bytes)"
