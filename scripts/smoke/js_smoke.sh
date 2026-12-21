#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Emulator smoke test of ONE JavaScript runtime (Node.js or Deno), run from the host with `adb` connected.
#
# usage: js_smoke.sh <node|deno> <abi> <dir>
#   <dir> holds viddown-native-<tool>-<abi>-*.zip
#
# Runs the binary from /data/local/tmp (shell user): proves it starts and works on Android's bionic libc, NOT that it
# works from inside an app sandbox (nativeLibraryDir); that second check belongs to the app repo.
# What it checks: the reported version equals the pinned one, plain JavaScript (arrays, BigInt, JSON, regular
# expressions, async), a script piped through stdin (that is how yt-dlp hands the challenge solver to a runtime), and a
# small CPU loop whose time is only reported.
# STATUS: written, not yet run; the first CI run decides whether it passes.
set -uo pipefail
TOOL="${1:?node or deno}"; ABI="${2:?abi}"; IN="${3:?dir with the zip}"
case "$TOOL" in node|deno) ;; *) echo "usage: js_smoke.sh <node|deno> <abi> <dir>" >&2; exit 2 ;; esac
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"; DEV="/data/local/tmp/viddown-$TOOL"
FAIL=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAIL=1; }
trap 'rm -rf "$WORK"' EXIT

WANT="$(python3 "$ROOT/scripts/manifest_get.py" version "$TOOL")"
# shellcheck disable=SC2086  # the glob is meant to expand
z="$(ls "$IN"/viddown-native-$TOOL-$ABI-*.zip 2>/dev/null | head -n 1)"
[ -n "$z" ] || { echo "FAIL  no viddown-native-$TOOL-$ABI-*.zip in $IN"; exit 1; }
echo "using $(basename "$z")"
unzip -q -o "$z" -d "$WORK/z"
BIN_NAME="libviddown_$TOOL.so"
[ -f "$WORK/z/jniLibs/$ABI/$BIN_NAME" ] || { echo "FAIL  $BIN_NAME is not in the zip"; exit 1; }

adb shell "rm -rf $DEV; mkdir -p $DEV/home $DEV/tmp $DEV/deno" >/dev/null
adb push -q "$WORK/z/jniLibs/$ABI/$BIN_NAME" "$DEV/$BIN_NAME" >/dev/null
adb shell "chmod 755 $DEV/$BIN_NAME"
BIN="$DEV/$BIN_NAME"

dev() {  # run a command on the device; stderr is NOT merged (old linkers print harmless warnings there)
  adb shell "cd $DEV && export HOME=$DEV/home TMPDIR=$DEV/tmp DENO_DIR=$DEV/deno DENO_NO_UPDATE_CHECK=1 NO_COLOR=1; $*" | tr -d '\r'
}
devin() {  # same, with the script on stdin: devin <script> <command...>
  local script="$1"; shift
  printf '%s\n' "$script" | adb shell "cd $DEV && export HOME=$DEV/home TMPDIR=$DEV/tmp DENO_DIR=$DEV/deno DENO_NO_UPDATE_CHECK=1 NO_COLOR=1; $*" | tr -d '\r'
}

# 1. version
out="$(dev "$BIN --version" | head -n 1)"
echo "$out"
[[ "$out" == *"$WANT"* ]] && pass "$TOOL reports $WANT" || fail "$TOOL version: '$out' (want $WANT)"

# 2. plain JavaScript, no quotes that the device shell would mangle: the program comes through stdin
JS='const r=[1,2,3].map(x=>x*2).join(","); const b=String(2n**64n); const m=/(\d+)-(\d+)/.exec("10-20"); const j=JSON.stringify({a:[1,{b:2}]});
(async()=>{ await Promise.resolve(); console.log(["RESULT",r,b,m[1]+m[2],j].join("|")); })();'
if [ "$TOOL" = node ]; then RUN="$BIN -"; else RUN="$BIN run --no-prompt -"; fi
out="$(devin "$JS" "$RUN" | tail -n 1)"
[ "$out" = 'RESULT|2,4,6|18446744073709551616|1020|{"a":[1,{"b":2}]}' ] \
  && pass "JavaScript from stdin runs (arrays, BigInt, regex, JSON, async)" || fail "stdin script: '$out'"

# 3. the exit code of the script is passed on (a runtime that always exits 0 would hide solver errors)
if [ "$TOOL" = deno ]; then EXIT_JS='Deno.exit(7)'; else EXIT_JS='process.exit(7)'; fi
devin "$EXIT_JS" "$RUN" >/dev/null 2>&1; rc=$?
[ "$rc" = 7 ] && pass "exit code 7 is passed on" || fail "exit code: $rc (want 7)"

# 4. a CPU loop (only that it finishes is checked; the time is reported: an emulator says little about real speed)
t0=$(date +%s)
out="$(devin 'let s=0; for (let i=0;i<30000000;i++) s=(s+i*i)%1000003; console.log("SUM|"+s);' "$RUN" | tail -n 1)"
t1=$(date +%s)
[[ "$out" == SUM\|* ]] && pass "CPU loop finished in about $((t1 - t0)) s on the emulator (informational)" || fail "CPU loop: '$out'"

echo; [ "$FAIL" = 0 ] && echo "SMOKE TEST PASSED for $TOOL $ABI" || echo "SMOKE TEST FAILED for $TOOL $ABI"
exit "$FAIL"
