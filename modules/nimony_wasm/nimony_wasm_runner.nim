import std/[os, strformat, algorithm]
import misc/[custom_logger, util]
import service, config_provider, vfs, vfs_service, build_runner, plugin_service

# The `nimony-wasm` build runner, shared by the native and the browser backend: it compiles the
# current Nim file (plus the Nim files next to it) with Nimony and runs the result.

logCategory "nimony-wasm"

const
  maxProjectFiles = 300
  maxProjectBytes = 8 * 1024 * 1024
  skippedFolders = ["nimcache", "node_modules", "build", "bin", "deps"]

proc collectProject(vfs: VFS, mainFile: string, mainName = "main.nim"): Future[NimonyResult[seq[NimonyFile]]] {.async: (raises: []).} =
  ## Other Nim files below the main file's folder keep their relative path.
  var files: seq[NimonyFile]
  var bytes = 0
  try:
    files.add NimonyFile(path: mainName, content: await vfs.read(mainFile))
    bytes += files[0].content.len
    if bytes > maxProjectBytes:
      return err(newException(ValueError, "Project exceeds the Nimony source size limit"))
    let root = mainFile.splitPath.head
    var pending = @[("", 0)] # relative folder, depth
    while pending.len > 0:
      let (relative, depth) = pending.pop()
      let listing = await vfs.getDirectoryListing(if relative.len == 0: root else: root // relative)
      for name in listing.files.sorted:
        let path = if relative.len == 0: name else: relative // name
        let full = root // path
        if not name.endsWith(".nim") or (relative.len == 0 and name == mainFile.extractFilename):
          continue
        if files.len >= maxProjectFiles:
          return err(newException(ValueError, "Project exceeds the Nimony source file limit"))
        let content = await vfs.read(full)
        bytes += content.len
        if bytes > maxProjectBytes:
          return err(newException(ValueError, "Project exceeds the Nimony source size limit"))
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

proc findPluginApiRoot(vfs: VFS, file, configured: string): Future[string] {.async: (raises: []).} =
  if configured.len > 0:
    return configured
  var dir = file.parentDirectory
  while dir.len > 0:
    if (await vfs.getFileKind(dir // "plugin_api_nimony/api.nim")) == FileKind.File.some and
        (await vfs.getFileKind(dir // "deps/nimwasmtime/src/wit_runtime.nim")) == FileKind.File.some:
      return dir
    let parent = dir.parentDirectory
    if parent == dir:
      break
    dir = parent
  if (await vfs.getFileKind("app://plugin_api_nimony/api.nim")) == FileKind.File.some and
      (await vfs.getFileKind("app://deps/nimwasmtime/src/wit_runtime.nim")) == FileKind.File.some:
    return "app://"

proc runNimonyPluginBuild(request: BuildRunRequest, control: BuildRunControl): Future[Option[int]] {.gcsafe, async: (raises: []).} =
  let file = (if request.file.len > 0: request.file else: request.command).replace('\\', '/')
  if file.len == 0:
    control.output("No file to build.\n")
    return int.none
  if not file.toLowerAscii.endsWith(".nim"):
    control.output(&"{file} is not a Nim file.\n")
    return int.none

  let vfs = getServiceChecked(VFSService).vfs
  let config = getServiceChecked(ConfigService)
  let apiRoot = await findPluginApiRoot(vfs, file, config.runtime.get("nimony-wasm.plugin-api-root", ""))
  if apiRoot.len == 0:
    control.output("Plugin API sources not found. Set nimony-wasm.plugin-api-root to the Nev source directory.\n")
    return int.none
  control.output(&"Compiling {file} as a plugin with Nimony (WASM)\n")
  let mainName = file.extractFilename
  let project = await collectProject(vfs, file, mainName)
  if project.isErr:
    control.output(&"Failed to read the project: {project.error.msg}\n")
    return int.none
  if control.cancelled:
    return int.none

  var files: seq[NimonyFile]
  for source in project.get:
    files.add NimonyFile(path: "plugins/current/" & source.path, content: source.content)
  try:
    let apiDir = apiRoot // "plugin_api_nimony"
    let listing = await vfs.getDirectoryListing(apiDir)
    for name in listing.files.sorted:
      if name.endsWith(".nim"):
        files.add NimonyFile(path: "plugin_api_nimony/" & name, content: await vfs.read(apiDir // name))
    for name in ["wit_types.nim", "wit_runtime.nim", "wit_runtime_exports.nim"]:
      files.add NimonyFile(path: "packages/wit/" & name, content: await vfs.read(apiRoot // "deps/nimwasmtime/src" // name))
  except CatchableError as e:
    control.output(&"Failed to read plugin API sources from {apiRoot}: {e.msg}\n")
    return int.none
  if control.cancelled:
    return int.none

  let compiled = await nimonyCompileWithOptions(files, NimonyCompileOptions(
    mainPath: "plugins/current/" & mainName, searchPaths: @["/packages/wit"], hostImports: true))
  if compiled.isErr:
    control.output(&"Failed to compile: {compiled.error.msg}\n")
    return int.none
  if compiled.get.diagnostics.len > 0:
    control.output(compiled.get.diagnostics & "\n")
  if not compiled.get.succeeded:
    control.output("Compilation failed.\n")
    return 1.some
  if control.cancelled:
    return int.none

  let outputPath = file[0 ..< file.len - 4] & ".m.wasm"
  var data = newString(compiled.get.wasm.len)
  copyMem(data[0].addr, compiled.get.wasm[0].unsafeAddr, data.len)
  try:
    await vfs.write(outputPath, data)
  except CatchableError as e:
    control.output(&"Failed to write {outputPath}: {e.msg}\n")
    return int.none
  control.output(&"Wrote {outputPath} ({data.len} bytes).\n")
  if control.cancelled:
    return int.none
  let plugins = getService(PluginService)
  if plugins.isNone:
    control.output("Plugin service is unavailable.\n")
    return 1.some
  let loadError = await plugins.get.loadBuiltPlugin(outputPath)
  if loadError.len > 0:
    control.output(loadError & "\n")
    return 1.some
  control.output("Plugin loaded.\n")
  return 0.some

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
  registerBuildRunner("nimony-wasm-plugin", proc(request: BuildRunRequest, control: BuildRunControl): Future[Option[int]] {.gcsafe, raises: [].} =
    runNimonyPluginBuild(request, control))
