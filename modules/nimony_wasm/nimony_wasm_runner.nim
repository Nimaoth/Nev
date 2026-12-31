import std/[os, strformat, algorithm]
import misc/[custom_logger, util]
import service, config_provider, vfs, vfs_service, build_runner

# The `nimony-wasm` build runner, shared by the native and the browser backend: it compiles the
# current Nim file (plus the Nim files next to it) with Nimony and runs the result.

logCategory "nimony-wasm"

const
  maxProjectFiles = 300
  maxProjectBytes = 8 * 1024 * 1024
  skippedFolders = ["nimcache", "node_modules", "build", "bin", "deps"]

proc collectProject(vfs: VFS, mainFile: string): Future[NimonyResult[seq[NimonyFile]]] {.async: (raises: []).} =
  ## The main file becomes `main.nim`, the other Nim files below its folder keep their relative path.
  var files: seq[NimonyFile]
  var bytes = 0
  try:
    files.add NimonyFile(path: "main.nim", content: await vfs.read(mainFile))
    bytes += files[0].content.len
    let root = mainFile.splitPath.head
    var pending = @[("", 0)] # relative folder, depth
    while pending.len > 0 and files.len < maxProjectFiles:
      let (relative, depth) = pending.pop()
      let listing = await vfs.getDirectoryListing(if relative.len == 0: root else: root // relative)
      for name in listing.files.sorted:
        let path = if relative.len == 0: name else: relative // name
        let full = root // path
        if not name.endsWith(".nim") or full == mainFile:
          continue
        if files.len >= maxProjectFiles or bytes >= maxProjectBytes:
          break
        let content = await vfs.read(full)
        bytes += content.len
        files.add NimonyFile(path: path, content: content)
      if depth < 4:
        for name in listing.folders.sorted:
          if not name.startsWith(".") and name notin skippedFolders:
            let child = if relative.len == 0: name else: relative // name
            pending.add (child, depth + 1)
  except CatchableError as e:
    return err(e)
  return ok(files)

proc runNimonyBuild(request: BuildRunRequest, control: BuildRunControl): Future[Option[int]] {.gcsafe, async: (raises: []).} =
  let file = if request.file.len > 0: request.file else: request.command
  if file.len == 0:
    control.output("No file to build.\n")
    return int.none

  if not file.toLowerAscii.endsWith(".nim"):
    control.output(&"{file} is not a Nim file.\n")
    return int.none

  control.output(&"Compiling {file} with Nimony (WASM)\n")
  let project = await collectProject(getServiceChecked(VFSService).vfs, file)
  if project.isErr:
    control.output(&"Failed to read the project: {project.error.msg}\n")
    return int.none
  if control.cancelled:
    return int.none

  let compiled = await nimonyCompile(project.get)
  if compiled.isErr:
    control.output(&"Failed to compile: {compiled.error.msg}\n")
    return int.none
  let diagnostics = compiled.get.diagnostics
  if diagnostics.len > 0:
    control.output(diagnostics & "\n")
  if not compiled.get.succeeded:
    control.output("Compilation failed.\n")
    return 1.some
  if control.cancelled:
    return int.none

  control.output(&"Compiled {compiled.get.wasm.len} bytes. Running...\n")
  let ran = await nimonyRun(compiled.get.wasm)
  if ran.isErr:
    control.output(&"Failed to run: {ran.error.msg}\n")
    return int.none
  var text = ran.get.stdout & ran.get.stderr
  if text.len > 0 and not text.endsWith("\n"):
    text.add "\n"
  control.output(text)
  control.output(&"Exited with code {ran.get.exitCode}\n")
  return ran.get.exitCode.some

proc findToolchainDir(configured: string): string =
  if configured.len > 0:
    return configured
  when not defined(emscripten):
    let appDir = getAppDir()
    for dir in [appDir / "nimony-wasm", appDir / ".." / "nimony-wasm", getCurrentDir() / "nimony-wasm"]:
      if fileExists(dir / "manifest.json"):
        return dir.normalizedPath

proc init_module_nimony_wasm*() {.cdecl, exportc, dynlib.} =
  let services = getServices()
  if services == nil:
    log lvlWarn, "Failed to initialize init_module_nimony_wasm: no services found"
    return

  let config = services.getServiceChecked(ConfigService)
  config.registerSetting(SettingDescription(key: "nimony-wasm.toolchain-dir", name: "nimony-wasm.toolchain-dir",
    kind: SettingKind.Other, typeName: "string", default: "\"\"",
    docs: "Folder with the Nimony WASM toolchain (see tools/nimony_wasm.py). Native only, defaults to `nimony-wasm` next to the app or in the working directory."))
  nimonySetToolchainDir(findToolchainDir(config.runtime.get("nimony-wasm.toolchain-dir", "")))
  registerBuildRunner("nimony-wasm", proc(request: BuildRunRequest, control: BuildRunControl): Future[Option[int]] {.gcsafe, raises: [].} =
    runNimonyBuild(request, control))
