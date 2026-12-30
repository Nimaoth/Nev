# Development build workflows

This reference covers build and maintenance commands that are not needed for a
normal user build. User-facing build commands are in
[`docs/building_from_source.md`](../docs/building_from_source.md).

## Dynamic module builds

Build the executable once with modules loaded from `bin/native_plugins`, then
rebuild changed modules as needed:

```powershell
nim .\tools\nev_build.nims build-dynamic
nim .\tools\nev_build.nims modules
```

`modules` skips unchanged modules and regenerates `src/module_imports.nim`,
including after a module or `#use` dependency changes. Use `modules-f` to force
a full module rebuild. Rebuild the executable when code compiled into it (for
example, `src/`) changes. If a dependency changed and its consumer is not
recompiled, update the dependency's last-write time so the incremental builder
detects the change.

## Compiler and native builds

Pass `--nim:<path>` to select a Nim compiler, and invoke the build script with
that same compiler. When changing compiler versions, rebuild the executable and
force a rebuild of all module DLLs; the incremental module builder tracks source
changes, not compiler versions:

```powershell
C:\dev\Nim_2.4.0\bin\nim.exe .\tools\nev_build.nims build-dynamic --nuigi-dir:C:\dev\nuigi --nim:C:\dev\Nim_2.4.0\bin\nim.exe
C:\dev\Nim_2.4.0\bin\nim.exe .\tools\nev_build.nims modules-f --nim:C:\dev\Nim_2.4.0\bin\nim.exe
```

Running the script with the selected compiler is especially important for
packaging, which copies that compiler's standard library. Test command templates
beginning with `nim ` use the selected compiler; other custom test commands do
not.

`build-static-incremental` uses Nim 2.4's experimental incremental compiler and
its own cache. It requires Nev's incremental-compilation fixes; stock Nim 2.4.2
does not include them. A cold build compiles modules in parallel; later builds
recompile changed modules. Nim 2.4 runtime patches are based on Nim 2.4.2, and
the WIT host-generator patch is based on the nimwasmtime version pinned in
`atlas.lock`.

Example command:

```powershell
C:\dev\Nim_2.4.0\bin\nim.exe .\tools\nev_build.nims build-static-incremental --nuigi-dir:C:\dev\nuigi --nim:C:\dev\Nim_2.4.0\bin\nim.exe
```

The incremental compiler fixes cover replaying `patchFile` overrides,
compilerproc resolution from any loaded NIF module, and child search-path
order. The Nim 2.4 Emscripten patches also use pthread identities for thread
IDs and link iconv from Emscripten's libc.

Windows icon-enabled builds use `res/icon.rc` with `-d:noRes` to avoid
conflicting resource sections from Winim's bundled manifest. For C compiler
errors about incompatible pointer types, try
`--passC:-Wno-incompatible-pointer-types`.

The `nev_build.nims` Nev build commands build Wasmtime with Cargo. To build
Wasmtime separately, run:

```powershell
nim .\tools\nev_build.nims wasmtime
nim -d:nimWasmtimeBuildDebug .\tools\nev_build.nims wasmtime
```

## Static Nuigi dependencies

Build SDL3 and FreeType as static libraries and then build Nev:

```powershell
nim .\tools\nev_build.nims nuigi-deps-static build-static --nuigi-dir:C:\dev\nuigi
```

The commands can also be run separately. `--nuigi-dir` selects the checkout;
otherwise it uses `NUIGI_DIR` or `deps/nuigi`. Nuigi must provide
`sdl3-static` and `freetype-static`; dependency builds require CMake and a
native C/C++ toolchain. Archives are staged in `nimcache/nuigi-static/libs`.
This mode follows Nuigi's static demo configuration: HarfBuzz/FriBidi shaping is
disabled, and other dependencies (including Wasmtime on Windows) are not
necessarily static. On Windows Nuigi also updates `build/SDL3.lib` and
`build/freetype.lib`; rebuild shared dependencies before using those paths for a
dynamic build.

## Installing with Nimble

```
nimble install https://github.com/Nimaoth/Nev
nimble install "https://github.com/Nimaoth/Nev@#<commit-or-branch>"
```

Use the `@#` form to pick a commit, branch or tag; a plain `url#hash` makes nimble probe for a Mercurial repo and fail.

`nev.nimble` declares no dependencies, so Nimble installs nothing besides Nev. A
`before install` hook runs `nim tools/nev_build.nims build`, which restores the
dependencies from `atlas.lock` into `deps/` and builds `bin/nev` (needs `git`, clang,
Rust/`cargo`, and `cmake` on Linux). Nimble then copies `bin/nev` and the data
directories (`config`, `fonts`, `themes`, ...) into its package directory, and an
`after install` hook adds a `nev` launcher to `<nimbleDir>/bin` (`nev.cmd` on Windows,
a symlink elsewhere). `nimble uninstall nev` does not remove the launcher.
Update the `version` in `nev.nimble` together with `version` in `tools/nev_build.nims`.

## Dependency maintenance

Restore exact revisions from `atlas.lock` without Atlas:

```powershell
nim .\tools\nev_build.nims deps
```

New or updated checkouts run their Nimble `before install` and `after install`
hooks after checkout restoration. Hook commands and their prerequisites (such as
`git`) must be on `PATH`. Hook detection recognizes those declarations in a
checkout's root Nimble file; it does not parse Nim syntax. Hook failures stop the
restore and are retried next time. Dirty checkouts are rejected if they need to
change commits. The command does not resolve versions, rewrite the lock file,
regenerate `nim.cfg`, or modify the embedded Nimble file. Use
`--lock-file:<path>` or `--deps-dir:<path>` to select alternatives.

Update the Nuigi pin from a local checkout with:

```powershell
nim .\tools\nev_build.nims update-nuigi --nuigi-dir:C:\dev\nuigi
```

This updates the Nuigi commit in `nev.nimble` and both references in
`atlas.lock`; it does not fetch, publish, or restore dependencies.

## Shaders, profiling, and generated assets

When Nuigi's `basic.hlsl` changes, regenerate DXIL and SPIR-V with Nuigi's
Windows and Linux `shader` commands (SPIR-V requires `glslc`), then copy
`basic.vert` and `basic.frag` for both formats into Nev's `assets`.

Build a profiling executable with:

```powershell
nim .\tools\nev_build.nims build-perf --nuigi-dir:C:\dev\nuigi
```

It records frame, event-processing, rendering, async polling, worker, and
Malebolgia job scopes to `.perfprof` files under `sessions` beside the
executable. Open the directory in Memory Profiler.

For allocation profiling, build the Rust stack tracer and Nev with:

```powershell
nim .\tools\nev_build.nims stacktracer
nim .\tools\nev_build.nims build-memory-profiler --nuigi-dir:C:\dev\nuigi
```

The DLL copy is required on Windows; Linux links the tracer statically. Memory
recordings go to the Memory Profiler's `sessions` directory, configurable with
`MEMORY_PROFILER_SESSIONS_DIR`. Use `--memory-profiler-dir:<path>` to select a
different checkout.

Compile a Tree-sitter grammar to WASM from the Tree-sitter repositories root
after building the CLI with `cargo build`:

```powershell
target/release/tree-sitter build-wasm ../dev/nimtreesitter/treesitter_nim/treesitter_nim/nim
```

Compile a WASM plugin from its directory with:

```powershell
nim c -d:release --skipParentCfg --passL:"-o plugin_name.m.wasm" plugin_name.nim
```
