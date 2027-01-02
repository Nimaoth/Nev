discard """
cmd: "nim $target $options -d:featMemChannels $file"
"""

import std/[unittest, json, os, strutils, options, tempfiles]
import misc/custom_async
import misc/channel
import results
import nimony_wasm/nimony_wasm
import build_runner, service, config_provider, vfs, vfs_local, vfs_service
import plugin_service, plugin_system_wasm/plugin_system_wasm, command_service
import input_handler/input_handler, platform, document_editor
import command_line, register, layout/layout, event_service, session, move_database
import log

# Compiles and runs the shared cases (also used by the browser and Node checks) with wasmtime.
# Needs nimony-wasm/ from tools/nimony_wasm.py.

const root = currentSourcePath().parentDir.parentDir.parentDir
let toolchainDir = getEnv("NIMONY_WASM_DIR", root / "nimony-wasm")

template unwrap[T](res: NimonyResult[T]): T =
  let r = res
  if r.isErr:
    raise newException(ValueError, r.error.msg)
  r.get

type OutputBuffer = ref object
  text: string

proc captureOutput(): tuple[control: BuildRunControl, output: OutputBuffer] =
  let output = OutputBuffer()
  let control = BuildRunControl(output: proc(text: string) {.gcsafe, raises: [].} = output.text.add text)
  (control, output)

suite "nimony wasm":
  nimonySetToolchainDir(toolchainDir)

  test "in-memory log channels are available before the drain thread starts":
    discard newLogChannel("immediate-test", {LogInMemory})
    discard newLogChannel("non-memory-test", {LogStdout})
    var found = false
    for channel in getMemChannels():
      if channel.name == "immediate-test":
        found = true
      check channel.name != "non-memory-test"
    check found

  test "version":
    let manifest = parseFile(toolchainDir / "manifest.json")
    check waitFor(nimonyVersion()).unwrap == manifest["version"].getStr()

  for c in parseFile(root / "tests" / "nimony" / "cases.json"):
    test c["name"].getStr():
      var files: seq[NimonyFile]
      for path, content in c["files"]:
        files.add NimonyFile(path: path, content: content.getStr())
      let compiled = waitFor(nimonyCompile(files)).unwrap
      if c.hasKey("diagnostics"):
        check not compiled.succeeded
        check c["diagnostics"].getStr() in compiled.diagnostics
      else:
        check compiled.succeeded
        let run = waitFor(nimonyRun(compiled.wasm)).unwrap
        check run.stdout == c["stdout"].getStr()
        check run.exitCode == c["exitCode"].getInt()

  test "compile plugin sources with host imports":
    var files = @[NimonyFile(path: "plugins/current/hello_nimony.nim",
      content: readFile(root / "plugins" / "hello_nimony" / "hello_nimony.nim"))]
    for path in walkFiles(root / "plugin_api_nimony" / "*.nim"):
      files.add NimonyFile(path: "plugin_api_nimony/" & path.extractFilename, content: readFile(path))
    for name in ["wit_types.nim", "wit_runtime.nim", "wit_runtime_exports.nim"]:
      files.add NimonyFile(path: "packages/wit/" & name, content: readFile(root / "deps" / "nimwasmtime" / "src" / name))
    let compiled = waitFor(nimonyCompileWithOptions(files, NimonyCompileOptions(
      mainPath: "plugins/current/hello_nimony.nim", searchPaths: @["/packages/wit"], hostImports: true))).unwrap
    check compiled.succeeded
    if not compiled.succeeded:
      echo compiled.diagnostics
    else:
      var wasm = newString(compiled.wasm.len)
      copyMem(wasm[0].addr, compiled.wasm[0].unsafeAddr, wasm.len)
      check wasm.startsWith("\0asm")
      check "nev:plugins/core" in wasm
      check "api-version" in wasm
      check "get-time" in wasm
      check "init_plugin" in wasm

  test "missing configured entry point":
    let compiled = waitFor(nimonyCompileWithOptions(@[NimonyFile(path: "main.nim", content: "")],
      NimonyCompileOptions(mainPath: "other.nim"))).unwrap
    check not compiled.succeeded
    check "other.nim" in compiled.diagnostics

  test "plugin runner loads and reloads the compiled plugin":
    init_module_log()
    let dir = createTempDir("nimony-runner-", "", root / "testresults" / "nev-build")
    defer: removeDir(dir)
    let source = dir / "hello.nim"
    let outputPath = dir / "hello.m.wasm"
    writeFile(source, readFile(root / "plugins" / "hello_nimony" / "hello_nimony.nim"))
    writeFile(dir / "manifest.json", """{"name":"Hello Nimony","wasm":"hello.m.wasm","permissions":{"time":true}}""")
    let local = newVFSLocal()
    let filesystem = newVFS()
    filesystem.mount("", newVFSLink(local, ""))
    filesystem.mount("ws0://", newVFSLink(local, root.normalizeNativePath))
    gServices = Services()
    gServices.addService(ConfigService())
    gServices.addService(VFSService(vfs: filesystem))
    gServices.addService(EventHandlerService())
    init_module_command_service()
    let platformService = PlatformService()
    gServices.addService(platformService)
    platformService.setPlatform(Platform())
    gServices.addService(DocumentEditorService())
    gServices.addService(CommandLineService())
    gServices.addService(Registers())
    gServices.addService(LayoutService())
    gServices.addService(EventService())
    gServices.addService(SessionService())
    gServices.addService(MoveDatabase())
    init_module_plugin_service()
    gServices.waitForServices()
    let plugins = gServices.getServiceChecked(PluginService)
    plugins.addPluginSystem(newPluginSystemWasm(gServices))
    init_module_nimony_wasm()
    nimonySetToolchainDir(toolchainDir)
    let runner = getBuildRunner("nimony-wasm-plugin")
    require runner.isSome
    let (control, output) = captureOutput()
    let request = BuildRunRequest(file: source)
    check waitFor((runner.get)(request, control)) == 0.some
    check fileExists(outputPath)
    let built = readFile(outputPath)
    check built.startsWith("\0asm")
    check "nev:plugins/core" in built
    check "Wrote " in output.text
    require plugins.plugins.len == 1
    check plugins.plugins[0].state == Loaded
    check plugins.plugins[0].permissions.time
    let logChannels = getMemChannels()
    var pluginLogFound = false
    for channel in logChannels:
      if channel.name == "plugins":
        pluginLogFound = true
        var text = ""
        for i in 0 ..< 200:
          var buffer: array[4096, uint8]
          let count = channel.stdout.read(buffer)
          for j in 0 ..< count:
            text.add char(buffer[j])
          if "Hello from a plugin built with Nimony" in text:
            break
          sleep(10)
        check "Hello from a plugin built with Nimony" in text
    check pluginLogFound
    let firstInstance = plugins.plugins[0].instance

    let workspaceRequest = BuildRunRequest(file: "ws0://testresults/nev-build/" & dir.extractFilename & "/hello.nim")
    check waitFor((runner.get)(workspaceRequest, control)) == 0.some
    check readFile(outputPath).startsWith("\0asm")
    check plugins.plugins.len == 1
    check plugins.plugins[0].state == Loaded
    check plugins.plugins[0].instance != firstInstance
    let reloadedInstance = plugins.plugins[0].instance

    writeFile(source, "this is not Nim syntax (\n")
    output.text.setLen(0)
    check waitFor((runner.get)(request, control)) == 1.some
    check "Compilation failed." in output.text
    check readFile(outputPath) == built
    check plugins.plugins[0].state == Loaded
    check plugins.plugins[0].instance == reloadedInstance
    control.cancelled = true
    check waitFor((runner.get)(request, control)).isNone
    check readFile(outputPath) == built
    control.cancelled = false
    output.text.setLen(0)
    writeFile(source, repeat("x", 8 * 1024 * 1024 + 1))
    check waitFor((runner.get)(request, control)).isNone
    check "source size limit" in output.text
    check readFile(outputPath) == built

    let otherDir = dir / "other"
    createDir(otherDir)
    let otherOutput = otherDir / "other.m.wasm"
    writeFile(otherOutput, built)
    writeFile(otherDir / "manifest.json", """{"name":"Other","wasm":"wrong.m.wasm"}""")
    check "does not point" in waitFor(plugins.loadBuiltPlugin(otherOutput.normalizeNativePath))
    check plugins.plugins.len == 1
    removeFile(otherDir / "manifest.json")
    check waitFor(plugins.loadBuiltPlugin(otherOutput.normalizeNativePath)) == ""
    require plugins.plugins.len == 2
    check plugins.plugins[1].state == Loaded

    plugins.plugins[1].state = Disabled
    check "disabled" in waitFor(plugins.loadBuiltPlugin(otherOutput.normalizeNativePath))
    plugins.plugins[1].state = Loaded
    plugins.pluginSystems.setLen(0)
    check "Failed to load" in waitFor(plugins.loadBuiltPlugin(otherOutput.normalizeNativePath))
    check plugins.plugins[1].state == Failed
    writeFile(source, readFile(root / "plugins" / "hello_nimony" / "hello_nimony.nim"))
    output.text.setLen(0)
    check waitFor((runner.get)(request, control)) == 1.some
    check "Failed to load plugin" in output.text
    check plugins.plugins[0].state == Failed
