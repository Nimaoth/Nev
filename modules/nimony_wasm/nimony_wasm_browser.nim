import std/[tables]

# Browser backend: compiling and running happen in a worker (assets/nimony), reached through
# nimony_wasm_browser.c. Runs on the main thread, which also drives the async dispatcher.

{.compile: "nimony_wasm_browser.c".}

type Reply = tuple[json: JsonNode, wasm: seq[byte]]

proc nevNimonyStart(id, kind: cint, json: cstring, data: ptr byte, dataLen: csize_t) {.importc: "nev_nimony_start", cdecl.}

var nextRequest = 0
var pending: Table[int, Future[Reply]]

proc nevNimonyDone(id: cint, json: cstring, wasm: ptr UncheckedArray[byte], wasmLen: csize_t) {.exportc, cdecl.} =
  {.gcsafe.}:
    var fut: Future[Reply]
    if not pending.pop(id.int, fut):
      return
    var reply: Reply
    try:
      reply.json = parseJson($json)
    except CatchableError as e:
      reply.json = %*{"error": e.msg}
    if wasm != nil and wasmLen > 0:
      reply.wasm = newSeq[byte](wasmLen.int)
      copyMem(reply.wasm[0].addr, wasm, wasmLen.int)
    fut.complete(reply)

proc request(kind: cint, json: string, data: seq[byte] = @[]): Future[NimonyResult[Reply]] {.async: (raises: []).} =
  let id = nextRequest
  inc nextRequest
  let fut = newFuture[Reply]("nimony.request")
  {.gcsafe.}:
    pending[id] = fut
  let dataPtr = if data.len > 0: data[0].unsafeAddr else: nil
  nevNimonyStart(id.cint, kind, json.cstring, dataPtr, data.len.csize_t)
  try:
    let reply = await fut
    if reply.json.hasKey("error"):
      return err(newException(ValueError, reply.json["error"].getStr()))
    return ok(reply)
  except CatchableError as e:
    return err(e)

proc nimonySetToolchainDir*(dir: string) =
  discard # The worker loads the toolchain from nimony/ next to the page.

proc nimonyVersion*(): Future[NimonyResult[string]] {.async: (raises: []).} =
  let reply = await request(0, "{}")
  if reply.isErr:
    return err(reply.error)
  return ok(reply.get.json["version"].getStr())

proc nimonyCompile*(files: seq[NimonyFile]): Future[NimonyResult[NimonyCompileResult]] {.async: (raises: []).} =
  return await nimonyCompileWithOptions(files, NimonyCompileOptions())

proc nimonyCompileWithOptions*(files: seq[NimonyFile], options: NimonyCompileOptions): Future[NimonyResult[NimonyCompileResult]] {.async: (raises: []).} =
  var table = newJObject()
  for file in files:
    table[file.path] = %file.content
  let main = if options.mainPath.len > 0: options.mainPath else: "main.nim"
  let reply = await request(1, $(%*{"files": table, "options": {
    "main": main, "paths": options.searchPaths, "hostImports": options.hostImports
  }}))
  if reply.isErr:
    return err(reply.error)
  return ok(NimonyCompileResult(wasm: reply.get.wasm, diagnostics: reply.get.json["diagnostics"].getStr()))

proc nimonyRun*(wasm: seq[byte]): Future[NimonyResult[NimonyRunResult]] {.async: (raises: []).} =
  let reply = await request(2, "{}", wasm)
  if reply.isErr:
    return err(reply.error)
  let json = reply.get.json
  return ok(NimonyRunResult(stdout: json["stdout"].getStr(), stderr: json["stderr"].getStr(), exitCode: json["exitCode"].getInt()))
