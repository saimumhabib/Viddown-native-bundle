#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ABI-independent: fetch yt-dlp + its pure-Python dependencies (hash-verified) and assemble
# one site-packages archive. No pip, no compiler, no network beyond the verified fetch.
#
# Start-up speed (the app starts a new Python process for every yt-dlp call, with PYTHONDONTWRITEBYTECODE=1):
#   1. assemble_python_packages.py generates yt_dlp/extractor/lazy_extractors.py (only the matching site's
#      extractor is imported, not all ~1800);
#   2. precompile_pyc.py ships hash-based .pyc files, so nothing is compiled on the phone.
# Bytecode only runs on the Python minor version that wrote it, so step 2 must run under the same minor
# version as the CPython we ship (the lock file's cpython). PYC_PYTHON = that interpreter (CI sets it).
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
OUT="$DIST_DIR/shared"
mkdir -p "$OUT/assets" "$OUT/metadata"
for c in $(python3 "$ROOT/scripts/manifest_get.py" components python-source,python-pure); do
  python3 "$ROOT/scripts/fetch_source.py" --cache-dir "$CACHE_DIR" fetch "$c" --out "$SRC_DIR" >&2 || die "cannot fetch $c"
done
SP="$BUILD_DIR/work/site-packages"
python3 "$ROOT/scripts/build/assemble_python_packages.py" "$SRC_DIR" "$SP" > "$OUT/metadata/python-packages.json"
PYMM="$(manifest_version cpython)"; PYMM="${PYMM%.*}"
say "bytecode for Python $PYMM (interpreter: ${PYC_PYTHON:-python3})"
"${PYC_PYTHON:-python3}" "$ROOT/scripts/build/precompile_pyc.py" "$SP" --expect-python "$PYMM" \
  --require yt_dlp/__init__.py --require yt_dlp/YoutubeDL.py --require yt_dlp/extractor/lazy_extractors.py \
  || die "bytecode step failed (is PYC_PYTHON a Python $PYMM?)"
(cd "$SP" && zip -qr -X "$OUT/assets/ytdlp-site-packages.zip" .)
say "done: $OUT/assets/ytdlp-site-packages.zip"
