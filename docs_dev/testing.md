# Development testing

Run commands from the repository root. List available tests:

```powershell
nim .\tools\nev_build.nims test-list
```

Compile and run one unit test by name or by path under `tests/unit`; the
`.nim` extension and `tests/unit` prefix are optional:

```powershell
nim .\tools\nev_build.nims test trect_utils
nim .\tools\nev_build.nims test input\tinput.nim
```

Run every unit test, including subdirectories:

```powershell
nim .\tools\nev_build.nims test-all
```

The runner reports a pass/fail summary, continues after failures, and returns a
nonzero exit code if any test fails. A test may specify compiler arguments in a
`cmd` template in its leading `discard """` header. The runner expands
`$target` to `c`, `$options` to its output/cache flags, and `$file` to the test
path. Custom commands must retain `$options`; other Testament metadata,
including matrices and timeouts, is not interpreted.

Binaries, per-test logs, and the reusable Nim cache are stored in
`testresults/nev-build` (`bin`, `logs`, and `nimcache`). Remove only those
generated outputs with:

```powershell
nim .\tools\nev_build.nims test-clean
```

This preserves other test results, including `testresults/unit.json`, and
tracked expected-output files under `tests/unit`.

## Emscripten thread tests

On Windows, with Nim 2.4, Emscripten, and Node.js on `PATH`, test Emscripten
thread IDs:

```powershell
nim c --os:linux --cpu:wasm32 --cc:clang --clang.exe:emcc.bat --clang.linkerexe:emcc.bat --mm:arc --exceptions:goto --threads:on --passC:-pthread --passL:-pthread -d:noSignalHandler -d:wasm -d:emscripten -u:sysFatalInt3 --nimcache:nimcache\threadids-test -o:nimcache\threadids-test.js "--passL:-sENVIRONMENT=node -sPROXY_TO_PTHREAD=1 -sPTHREAD_POOL_SIZE=3 -sSINGLE_FILE=1 -sEXIT_RUNTIME=1" patches\nim24\threadids_test.nim
node nimcache\threadids-test.js
```

Test thread signals, including worker handoffs, timeouts, async waits, and
cancellation:

```powershell
nim c --os:linux --cpu:wasm32 --cc:clang --clang.exe:emcc.bat --clang.linkerexe:emcc.bat --mm:arc --exceptions:goto --threads:on --passC:-pthread --passL:-pthread -d:noSignalHandler -d:wasm -d:emscripten -u:sysFatalInt3 --nimcache:nimcache\threadsync-test -o:build\threadsync-test.js "--passL:-sENVIRONMENT=node -sPROXY_TO_PTHREAD=1 -sPTHREAD_POOL_SIZE=3 -sSINGLE_FILE=1 -sEXIT_RUNTIME=1 -sINITIAL_MEMORY=134217728 -sALLOW_MEMORY_GROWTH=1" patches\emscripten\threadsync_test.nim
node build\threadsync-test.js
```

For browser-main-thread checks, output
`build\threadsync-browser-test.html`, replace `-sENVIRONMENT=node` with
`-sENVIRONMENT=web,worker`, and remove `-sPROXY_TO_PTHREAD=1`. Serve it with
`python tools\serve_wasm.py` and open
`http://127.0.0.1:8000/threadsync-browser-test.html`.
