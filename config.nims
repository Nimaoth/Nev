# This is required for LSP to work with this file and not show tons of errros
# when defined(nimsuggest):
#   import system/nimscript

switch("path", "$nim")
switch("path", "scripting")
switch("path", "src")
switch("path", "modules")

switch("d", "mingw")
switch("mm", "orc")
switch("d", "useMalloc")
switch("tlsEmulation", "off")

switch("d", "nevModuleName=nev")
switch("d", "mallocExport")

# performance
switch("panics", "on")
switch("d", "release")
# switch("d", "lto")
# switch("d", "lto_incremental")
# switch("opt", "size")

switch("stacktrace", "off")
switch("linetrace", "off")

# checks
# --objChecks:off
# --fieldChecks:off
# --boundChecks:off
# --overflowChecks:off
# --floatChecks:off
# --nanChecks:off
# --infChecks:off

# --rangeChecks:off # this causes issues on js backend with some prng initialization

# --nilChecks:on

# required for actual builds, but for lsp this should be off to improve performance because it doesn't need to generate as many functions
# switch("d", "exposeScriptingApi")

switch("d", "npegGcsafe=true")

switch("d", "enableGui=true")
switch("d", "enableTerminal=true")
switch("d", "enableAst=false")
switch("d", "enableOldPluginVersions=true")

# uncomment to see logs in the console
switch("d", "allowConsoleLogger")


switch("d", "wasm3HasWasi")
switch("d", "wasm3VerboseErrorMessages")

# Configure which treesitter languages are compiled into the editor (ignored on js backend)
# switch("d", "treesitterBuiltins=cpp,nim,agda,bash,c,css,go,html,java,javascript,python,ruby,rust,scala,csharp,zig,haskell")
switch("d", "treesitterBuiltins=c,nim,javascript,json,markdown,markdown_inline")
switch("d", "treesitterWasmtimeIncludePath=crates/c-api/include")

# Automatically build wasmtime when compiling the editor
const appBuildWasmtime {.booldefine.} = false
const isCI {.booldefine.} = false
const isCINimbleCached {.strdefine.} = ""
when isCI and isCINimbleCached != "true":
  echo "Will build wasmtime"
  switch("d", "nimWasmtimeBuild")

when not isCI and appBuildWasmtime:
  echo "Will build wasmtime"
  switch("d", "nimWasmtimeBuild")

# switch("d", "nimWasmtimeBuildDebug")

# Enable wasi support in nimwasmtime
switch("d", "nimWasmtimeFeatureWasi")

# Enable wasm parser support in treesitter
when not defined(wasm):
  switch("d", "treesitterFeatureWasm")

# Static linking doesn't work on windows for some reason, so dynamically link
when defined(windows):
  switch("d", "nimWasmtimeStatic=false")

  # todo: This doesn't work for GUI, crashes with nil access
  # switch("d", "nimWasmtimeStatic=true")
  # switch("passC", "-static")
  # switch("passL", "-lucrt -lws2_32 -lntdll -luserenv -lole32 -lbcrypt")
else:
  switch("d", "nimWasmtimeStatic=true")

# results prints a ton of hints, silence them
switch("d", "resultsGenericsOpenSymWorkaroundHint=false")

when defined(musl):
  var muslGcc = findExe("musl-gcc")
  # muslGcc = "/home/nimaoth/musl/musl/bin/musl-gcc"
  echo "Build static binary with musl " & muslGcc
  switch("gcc.exe", muslGcc)
  switch("gcc.linkerexe", muslGcc)
  switch("passL", "-static")

  # Disable system clipboard because it doesn't build with musl right now
  switch("d", "nimWasmtimeBuildMusl=true")

when defined(windows):
  # Required to change title bar header
  switch("passL", "-ldwmapi")

when NimMajor > 2 or (NimMajor == 2 and NimMinor >= 4):
  patchFile("stdlib", "osproc", "patches/nim24/osproc")
  patchFile("stdlib", "excpt", "patches/excpt_nim24")
  when defined(emscripten):
    patchFile("stdlib", "threadids", "patches/nim24/threadids")
    patchFile("stdlib", "encodings", "patches/nim24/encodings")
  patchFile("nimwasmtime", "wit_host_module", "patches/nim24/wit_host_module")
else:
  patchFile("stdlib", "osproc", "patches/osproc")
  patchFile("stdlib", "excpt", "patches/excpt")
patchFile("stdlib", "jsonutils", "src/misc/myjsonutils")
patchFile("stdlib", "tables", "patches/tables") # Patch tables.nim to remove exceptions
patchFile("chronos", "asyncengine", "patches/asyncengine") # Patch this to enable 0 timeout poll
patchFile("chronos", "asyncfutures", "patches/asyncfutures") # Patch this to enable 0 timeout poll
when defined(emscripten):
  # Two std/threadpool workers plus one Malebolgia worker (its size includes the caller).
  switch("d", "MaxThreadPoolSize=2")
  switch("d", "ThreadPoolSize=2")
  patchFile("bearssl", "csources", "patches/emscripten/bearssl_csources")
  patchFile("chronos", "threadsync", "patches/emscripten/threadsync")
else:
  patchFile("chronos", "threadsync", "patches/threadsync") # Patch this to change asserts to exceptions
patchFile("fsnotify", "timers", "patches/fsnotify_timers")
patchFile("fsnotify", "watch", "patches/watch")
patchFile("npeg", "codegen", "patches/codegen") # Patch this for proper gcsafety

# Patch these things to make global variables dynlib and remove usages of c_malloc, c_free etc
when NimMajor > 2 or (NimMajor == 2 and NimMinor >= 4):
  patchFile("stdlib", "typedthreads", "patches/nim24/typedthreads")
  patchFile("stdlib", "threadimpl", "patches/threadimpl_nim24")
  patchFile("stdlib", "orc", "patches/orc_nim24")
else:
  patchFile("stdlib", "typedthreads", "patches/typedthreads")
  patchFile("stdlib", "threadimpl", "patches/threadimpl")
  patchFile("stdlib", "orc", "patches/orc")
patchFile("stdlib", "threadpool", "patches/threadpool")
patchFile("stdlib", "alloc", "patches/alloc")
when NimMajor > 2 or (NimMajor == 2 and NimMinor >= 4):
  patchFile("stdlib", "malloc", "patches/malloc_nim24")
else:
  patchFile("stdlib", "malloc", "patches/malloc")
patchFile("malebolgia", "malebolgia", "patches/malebolgia")

# switches for debugging
# switch("d", "wasm3EnableStrace2")
# switch("d", "wasm3RecordBacktraces")
# switch("d", "wasm3LogModule")
# switch("d", "wasm3LogCompile")
# switch("d", "wasm3LogParse")
# switch("d", "wasm3LogRuntime")
# switch("d", "uiNodeDebugData")
# switch("d", "futureLogging")
# switch("d", "nimBurnFree")
# switch("d", "nimArcIds")
# switch("d", "traceArc")
# switch("d", "nimTypeNames")

when defined(linux):
  switch("nimcache", "nimcache/linux")
else:
  switch("nimcache", "nimcache/windows")

# Put custom build configs which shouldn't be commited in local.nims
when withDir(thisDir(), fileExists("local.nims")):
  include "local.nims"
