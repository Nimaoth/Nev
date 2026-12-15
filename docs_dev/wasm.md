# WebAssembly development

The browser build is experimental. It requires Nim 2.4, an activated Emscripten
SDK, Git, CMake, and Ninja. Nim must be 2.4 on `PATH`, or pass its executable
using `--nim:<path>`. The build commands enable `-d:emscripten`.

Build the pthread-enabled SDL3 archive, then build the browser app:

```powershell
nim .\tools\nev_build.nims nuigi-deps-wasm --nuigi-dir:C:\dev\nuigi
nim .\tools\nev_build.nims build-wasm --nuigi-dir:C:\dev\nuigi
```

Use `build-wasm-release` for size optimization (`-Oz`); it omits debug
information and source maps and uses `nimcache/nev-wasm-release`. Both builds
write `build/nev.js`, `build/nev.wasm`, and `build/index.html`. The default build
retains debugging support and a release build removes any stale
`build/nev.wasm.map`. The workspace tasks are `nev-wasm` and `nev-wasm-release`.

The SDL archive has a separate cache in `nimcache/nuigi-wasm-pthreads`; it does
not replace Nuigi's non-threaded WASM archive. Re-run `nuigi-deps-wasm` after
updating SDL. After updating Emscripten, clean the SDL build before rebuilding:

```powershell
cmake --build nimcache\nuigi-wasm-pthreads --target clean
```

The app's browser seed is a Git repository made from `README.md` and
`example.nim`, with two commits. It is embedded and copied to `/home/web_user`
on first startup without overwriting existing files. The browser uses that path
as its default workspace and persists it asynchronously in IndexedDB. Storage is
specific to the browser and origin, subject to quota and eviction, and may not
finish writing after a sudden close. Export important files separately and avoid
editing the same workspace in multiple tabs. Startup restores the workspace
before opening Nev; initialization failures stop startup and persistence
failures are shown in the browser.

Browser startup options can also be supplied as URL query parameters. For
example, `?settings=ui.font-size%3D18&skipUserSettings=true` supplies a setting
and a boolean option. Repeat `settings`, `earlyCommands`, or `lateCommands` for
multiple values; URL-encode spaces, `&`, and `+`.

## libgit2 in the browser

Build and smoke-test the local-only libgit2 archive with:

```powershell
nim .\tools\nev_build.nims libgit2-wasm
nim .\tools\nev_build.nims test-libgit2-wasm
```

These commands require Emscripten, Git, CMake, and Ninja; the test also requires
Node.js. The build clones libgit2 `v1.9.7` into `deps/libgit2` if absent
(honoring `--deps-dir`) and creates
`nimcache/libgit2-wasm-v1.9.7/libgit2.a`. CMake enables pthreads, bundled zlib
and regex, and SHA-1 collision detection; network transports are disabled.
`build-wasm` builds and links this archive automatically, using a 1 MiB WASM
stack.

The browser uses `vcs_libgit2` behind the existing `VersionControlSystem` API.
It supports branches, status, history, stashes, file contents at revisions or
in the index, line diffs, ignore checks, staging, unstaging, revert, commit and
amend, checkout, soft reset, stash, and stash pop. Push, pull, and fetch are
unsupported. The smoke test compiles the C wrapper to WASM and exercises it
against the embedded seed repository. When distributing a binary linked with
libgit2, include `COPYING` and the licenses for bundled dependencies.

## Browser launch and hosting

The local `run-nev-wasm` task or `python tools\serve_wasm.py` serves the build at
`http://127.0.0.1:8000/` with the cross-origin isolation headers required for
Emscripten pthreads. The build preloads three browser workers: two for Nim's
standard thread pool and one for Malebolgia.

For static hosting without configurable response headers, download the
unminified isolation service worker and its MIT license:

```powershell
nim .\tools\nev_build.nims download-coi-serviceworker
```

This writes `coi-serviceworker.js` and `coi-serviceworker.LICENSE` into `build`.
Publish them with `index.html`, `nev.js`, and `nev.wasm`. The worker supports
relative URLs, including project subpaths. On HTTPS or localhost it registers,
waits for activation, and reloads before loading WASM; servers that already
supply isolation headers start directly. The worker is pinned to commit
`7b1d2a092d0d2dd2b7270b6f12f13605de26f214` of `gzuidhof/coi-serviceworker`.
Unsupported browsers and registration failures are shown in the loading screen.
The `build-wasm` and `deploy-pages` workflow jobs build and deploy a release on
`main` pushes or manual runs. Select GitHub Actions as the Pages source.
Publish the application's `LICENSE` and `LICENSES` directory with the browser
files.

Browser startup options use `AppOptions` field names as URL query parameters,
for example `?fileToOpen=README.md&locationLine=10&locationColumn=1`.
Boolean values accept `true`/`false`; a bare boolean key means `true`. Repeat
`settings`, `earlyCommands`, or `lateCommands` for multiple values and URL
encode spaces, `&`, and `+`. Plugin-disable options default to `true`; URL
options cannot enable features excluded from the build. Unknown names or invalid
values are logged and the query options are not applied.

## Embedded assets and platform differences

The `app://` filesystem is read-only and embeds `config`, `themes`, selected
fonts, and Tree-sitter query assets. Fonts are limited to the configured
regular, bold, italic, and bold-italic variants of DejaVu Sans Mono, Ubuntu,
and Noto Sans, plus Noto Sans Symbols 2 and Noto Emoji fallback fonts. Ubuntu
is the SDL startup and UI default; Noto Sans is an optional UI font. Add fonts
to `src/vfs_embedded.nim` and rebuild before selecting them. Tree-sitter queries
are embedded for languages selected by `treesitterBuiltins`; Markdown support
needs both `markdown` and `markdown_inline`. Injection languages loaded during
an active parse queue a follow-up parse. Unsaved documents use a separate
writable in-memory filesystem.

Browser support differs from native builds:

- The browser uses libgit2 for local repository operations; it cannot spawn Git
  and does not support push, pull, or fetch.
- Native terminal process and pseudo-terminal support, LSP, local file watching,
  the command server, WASM plugin loading, and Tree-sitter WASM grammar loading
  are disabled. Built-in Tree-sitter grammars remain available.
- The browser SDL platform uses SDL's regular renderer rather than SDL GPU.
  Text is grayscale; GPU-only MSAA and LCD text settings are unavailable.
  `requestAnimationFrame` controls frame pacing, and the browser cannot honor
  `ui.vsync = false`.
- Browser process spawning is not implemented. The Nim 2.4 `osproc` patch
  rejects `startProcess` with a catchable `OSError` before allocating pipes or
  changing directories; native builds are unchanged.
- Document, command, event, and overlay renderer IDs remain 64-bit. wasm32
  `int` is 32-bit, so do not narrow IDs or offsets that may exceed that range.
- Emscripten thread signals use shared atomic, coalescing notifications.
  Blocking waits use futexes on workers; waits that would block the browser
  main thread return an error (zero-timeout checks and consuming a pending
  signal are allowed). Async waits poll on their Chronos dispatcher at 1 ms
  intervals and support cancellation. Stop signal users before closing;
  closing with active waiters returns an error. Nim's separate blocking `spawn`
  argument handoff remains unchanged.
- The module logger writes to the browser console; file and in-memory log
  channels are unavailable.
- The channel-based terminal implementation remains included, but native
  terminal process and pseudo-terminal support are disabled.

## WASM diagnostic commands

Compile one or all Nim source files to WASM objects without linking:

```powershell
nim .\tools\nev_build.nims build-wasm-file src\misc\rope_utils.nim --nuigi-dir:C:\dev\nuigi
nim .\tools\nev_build.nims build-wasm-all --nuigi-dir:C:\dev\nuigi
```

These use separate caches under `nimcache/nev-wasm-files`. The all-files
command continues after failures; individual files may fail when compiled as
standalone entry points. For launcher tests, run
`node --test tools/test_wasm_launcher.cjs`.
