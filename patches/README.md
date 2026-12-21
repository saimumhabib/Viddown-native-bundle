# Vendored patches

These five patches are copied UNCHANGED from
<https://github.com/beeware/cpython-android-source-deps> at commit
`5521f2c16ee87dd7f9d081421351f675fac2ee45` (MIT licence, see
`LICENSE.beeware-cpython-android-source-deps`). They are the patches CPython's own
Android port uses to build OpenSSL and libffi for Android.

We take only the patch SOURCE. We do **not** use that project's prebuilt release
binaries (which CPython's `Android/android.py` downloads), because VidDown builds every
native component from source. OpenSSL and libffi are compiled by
`scripts/build/build_python.sh` from the pinned, hash-verified upstream tarballs.

| file | purpose |
|---|---|
| openssl/at_secure.patch | Android always sets AT_SECURE; avoid treating the app as setuid |
| openssl/configuration.patch | adds `android-python32/64` targets with a plain `.so` extension |
| openssl/soname-3.patch | names the libs `libcrypto_python.so` / `libssl_python.so` so they never clash with Android's own libcrypto/libssl |
| libffi/long_double.patch | long double handling on Android |
| libffi/open_temp_exec_file.patch | temp-file location for the closure trampolines on Android |

If a patch stops applying after a version bump, the build fails loudly (`patch` exits
non-zero). Re-vendor from the newer upstream commit and update the commit id above.

## Node.js (`node/`)

From <https://github.com/Khronos31/node-android> (MIT, `node/LICENSE.node-android`), commit `de331e8`, whose
patches come from Termux's `nodejs-lts` package (licensed like Node, MIT; `LICENSE.termux-packages.md`).
All apply with no fuzz to Node v24.24.0. `node.gyp-android-libatomic.patch` is that repository's
`adjust-node-gyp.py` written as a patch. **Left out on purpose:** `deps-uv-src-unix-process.c.patch`, which
silently drops `uid` / `gid` from libuv's process spawning. It was not needed to apply the others; whether the
build needs it is only known after the first CI run.

## Deno and V8 (`deno/`, `rusty-v8/`)

From Termux's `deno` package, <https://github.com/termux/termux-packages> commit
`0da8f971889102ceee5e2cb66a7488c51eec3962` (licensed like Deno, MIT). All apply with no fuzz to Deno v2.9.9
(`deno_src.tar.gz`) and the `v8` 158.0.0 crate. Copied unchanged, except that
`rusty-v8-search-files-with-target-suffix.diff` is renamed `0200-rusty-v8-target-suffixed-env.patch`.

Left out: `0001-fix-hardcoded-paths` (Termux's own `/tmp` path; the app sets `TMPDIR`) and `0005-ioctl-type`
(test code). `deno/snapshot/` is applied by `build_deno.sh` in two different steps, not with the others.
