#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Emulator smoke test of the Android tools TOGETHER, run from the host with `adb` connected.
#
# usage: android_smoke.sh <abi> <dir>
#   <dir> holds the three zips (each tool is released separately, but they run together):
#     viddown-native-cpython-<abi>-*.zip   viddown-native-ffmpeg-<abi>-*.zip   viddown-native-yt-dlp-*.zip
#   In CI the tools that changed are the fresh builds; the others are the already released ones.
#
# Executes the binaries from /data/local/tmp (shell user). That proves they run on Android's
# bionic libc; it does NOT prove they run from inside an app sandbox (nativeLibraryDir). That
# second check belongs to the instrumented test in the app repo.
# STATUS: written, not yet run; the first CI run decides whether it passes.
set -uo pipefail
ABI="${1:?abi}"; IN="${2:?dir with the cpython, ffmpeg and yt-dlp zips}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"; DEV=/data/local/tmp/viddown; PORT=8099
FAIL=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAIL=1; }
cleanup() { kill "${SRV:-0}" 2>/dev/null || true; adb reverse --remove "tcp:$PORT" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

PYV="$(python3 "$ROOT/scripts/manifest_get.py" version cpython)"; PYMM="${PYV%.*}"
YTV="$(python3 "$ROOT/scripts/manifest_get.py" version yt-dlp)"
FFV="$(python3 "$ROOT/scripts/manifest_get.py" version ffmpeg)"
OSV="$(python3 "$ROOT/scripts/manifest_get.py" version openssl)"

mkdir -p "$WORK/z" "$WORK/py" "$WORK/site" "$WORK/www"
for pat in "viddown-native-cpython-$ABI-*.zip" "viddown-native-ffmpeg-$ABI-*.zip" "viddown-native-yt-dlp-*.zip"; do
  # shellcheck disable=SC2086  # the glob is meant to expand
  z="$(ls "$IN"/$pat 2>/dev/null | head -n 1)"
  [ -n "$z" ] || { echo "FAIL  no zip matching $pat in $IN"; exit 1; }
  echo "using $(basename "$z")"
  unzip -q -o "$z" -d "$WORK/z"      # the three zips extract into one tree: jniLibs/<abi>, assets/
done
# The stdlib zip holds the CONTENTS of python3.X/ at its root, but Python looks for the stdlib in
# $PYTHONHOME/lib/python3.X/ - so it must be extracted there (the app must do the same).
mkdir -p "$WORK/py/lib/python$PYMM"
unzip -q "$WORK/z/assets/python-lib-$PYMM-$ABI.zip" -d "$WORK/py/lib/python$PYMM"
unzip -q "$WORK/z/assets/ytdlp-site-packages.zip" -d "$WORK/site"
adb shell "rm -rf $DEV; mkdir -p $DEV/home $DEV/tmp $DEV/out"
adb push -q "$WORK/z/jniLibs/$ABI" "$DEV/lib" >/dev/null
adb push -q "$WORK/py" "$DEV/py" >/dev/null
adb push -q "$WORK/site" "$DEV/site" >/dev/null
adb shell "chmod 755 $DEV/lib/*"

dev() {  # run a command on the device with the runtime environment
  adb shell "cd $DEV && export LD_LIBRARY_PATH=$DEV/lib PYTHONHOME=$DEV/py PYTHONPATH=$DEV/site HOME=$DEV/home TMPDIR=$DEV/tmp PYTHONDONTWRITEBYTECODE=1 SSL_CERT_FILE=$DEV/site/certifi/cacert.pem; $*" | tr -d '\r'   # stderr is NOT merged: old linkers print harmless warnings there
}
PY="$DEV/lib/libviddown_python.so"; FF="$DEV/lib/libffmpeg.so"; FP="$DEV/lib/libffprobe.so"

# 1. interpreter + native modules
out="$(dev "$PY -c 'import sys,ssl,zlib,hashlib; print(sys.version_info[:2], ssl.OPENSSL_VERSION)'")"
want_ver="(${PYMM%.*}, ${PYMM#*.})"
echo "$out"
[[ "$out" == *"$want_ver"* && "$out" == *"OpenSSL $OSV"* ]] \
  && pass "python $PYMM starts; ssl uses OpenSSL $OSV (built from source)" || fail "python/ssl check (want $want_ver, OpenSSL $OSV): $out"

# 2. yt-dlp version
out="$(dev "$PY -m yt_dlp --version")"; [ "$out" = "$YTV" ] && pass "yt-dlp reports $YTV" || fail "yt-dlp version: '$out' (want $YTV)"

# 2b. start-up speed: the shipped .pyc files and the lazy extractor index must be there and be the ones used.
# PYTHONDONTWRITEBYTECODE=1 is set by dev(), so a .pyc that is missing here stays missing: isfile() would say False.
out="$(dev "$PY -c 'import os, json.decoder, yt_dlp.utils; from yt_dlp.globals import LAZY_EXTRACTORS; import yt_dlp.extractor.extractors; print(os.path.isfile(json.decoder.__cached__), os.path.isfile(yt_dlp.utils.__cached__), LAZY_EXTRACTORS.value)'")"
[ "$out" = "True True True" ] && pass "stdlib and yt-dlp load from shipped .pyc; lazy extractors active" || fail "bytecode / lazy extractors check: '$out' (want 'True True True')"

# 3. ffmpeg / ffprobe start, LGPL build
out="$(dev "$FF -version | head -n 3")"; echo "$out"
[[ "$out" == *"ffmpeg version"*"$FFV"* ]] && pass "ffmpeg $FFV starts" || fail "ffmpeg version: $out"
dev "$FF -version" | grep -q -- "--enable-gpl" && fail "ffmpeg was built with --enable-gpl" || pass "ffmpeg built without --enable-gpl"
dev "$FP -version | head -n 1" | grep -q "ffprobe version" && pass "ffprobe starts" || fail "ffprobe did not start"

# 4. fixtures we generate ourselves (host ffmpeg is only a fixture generator, never shipped)
ffmpeg -loglevel error -y -f lavfi -i testsrc=size=320x240:rate=15 -f lavfi -i sine=frequency=440 -t 3 \
  -c:v libx264 -pix_fmt yuv420p -c:a aac -movflags +faststart "$WORK/www/test.mp4"
ffmpeg -loglevel error -y -i "$WORK/www/test.mp4" -c copy -f hls -hls_time 1 -hls_list_size 0 "$WORK/www/test.m3u8"
python3 "$ROOT/scripts/smoke/serve_fixtures.py" "$WORK/www" "$PORT" & SRV=$!
sleep 1; adb reverse "tcp:$PORT" "tcp:$PORT" >/dev/null
BASE="http://127.0.0.1:$PORT"

# 5. yt-dlp inspects URLs served by a server WE control and returns real format metadata
for f in test.mp4 test.m3u8; do
  dev "$PY -m yt_dlp -J --no-playlist --no-warnings $BASE/$f" > "$WORK/$f.json"
  python3 - "$WORK/$f.json" "$f" <<'PY' && pass "yt-dlp -J $f returned formats" || fail "yt-dlp -J $f: $(head -c 300 "$WORK/$f.json")"
import json, sys
d = json.load(open(sys.argv[1]))
fm = d.get("formats") or []
assert fm, "no formats"
print("   formats:", [(x.get("format_id"), x.get("ext"), x.get("height")) for x in fm][:4])
PY
done

# 6. yt-dlp download
# NOTE: no %(ext)s templates here - the device shell (/system/bin/sh) parses this string and rejects bare "(".
dev "$PY -m yt_dlp --no-warnings -o $DEV/out/dl.mp4 $BASE/test.mp4" >/dev/null
[ "$(dev "ls -l $DEV/out/dl.mp4 2>/dev/null | wc -l")" = "1" ] && pass "yt-dlp downloaded test.mp4" || fail "yt-dlp download produced no file"

# 7. ffmpeg: split + merge (remux, stream copy) and validate with ffprobe
dev "$FF -loglevel error -y -i $DEV/out/dl.mp4 -an -c copy $DEV/out/v.mp4 && $FF -loglevel error -y -i $DEV/out/dl.mp4 -vn -c copy $DEV/out/a.m4a && $FF -loglevel error -y -i $DEV/out/v.mp4 -i $DEV/out/a.m4a -c copy $DEV/out/merged.mp4"
dur="$(dev "$FP -v error -show_entries format=duration -of csv=p=0 $DEV/out/merged.mp4")"
streams="$(dev "$FP -v error -show_entries stream=codec_type -of csv=p=0 $DEV/out/merged.mp4" | sort | tr '\n' ' ')"
python3 -c "import sys; sys.exit(0 if float('$dur')>2 else 1)" 2>/dev/null && [[ "$streams" == *audio*video* ]] \
  && pass "ffmpeg merged video+audio (duration ${dur}s, streams: $streams)" || fail "merge validation failed: dur='$dur' streams='$streams'"

# 8. cancellation: kill a running yt-dlp and make sure nothing is left behind
dev "nohup $PY -m yt_dlp --no-warnings -o $DEV/out/slow.bin $BASE/slow.bin >/dev/null 2>&1 & echo started" >/dev/null
sleep 4
# `ps -A` does not exist on old Android (API 24): fall back to plain `ps`. Match the (truncated) process name.
viddown_pids() { adb shell "ps -A 2>/dev/null || ps" | tr -d '\r' | awk '/viddown_pyt/ {print $2}'; }
n_before="$(viddown_pids | wc -l)"
for pid in $(viddown_pids); do adb shell "kill -9 $pid" >/dev/null 2>&1; done; sleep 1
n_after="$(viddown_pids | wc -l)"
[ "${n_before:-0}" -ge 1 ] && [ "${n_after:-1}" -eq 0 ] && pass "cancel: process was running ($n_before) and is gone after kill" || fail "cancel test: before=$n_before after=$n_after"

echo; [ "$FAIL" = 0 ] && echo "SMOKE TEST PASSED for $ABI" || echo "SMOKE TEST FAILED for $ABI"
exit "$FAIL"
