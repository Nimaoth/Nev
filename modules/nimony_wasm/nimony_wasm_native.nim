import std/[os, locks, hashes, strformat, oids]
import zippy
import crunchy
import wasmtime except ok
import wasm_engine

# Native backend: the tools run as wasm32-wasi modules in wasmtime, on a scratch directory that
# is preopened as "/". Compiled programs run in a second instance with env.nim_write/nim_exit.

const mainId = "mai3r4ykk"
const needModuleExitCode = 75 # nimsem asks the host to parse or check an import and retries

type
  Toolchain = ref object
    version: string
    commit: string
    files: Table[string, string]
    stdlib: seq[tuple[name, data: string]]
    modules: Table[string, ptr ModuleT]

  ToolStep = tuple[code: int, output: string]

  RunState = object
    stdout: string
    stderr: string
    exitCode: int

var toolchainLock: Lock
initLock(toolchainLock)
var toolchainDir = ""
var toolchain: Toolchain = nil

proc nimonySetToolchainDir*(dir: string) =
  withLock toolchainLock:
    {.gcsafe.}:
      if toolchainDir != dir:
        toolchainDir = dir
        toolchain = nil

func normalizeProjectPath(path: string): string =
  var parts: seq[string]
  for part in ("/" & path.replace('\\', '/')).split('/'):
    if part == "..":
      if parts.len > 0:
        parts.setLen(parts.len - 1)
    elif part.len > 0 and part != ".":
      parts.add part
  "/" & parts.join("/")

proc toHex(digest: array[32, uint8]): string =
  for b in digest:
    result.add b.toHex(2).toLowerAscii

proc loadToolchain(dir: string): Toolchain {.raises: [CatchableError].} =
  if dir.len == 0:
    raise newException(ValueError, "The Nimony toolchain directory is not set")
  let manifest = parseJson(readFile(dir / "manifest.json"))
  result = Toolchain(version: manifest["version"].getStr(), commit: manifest["commit"].getStr())
  for name, info in manifest["files"]:
    let data = readFile(dir / name)
    if data.len != info["size"].getInt() or sha256(data).toHex != info["sha256"].getStr():
      raise newException(ValueError, "Checksum mismatch for " & name)
    result.files[name] = data

  # A JSON size table, a newline, then the raw files.
  let raw = uncompress(result.files["stdlib.pack"], dfGzip)
  let newline = raw.find('\n')
  var offset = newline + 1
  for name, size in parseJson(raw[0..<newline]):
    let size = size.getInt()
    result.stdlib.add (name, raw[offset..<offset + size])
    offset += size

proc getToolchain(): Toolchain {.raises: [CatchableError].} =
  withLock toolchainLock:
    {.gcsafe.}:
      if toolchain == nil:
        toolchain = loadToolchain(toolchainDir)
      return toolchain

proc getModule(self: Toolchain, tool: string): ptr ModuleT {.raises: [CatchableError].} =
  withLock toolchainLock:
    {.gcsafe.}:
      if tool notin self.modules:
        let module = getGlobalWasmEngine().newModule(self.files[tool & ".wasm"])
        if module.isErr:
          raise newException(ValueError, &"Failed to compile {tool}.wasm: {module.err.msg}")
        self.modules[tool] = module.val
      return self.modules[tool]

proc exitStatusOf(err: ptr ErrorT): int = err.exitStatus()

proc runTool(self: Toolchain, dir, tool: string, args: seq[string]): ToolStep {.raises: [].} =
  let stdoutPath = dir & ".stdout"
  let stderrPath = dir & ".stderr"
  try:
    let engine = getGlobalWasmEngine()
    let module = self.getModule(tool)
    let store = engine.newStore(nil, nil)
    let ctx = store.context
    defer: store.delete()

    var argv = @[cstring("/nimony/bin/" & tool)]
    for arg in args:
      argv.add arg.cstring
    let wasi = newWasiConfig()
    discard wasi.setArgv(argv.len.csize_t, cast[ptr UncheckedArray[cstring]](argv[0].addr))
    let dirPerms = WasiDirPermsRead.csize_t or WasiDirPermsWrite.csize_t
    let filePerms = WasiFilePermsRead.csize_t or WasiFilePermsWrite.csize_t
    if not wasi.preopenDir(dir.cstring, "/", dirPerms, filePerms):
      return (-1, "Failed to preopen " & dir)
    discard wasi.setStdoutFile(stdoutPath.cstring)
    discard wasi.setStderrFile(stderrPath.cstring)
    let wasiResult = ctx.setWasi(wasi).toResult(void)
    if wasiResult.isErr:
      return (-1, wasiResult.err.msg)

    let linker = engine.newLinker()
    defer: linker.delete()
    discard linker.defineWasi()
    var trap: ptr WasmTrapT = nil
    let instance = linker.instantiate(ctx, module, trap.addr)
    if instance.isErr:
      return (-1, instance.err.msg)
    if trap != nil:
      return (-1, trap.msg)
    let start = instance.val.getExport(ctx, "_start")
    if start.isNone:
      return (-1, tool & " has no _start")

    var code = 0
    var failure = ""
    let err = start.get.of_field.func_field.addr.call(ctx, [], [], trap.addr)
    if err != nil:
      code = err.exitStatusOf
      if code < 0:
        failure = err.msg
    elif trap != nil:
      code = trap.exitStatus
      if code < 0:
        failure = trap.msg
    if failure.len > 0:
      code = -1
    result.code = code
    if fileExists(stdoutPath):
      result.output.add readFile(stdoutPath)
    if fileExists(stderrPath):
      result.output.add readFile(stderrPath)
    result.output.add failure
  except CatchableError as e:
    return (-1, e.msg)
  finally:
    try:
      removeFile(stdoutPath)
      removeFile(stderrPath)
    except CatchableError:
      discard

proc compileNative(input: tuple[files: seq[NimonyFile], options: NimonyCompileOptions]): NimonyResult[NimonyCompileResult] {.gcsafe, raises: [].} =
  let (files, options) = input
  let mainPath = normalizeProjectPath(if options.mainPath.len > 0: options.mainPath else: "main.nim")
  let tc = try:
    getToolchain()
  except CatchableError as e:
    return err(e)

  let dir = getTempDir() / ("nimony-" & $genOid())
  var diagnostics: seq[string]
  try:
    createDir(dir / "out")
    for (name, data) in tc.stdlib:
      let path = dir / name
      createDir(path.parentDir)
      writeFile(path, data)
    for file in files:
      let path = dir / normalizeProjectPath(file.path)[1..^1]
      createDir(path.parentDir)
      writeFile(path, file.content)
  except CatchableError as e:
    return err(e)

  template fail(): untyped =
    return ok(NimonyCompileResult(diagnostics: diagnostics.join("\n")))

  proc step(tool: string, args: seq[string]): int =
    let (code, output) = tc.runTool(dir, tool, args)
    if output.len > 0:
      diagnostics.add output.strip(leading = false)
    code

  defer:
    try:
      removeDir(dir)
    except CatchableError:
      discard

  var ids: seq[tuple[path, id: string]]
  let paths = files.mapIt(normalizeProjectPath(it.path)).sorted
  for i, path in paths:
    ids.add (path, if path == mainPath: mainId else: "web_" & $i)
  if ids.allIt(it.path != mainPath):
    return ok(NimonyCompileResult(diagnostics: "Error: the project needs " & mainPath))

  let multiple = files.len > 1 or mainPath != "/main.nim"
  if multiple:
    var table = newJObject()
    for (path, id) in ids:
      table[path] = %id
    try:
      writeFile(dir / "modules.json", $table)
    except CatchableError as e:
      return err(e)

  let flags = "--flags:br"
  var check = @["--base:.", "--cpu:wasm32", "--os:standalone", "--bits:32", "--define:nimNativeAlloc",
    flags, "--nimcache:.", "--stdcachedir:/std", "--path:/"]
  for path in options.searchPaths:
    check.add "--path:" & normalizeProjectPath(path)

  type Pending = tuple[id, path: string, isInclude: bool]
  var plan: seq[string]
  var stack: seq[Pending] = @[(mainId, mainPath, false)]
  while stack.len > 0:
    let module = stack[^1]
    let parsed = module.id & ".p.nif"
    if not fileExists(dir / parsed):
      if step("webparse", if multiple: @[module.path, parsed] else: @[]) != 0:
        fail()
    if module.isInclude:
      stack.setLen(stack.len - 1)
      continue

    let code = step("nimsem", check & @["m"] & (if module.id == mainId: @["--isMain"] else: @[]) & @[parsed])
    if code == needModuleExitCode and multiple:
      diagnostics.setLen(max(0, diagnostics.len - 1))
      var request: JsonNode
      try:
        request = parseJson(readFile(dir / "request.json"))
        removeFile(dir / "request.json")
      except CatchableError:
        diagnostics.add "Error: invalid module request"
        fail()
      let path = request{"path"}.getStr()
      let location = request{"location"}.getStr()
      let id = ids.filterIt(it.path == path).mapIt(it.id)
      if id.len == 0:
        diagnostics.add (location & " Error: unknown source path: " & path).strip
        fail()
      if stack.anyIt(it.path == path):
        diagnostics.add (location & " Error: import cycle: " & (stack.mapIt(it.path) & path).join(" -> ")).strip
        fail()
      stack.add (id[0], path, request{"include"}.getBool())
      continue
    if code != 0:
      fail()
    plan.add module.id
    stack.setLen(stack.len - 1)

  for id in plan:
    let args = @["c", "--bits:32", "--cpu:le", "--outdir:out", "--os:Standalone", "--stdcachedir:/std", flags] &
      (if id == mainId: @["--isMain"] else: @[]) & @["--app:console", id & ".s.nif"]
    if step("shoggoth", args) != 0:
      fail()

  let lowered = plan.filterIt(it != mainId).mapIt("out/" & it & ".x.nif")
  let libs = tc.stdlib.mapIt(it.name).filterIt(it.endsWith(".x.nif")).mapIt(it[1..^1])
  if step("shoggoth", @["d", "--bits:32", "--cpu:le", "--outdir:out", "out/" & mainId & ".x.nif"] & lowered & libs) != 0:
    fail()
  if step("jorogumo", @["w", "--plat:standalone", "--plat:wasm32"] &
      (if options.hostImports: @["--host-imports"] else: @[]) &
      @["-o:main.wasm", "out/" & mainId & ".c.nif"]) != 0:
    fail()

  try:
    let wasm = readFile(dir / "main.wasm")
    var compiled = NimonyCompileResult(diagnostics: diagnostics.join("\n"), wasm: newSeq[byte](wasm.len))
    if wasm.len > 0:
      copyMem(compiled.wasm[0].addr, wasm[0].unsafeAddr, wasm.len)
    return ok(compiled)
  except CatchableError as e:
    return err(e)

proc nimWrite(ctx: ptr ContextT, caller: ptr CallerT, state: ptr RunState, params: var openArray[ValRawT]): ptr WasmTrapT =
  let fd = params[0].i32
  let memory = caller.getExport("memory")
  if memory.isNone or fd notin {1'i32, 2'i32}:
    params[0].i32 = -1
    return nil
  let mem = initWasmMemory(ctx, memory.get.of_field.memory.addr)
  let len = params[2].i32.int
  var text = newString(len)
  if len > 0:
    copyMem(text[0].addr, mem.getRawPtr(params[1].i32.WasmPtr), len)
  if fd == 1:
    state.stdout.add text
  else:
    state.stderr.add text
  params[0].i32 = len.int32
  nil

proc nimExit(ctx: ptr ContextT, caller: ptr CallerT, state: ptr RunState, params: var openArray[ValRawT]): ptr WasmTrapT =
  state.exitCode = params[0].i32.int
  const msg = "nim_exit"
  newTrap(msg.cstring, msg.len.csize_t)

proc runNative(wasm: seq[byte]): NimonyResult[NimonyRunResult] {.gcsafe, raises: [].} =
  try:
    let engine = getGlobalWasmEngine()
    let module = engine.newModule(wasm)
    if module.isErr:
      return err(newException(ValueError, "Invalid module: " & module.err.msg))
    let store = engine.newStore(nil, nil)
    let ctx = store.context
    defer: store.delete()

    var state = RunState()
    let linker = engine.newLinker()
    defer: linker.delete()
    discard linker.defineFuncUnchecked[:RunState]("env", "nim_write", nimWrite,
      newFuncType([WasmValkind.I32, WasmValkind.I32, WasmValkind.I32], [WasmValkind.I32]), state.addr)
    discard linker.defineFuncUnchecked[:RunState]("env", "nim_exit", nimExit,
      newFuncType([WasmValkind.I32], []), state.addr)

    var trap: ptr WasmTrapT = nil
    let instance = linker.instantiate(ctx, module.val, trap.addr)
    if instance.isErr:
      return err(newException(ValueError, instance.err.msg))
    if trap != nil:
      return err(newException(ValueError, trap.msg))
    let start = instance.val.getExport(ctx, "_start")
    if start.isNone:
      return err(newException(ValueError, "The module has no _start"))

    let callError = start.get.of_field.func_field.addr.call(ctx, [], [], trap.addr)
    # nim_exit stops the program by trapping; the call reports that either as an error or a trap.
    if callError != nil and not callError.msg.contains("nim_exit"):
      return err(newException(ValueError, callError.msg))
    if trap != nil and not trap.msg.contains("nim_exit"):
      return err(newException(ValueError, trap.msg))
    return ok(NimonyRunResult(stdout: state.stdout, stderr: state.stderr, exitCode: state.exitCode))
  except CatchableError as e:
    return err(e)

proc versionNative(_: bool): NimonyResult[string] {.gcsafe, raises: [].} =
  try:
    let tc = getToolchain()
    let dir = getTempDir() / ("nimony-" & $genOid())
    createDir(dir)
    defer: removeDir(dir)
    let (code, output) = tc.runTool(dir, "nimsem", @["--version"])
    let reported = output.strip.splitWhitespace()
    if code != 0 or reported.len == 0 or reported[0] != tc.version:
      return err(newException(ValueError, &"nimsem --version failed: {output}"))
    return ok(tc.version)
  except CatchableError as e:
    return err(e)

proc nimonyVersion*(): Future[NimonyResult[string]] {.async: (raises: []).} =
  try:
    return await spawnAsync(versionNative, true)
  except CatchableError as e:
    return err(e)

proc nimonyCompile*(files: seq[NimonyFile]): Future[NimonyResult[NimonyCompileResult]] {.async: (raises: []).} =
  return await nimonyCompileWithOptions(files, NimonyCompileOptions())

proc nimonyCompileWithOptions*(files: seq[NimonyFile], options: NimonyCompileOptions): Future[NimonyResult[NimonyCompileResult]] {.async: (raises: []).} =
  try:
    return await spawnAsync(compileNative, (files, options))
  except CatchableError as e:
    return err(e)

proc nimonyRun*(wasm: seq[byte]): Future[NimonyResult[NimonyRunResult]] {.async: (raises: []).} =
  try:
    return await spawnAsync(runNative, wasm)
  except CatchableError as e:
    return err(e)
