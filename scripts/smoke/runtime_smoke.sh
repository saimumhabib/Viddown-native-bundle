#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Emulator smoke test of ONE JavaScript runtime, run from the host with `adb` connected.
#
# usage: runtime_smoke.sh <node|deno> <abi> <dir>
#   <dir> holds viddown-native-<runtime>-<abi>-*.zip, the cpython zip for the ABI and the yt-dlp zip.
#
# Checks: it starts and reports its version; runs a script from stdin with NOTHING on stderr (yt-dlp treats
# stderr output of deno as failure); loads the yt-dlp-ejs solver code (if the yt-dlp zip has it); yt-dlp detects it. It does NOT solve a
# real YouTube challenge (needs YouTube, which CI addresses are often blocked from).
set -uo pipefail
RT="${1:?node|deno}"; ABI="${2:?abi}"; IN="${3:?dir with the zips}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"; DEV=/data/local/tmp/viddown-js; FAIL=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAIL=1; }
trap 'rm -rf "$WORK"' EXIT
case "$RT" in
  node) RUN_ARGS="-" ;;
  # the options yt-dlp itself passes to deno
  deno) RUN_ARGS="run --ext=js --no-code-cache --no-prompt --no-remote --no-lock --node-modules-dir=none --no-config --no-npm --cached-only -" ;;
  *) echo "unknown runtime $RT"; exit 2 ;;
esac
VER="$(python3 "$ROOT/scripts/manifest_get.py" version "$RT")"
PYV="$(python3 "$ROOT/scripts/manifest_get.py" version cpython)"; PYMM="${PYV%.*}"

mkdir -p "$WORK/z" "$WORK/py/lib/python$PYMM" "$WORK/site"
for pat in "viddown-native-$RT-$ABI-*.zip" "viddown-native-cpython-$ABI-*.zip" "viddown-native-yt-dlp-*.zip"; do
  # shellcheck disable=SC2086  # the glob is meant to expand
  z="$(ls "$IN"/$pat 2>/dev/null | head -n 1)"
  [ -n "$z" ] || { echo "FAIL  no zip matching $pat in $IN"; exit 1; }
  echo "using $(basename "$z")"
  unzip -q -o "$z" -d "$WORK/z"
done
unzip -q "$WORK/z/assets/python-lib-$PYMM-$ABI.zip" -d "$WORK/py/lib/python$PYMM"
unzip -q "$WORK/z/assets/ytdlp-site-packages.zip" -d "$WORK/site"
adb shell "rm -rf $DEV; mkdir -p $DEV/home $DEV/tmp $DEV/deno-dir"
adb push -q "$WORK/z/jniLibs/$ABI" "$DEV/lib" >/dev/null
adb push -q "$WORK/py" "$DEV/py" >/dev/null
adb push -q "$WORK/site" "$DEV/site" >/dev/null
adb shell "chmod 755 $DEV/lib/*"
ENVS="export LD_LIBRARY_PATH=$DEV/lib PYTHONHOME=$DEV/py PYTHONPATH=$DEV/site HOME=$DEV/home TMPDIR=$DEV/tmp DENO_DIR=$DEV/deno-dir DENO_NO_UPDATE_CHECK=1 PYTHONDONTWRITEBYTECODE=1"
dev() { adb shell "cd $DEV && $ENVS; $*" | tr -d '\r'; }
BIN="$DEV/lib/lib$RT.so"; PY="$DEV/lib/libviddown_python.so"

# 1. version
out="$(dev "$BIN --version 2>/dev/null | head -n 1")"; echo "$out"
case "$RT" in node) want="v$VER" ;; deno) want="deno $VER" ;; esac
[[ "$out" == "$want"* ]] && pass "$RT reports $VER" || fail "version: '$out' (want $want)"

# 2. script from stdin, stderr must stay empty
out="$(dev "echo 'console.log(6 * 7)' | $BIN $RUN_ARGS 2>$DEV/tmp/err")"; err="$(dev "cat $DEV/tmp/err")"
[ "$out" = "42" ] && [ -z "$err" ] && pass "runs a script from stdin" || fail "stdin script: out='$out' stderr='$err'"

# 3. the EJS solver yt-dlp will feed it
# The solver .js files are generated when yt-dlp-ejs is BUILT. A yt-dlp zip assembled without them is a
# fault of that zip, not of the runtime, so it is reported loudly but does not fail this test.
if [ -f "$WORK/site/yt_dlp_ejs/yt/solver/lib.min.js" ] && [ -f "$WORK/site/yt_dlp_ejs/yt/solver/core.min.js" ]; then
  adb push -q "$ROOT/scripts/smoke/ejs_stdin.py" "$DEV/ejs_stdin.py" >/dev/null
  dev "$PY $DEV/ejs_stdin.py > $DEV/tmp/ejs.js"
  out="$(dev "cat $DEV/tmp/ejs.js | $BIN $RUN_ARGS 2>$DEV/tmp/err")"; err="$(dev "cat $DEV/tmp/err")"
  [ "$out" = "function" ] && [ -z "$err" ] && pass "yt-dlp-ejs solver code loads" || fail "ejs: out='$out' stderr='$(head -c 600 <<<"$err")'"
else
  echo "::warning::the yt-dlp zip has no yt-dlp-ejs solver files (lib.min.js / core.min.js): yt-dlp cannot solve YouTube challenges with it, whatever the runtime. Solver check skipped."
fi

# 4. yt-dlp sees it (the URL is unreachable on purpose; only the debug header matters)
line="$(dev "$PY -m yt_dlp -v --no-js-runtimes --js-runtimes $RT:$BIN --simulate http://127.0.0.1:9/x 2>&1 | grep 'JS runtimes'")"
echo "$line"
[[ "$line" == *"$RT-$VER"* && "$line" != *unsupported* ]] && pass "yt-dlp detects $RT-$VER" || fail "yt-dlp detection: '$line'"

echo; [ "$FAIL" = 0 ] && echo "SMOKE TEST PASSED for $RT $ABI" || echo "SMOKE TEST FAILED for $RT $ABI"
exit "$FAIL"
