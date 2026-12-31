#use wasm_engine build_runner vfs_service plugin_service

import std/[json, strutils, tables, algorithm, sequtils, options]
import misc/[custom_async, util]
import results

const currentSourcePath2 = currentSourcePath()
include module_base

# Compiles Nim projects with the Nimony toolchain (built by tools/nimony_wasm.py) and runs the
# resulting wasm modules. In the browser both happen in a worker (assets/nimony), natively in wasmtime.
# Both hosts run the same tool binaries and the same standalone-WASI pipeline.

type
  NimonyFile* = object
    path*: string ## Relative to the project root, e.g. "main.nim" or "util/strings.nim".
    content*: string

  NimonyCompileOptions* = object
    mainPath*: string ## Empty selects main.nim.
    searchPaths*: seq[string]
    hostImports*: bool

  NimonyCompileResult* = object
    wasm*: seq[byte] ## Empty if compilation failed.
    diagnostics*: string

  NimonyRunResult* = object
    stdout*: string
    stderr*: string
    exitCode*: int

  NimonyResult*[T] = Result[T, ref CatchableError]

proc succeeded*(self: NimonyCompileResult): bool = self.wasm.len > 0

# DLL API

## Directory with manifest.json, the tool .wasm files and stdlib.pack. Native only.
proc nimonySetToolchainDir*(dir: string) {.modrtl, gcsafe, raises: [].}
proc nimonyVersion*(): Future[NimonyResult[string]] {.modrtl, async: (raises: []), gcsafe.}
proc nimonyCompile*(files: seq[NimonyFile]): Future[NimonyResult[NimonyCompileResult]] {.modrtl, async: (raises: []), gcsafe.}
proc nimonyCompileWithOptions*(files: seq[NimonyFile], options: NimonyCompileOptions): Future[NimonyResult[NimonyCompileResult]] {.modrtl, async: (raises: []), gcsafe.}
proc nimonyRun*(wasm: seq[byte]): Future[NimonyResult[NimonyRunResult]] {.modrtl, async: (raises: []), gcsafe.}

# Implementation

when implModule and defined(emscripten):
  include nimony_wasm_browser
elif implModule and not defined(wasm):
  include nimony_wasm_native

when implModule:
  include nimony_wasm_runner
