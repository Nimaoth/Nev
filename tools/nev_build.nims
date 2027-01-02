import std/[algorithm, os, parseopt, compilesettings, strformat, strutils, json, tables, hashes]

# Helper functions

var exitCode = 0

proc cpDir2(src: string, dst: string) =
  let name = src.splitPath[1]
  if dirExists src:
    echo "Copy ", name, "/ to ", dst/name
    cpDir src, dst/name
  else:
    echo "[ERROR] Dir " & src & " does not exist"
    exitCode = 1

proc cpFile2(src: string, dst: string, optional: bool = false) =
  let name = src.splitPath[1]
  try:
    if fileExists src:
      echo "Copy ", src, " to ", dst/name
      cpFile src, dst/name
    else:
      if not optional:
        echo "[ERROR] File " & src & " does not exist"
        exitCode = 1
  except CatchableError as e:
    if not optional:
      echo "[ERROR] Failed to copy file " & src & ": " & e.msg
      exitCode = 1

template catch(exp: untyped, then: untyped): untyped =
  try:
    exp
  except CatchableError:
    then

############################################################################################################

const version = "0.6.0"
const releaseWindows = &"nev-{version}-x86_64-pc-windows-gnu"
const releaseLinux = &"nev-{version}-x86_64-unknown-linux-gnu"
const releaseLinuxMusl = &"nev-{version}-x86_64-unknown-linux-musl"

proc copySharedFilesTo(dir: string) =
  mkDir dir / "assets"
  for shader in ["basic.vert.dxil", "basic.frag.dxil",
      "basic.vert.spv", "basic.frag.spv"]:
    cpFile2 "assets" / shader, dir / "assets"
  cpDir2 "config", dir
  cpDir2 "fonts", dir
  cpDir2 "languages", dir
  cpDir2 "themes", dir
  cpDir2 "docs", dir
  cpDir2 "res", dir
  cpDir2 "plugins", dir
  cpDir2 "plugin_api", dir
  mkDir dir / "src"
  mkDir dir / "src/misc"
  cpFile2 "src/misc/input_api.nim", dir / "src"
  cpFile2 "src/misc/custom_unicode.nim", dir / "src/misc"
  cpFile2 "src/misc/embed_source.nim", dir / "src/misc"
  cpFile2 "src/misc/event.nim", dir / "src/misc"
  cpFile2 "src/misc/id.nim", dir / "src/misc"
  cpFile2 "src/misc/macro_utils.nim", dir / "src/misc"
  cpFile2 "src/misc/myjsonutils.nim", dir / "src/misc"
  cpFile2 "src/misc/timer.nim", dir / "src/misc"
  cpFile2 "src/misc/util.nim", dir / "src/misc"
  cpFile2 "src/misc/wrap.nim", dir / "src/misc"
  cpFile2 "src/scripting_api.nim", dir / "src"
  cpDir2 "patches", dir
  cpDir2 "LICENSES", dir
  cpFile2 "LICENSE", dir
  cpFile2 "nev.nimble", dir
  cpFile2 "config.nims", dir

  let stdPath = querySetting(libPath)
  mkDir dir / "nim_std"
  cpDir2 stdPath / "pure", dir / "nim_std"
  cpDir2 stdPath / "core", dir / "nim_std"
  cpDir2 stdPath / "std", dir / "nim_std"
  cpDir2 stdPath / "system", dir / "nim_std"
  cpFile2 stdPath / "system.nim", dir / "nim_std"
  cpFile2 stdPath / "stdlib.nimble", dir / "nim_std"

var isCINimbleCached = "0"
var cmds = newSeq[string]()
var nuigiDir = getEnv("NUIGI_DIR", "deps" / "nuigi").absolutePath
var nuigiPinDir = r"C:\dev\nuigi"
var memoryProfilerDir = getEnv("MEMORY_PROFILER_DIR", r"C:\dev\nprof").absolutePath
var depsDir = "deps".absolutePath
var lockFile = "atlas.lock".absolutePath
var nimCompiler = "nim"
var nimCompilerOverridden = false
var wasmEmbeds: seq[(string, string)]
const buildInfoPath = ".nev-build-info.json"
let buildCommandLine = block:
  var arguments = newSeq[string]()
  for index in 0 .. paramCount():
    arguments.add paramStr(index).quoteShell
  arguments.join(" ")

proc recordSuccessfulBuild(buildType, outputPath: string) =
  let info = %*{
    "buildType": buildType,
    "output": outputPath,
    "commandLine": buildCommandLine,
  }
  try:
    writeFile(buildInfoPath, info.pretty & "\n")
  except CatchableError as e:
    echo "[WARN] Executable build succeeded, but failed to write ", buildInfoPath, ": ", e.msg

proc warnIfStaticBuild() =
  if not fileExists(buildInfoPath):
    echo "[WARN] No executable build metadata found; module changes may not be loaded. Run build-dynamic before testing rebuilt modules."
    return
  try:
    let info = parseJson(readFile(buildInfoPath))
    if info.kind != JObject or not info.hasKey("buildType") or
        info["buildType"].kind != JString:
      echo "[WARN] Invalid executable build metadata in ", buildInfoPath
      return
    let buildType = info["buildType"].getStr
    if buildType == "static":
      let output = if info.hasKey("output") and info["output"].kind == JString:
          info["output"].getStr
        else:
          "the latest executable"
      let commandLine = if info.hasKey("commandLine") and info["commandLine"].kind == JString:
          info["commandLine"].getStr
        else:
          "<unavailable>"
      echo "[WARN] Latest executable build is static; rebuilt modules will not be loaded by ",
        output, ". Build command: ", commandLine
    elif buildType != "dynamic":
      echo "[WARN] Unknown executable build type in ", buildInfoPath, ": ", buildType
  except CatchableError as e:
    echo "[WARN] Failed to read executable build metadata ", buildInfoPath, ": ", e.msg

const unitTestRoot = "tests/unit"
const unitTestOutputRoot = "testresults/nev-build"
const repoRoot = currentSourcePath().parentDir.parentDir

proc unitTestFiles(): seq[string] =
  for path in walkDirRec(repoRoot / unitTestRoot):
    if path.splitFile.ext == ".nim":
      result.add path
  result.sort()

proc resolveUnitTest(name: string): string =
  var relativeName = name.replace('\\', '/')
  if relativeName.startsWith(unitTestRoot & "/"):
    relativeName = relativeName[(unitTestRoot.len + 1) .. ^1]
  if not relativeName.endsWith(".nim"):
    relativeName.add ".nim"
  if relativeName.len <= 4 or relativeName.startsWith("/") or
      relativeName.contains(":"):
    echo "[ERROR] Provide a unit-test name or a path relative to ", unitTestRoot
    quit 1
  for part in relativeName.split('/'):
    if part.len == 0 or part in [".", ".."]:
      echo "[ERROR] Unit-test paths must stay under ", unitTestRoot
      quit 1
  result = repoRoot / unitTestRoot / relativeName
  if not fileExists(result):
    echo "[ERROR] Unit test not found: ", name
    quit 1

proc unitTestArtifactName(testFile: string): string =
  var relativeName = relativePath(testFile, repoRoot / unitTestRoot).replace('\\', '/')
  if relativeName.endsWith(".nim"):
    relativeName.setLen(relativeName.len - 4)
  relativeName.replace("/", "_")

proc runFromRepo(command: string): tuple[output: string, exitCode: int] =
  let shellCommand = when defined(windows):
    "cmd /c cd /d " & repoRoot.quoteShell & " && " & command
  else:
    "sh -c " & ("cd " & repoRoot.quoteShell & " && " & command).quoteShell
  gorgeEx(shellCommand)

proc unitTestCompilerCommand(testFile, options: string): string =
  var command = "nim $target $options $file"
  let source = readFile(testFile).strip()
  const headerStart = "discard \"\"\""
  if source.startsWith(headerStart):
    let headerEnd = source.find("\"\"\"", headerStart.len)
    if headerEnd < 0:
      raise newException(ValueError, "Unterminated unit-test header")
    for line in source[headerStart.len ..< headerEnd].splitLines:
      let field = line.strip()
      if field.startsWith("cmd:"):
        let value = parseJson(field[4 .. ^1].strip())
        if value.kind != JString:
          raise newException(ValueError, "Unit-test cmd must be a quoted string")
        if value.getStr.len > 0:
          command = value.getStr
        break
  if nimCompilerOverridden and command.startsWith("nim "):
    command = nimCompiler.quoteShell & command[3 .. ^1]
  command % ["target", "c", "options", options, "file", testFile.quoteShell]

proc runUnitTests(testFiles: openArray[string]) =
  if testFiles.len == 0:
    echo "[ERROR] No unit tests found under ", unitTestRoot
    exitCode = 1
    return

  let outputRoot = repoRoot / unitTestOutputRoot
  let binDir = outputRoot / "bin"
  let logDir = outputRoot / "logs"
  let cacheDir = outputRoot / "nimcache"
  mkDir binDir
  mkDir logDir
  mkDir cacheDir

  var passed = 0
  var failed: seq[string]
  for testFile in testFiles:
    let artifactName = unitTestArtifactName(testFile)
    let executable = binDir / (artifactName &
      (when defined(windows): ".exe" else: ""))
    let logPath = logDir / (artifactName & ".log")
    let displayName = relativePath(testFile, repoRoot / unitTestRoot)
    echo "\n=== Running ", displayName, " ==="
    var output: string
    var code = 1
    try:
      let options = ("--out:" & executable).quoteShell & " " &
        ("--nimcache:" & cacheDir).quoteShell
      let nimCommand = unitTestCompilerCommand(testFile, options)
      let (compileOutput, compileCode) = runFromRepo(nimCommand)
      output = "Command: " & nimCommand & "\n" & compileOutput
      code = compileCode
    except ValueError as e:
      output = "[ERROR] Invalid unit-test command: " & e.msg
    except JsonParsingError as e:
      output = "[ERROR] Invalid unit-test command: " & e.msg
    if code == 0:
      let (testOutput, testCode) = runFromRepo(executable.quoteShell)
      if testOutput.len > 0:
        if output.len > 0:
          output.add "\n"
        output.add testOutput
      code = testCode
    if output.len > 0:
      echo output
    writeFile(logPath, output)
    if code == 0:
      inc passed
      echo "[PASS] ", displayName
    else:
      failed.add displayName
      echo "[FAIL] ", displayName, " (exit code ", code, "; log: ", logPath, ")"

  echo "\nUnit tests: ", passed, " passed, ", failed.len, " failed."
  if failed.len > 0:
    exitCode = 1

proc clearUnitTestOutputs() =
  let outputRoot = repoRoot / unitTestOutputRoot
  if dirExists(outputRoot):
    rmDir(outputRoot)
    echo "Cleared test binaries, logs, and Nim cache in ", unitTestOutputRoot
  else:
    echo "No test outputs to clear."

type LockedDependency = object
  name, path, url, commit: string

proc dependencyError(message: string) =
  echo "[ERROR] ", message
  quit 1

proc gitOutput(path, args: string): string =
  let command = "git --no-pager -C " & path.quoteShell & " " & args
  let (output, code) = gorgeEx(command)
  if code != 0:
    dependencyError(command & "\n" & output)
  output.strip

proc replaceCommit(text, prefix, suffix, commit, description: string): string =
  let start = text.find(prefix)
  if start < 0 or text.find(prefix, start + prefix.len) >= 0:
    dependencyError("Expected exactly one " & description)
  let hashStart = start + prefix.len
  let hashEnd = text.find(suffix, hashStart)
  if hashEnd < 0:
    dependencyError("Missing terminator for " & description)
  let oldHash = text[hashStart ..< hashEnd]
  if oldHash.len == 0 or oldHash.toLowerAscii.strip(chars = {'0'..'9', 'a'..'f'}).len != 0:
    dependencyError("Invalid commit hash for " & description)
  text[0 ..< hashStart] & commit & text[hashEnd .. ^1]

proc updateNuigiPin() =
  let commit = gitOutput(nuigiPinDir, "rev-parse --verify HEAD")
  if commit.len != 40 or commit.toLowerAscii.strip(chars = {'0'..'9', 'a'..'f'}).len != 0:
    dependencyError("Expected a full Git commit hash from " & nuigiPinDir)
  try:
    let lock = readFile(lockFile)
    let urlPrefix = "https://github.com/Nimaoth/nuigi#"
    var newLock = replaceCommit(lock, urlPrefix, "\\\"", commit, "nuigi requirement in " & lockFile)
    let entryPrefix = "\"nuigi.Nimaoth.github.com\": {"
    let entryStart = newLock.find(entryPrefix)
    if entryStart < 0 or newLock.find(entryPrefix, entryStart + entryPrefix.len) >= 0:
      dependencyError("Expected exactly one nuigi entry in " & lockFile)
    let entryEnd = newLock.find('}', entryStart)
    if entryEnd < 0:
      dependencyError("Missing terminator for nuigi entry in " & lockFile)
    let entry = newLock[entryStart .. entryEnd]
    let updatedEntry = replaceCommit(entry, "\"commit\": \"", "\"", commit, "nuigi commit in " & lockFile)
    newLock = newLock[0 ..< entryStart] & updatedEntry & newLock[entryEnd + 1 .. ^1]
    if newLock != lock:
      writeFile(lockFile, newLock)
    echo "Nuigi pinned to ", commit, " from ", nuigiPinDir
  except CatchableError as e:
    dependencyError("Failed to update nuigi pin: " & e.msg)

proc pinRequirements(text, url, commit: string): string =
  ## Points every `<url>#<hash>` requirement in `text` to `commit`, abbreviated hashes of the same commit are kept.
  let prefix = url & "#"
  var pos = 0
  while true:
    let start = text.find(prefix, pos)
    if start < 0:
      result.add text[pos .. ^1]
      break
    let hashStart = start + prefix.len
    var hashEnd = hashStart
    while hashEnd < text.len and text[hashEnd] in {'0'..'9', 'a'..'f', 'A'..'F'}:
      inc hashEnd
    let oldHash = text[hashStart ..< hashEnd]
    result.add text[pos ..< hashStart]
    result.add(if oldHash.len == 0 or commit.startsWith(oldHash.toLowerAscii): oldHash else: commit)
    pos = hashEnd

proc pinDependencies() =
  ## Updates atlas.lock to the commits currently checked out in the dependencies.
  let lock = readFile(lockFile)
  var newLock = lock
  var pinned, unchanged, skipped = 0
  try:
    let lockJson = parseJson(lock)
    if lockJson.kind != JObject or not lockJson.hasKey("items") or lockJson["items"].kind != JObject:
      dependencyError("Lock file must contain an 'items' object: " & lockFile)
    for name, item in lockJson["items"].pairs:
      for field in ["dir", "url", "commit"]:
        if not item.hasKey(field) or item[field].kind != JString or item[field].getStr.len == 0:
          dependencyError("Missing or invalid '" & field & "' in lock entry: " & name)
      let dir = item["dir"].getStr.replace('\\', '/')
      if not dir.startsWith("$deps/"):
        dependencyError("Expected a $deps/ directory for " & name & ": " & dir)
      let path = (depsDir / dir[6..^1]).absolutePath
      if not dirExists(path / ".git"):
        echo "[WARN] Skip ", name, ": no Git checkout in ", path
        inc skipped
        continue

      let (headOutput, headCode) = gorgeEx("git --no-pager -C " & path.quoteShell & " rev-parse --verify HEAD")
      let commit = headOutput.strip.toLowerAscii
      if headCode != 0 or commit.len != 40 or commit.strip(chars = {'0'..'9', 'a'..'f'}).len != 0:
        echo "[WARN] Skip ", name, ": cannot read HEAD of ", path
        inc skipped
        continue
      let (status, _) = gorgeEx("git --no-pager -C " & path.quoteShell & " status --porcelain --untracked-files=no")
      if status.strip.len > 0:
        echo "[WARN] ", name, " has uncommitted changes, they are not part of the pinned commit"

      let oldCommit = item["commit"].getStr.toLowerAscii
      if commit == oldCommit:
        inc unchanged
        continue

      let entryPrefix = "\"" & name & "\": {"
      let entryStart = newLock.find(entryPrefix)
      if entryStart < 0 or newLock.find(entryPrefix, entryStart + entryPrefix.len) >= 0:
        dependencyError("Expected exactly one entry for " & name & " in " & lockFile)
      let entryEnd = newLock.find('}', entryStart)
      if entryEnd < 0:
        dependencyError("Missing terminator for " & name & " entry in " & lockFile)
      let entry = replaceCommit(newLock[entryStart .. entryEnd], "\"commit\": \"", "\"", commit, "commit of " & name & " in " & lockFile)
      newLock = newLock[0 ..< entryStart] & entry & newLock[entryEnd + 1 .. ^1]

      let url = item["url"].getStr
      newLock = pinRequirements(newLock, url, commit)
      echo name, ": ", oldCommit[0 ..< 7], " -> ", commit[0 ..< 7]
      inc pinned
  except CatchableError as e:
    dependencyError("Failed to pin dependencies: " & e.msg)

  if newLock != lock:
    writeFile(lockFile, newLock)
  echo "Pinned ", pinned, " dependencies (", unchanged, " unchanged, ", skipped, " skipped)"

const installHookPrelude = """
import std/tables
var
  packageName*, version*, author*, description*, license*, srcDir*, binDir*, backend*: string
  hasBin*: bool
  skipDirs*, skipFiles*, skipExt*, installDirs*, installFiles*, installExt*, bin*: seq[string] = @[]
  namedBin*: Table[string, string]
  requiresData*, foreignDeps*: seq[string] = @[]
proc requires*(deps: varargs[string]) =
  for dep in deps: requiresData.add dep
template feature*(names: varargs[string]; body: untyped) = discard
template before(name, body: untyped) =
  when astToStr(name) == "install": body
template after(name, body: untyped) =
  when astToStr(name) == "install": body
proc getPkgDir*(): string = getCurrentDir()
proc thisDir*(): string = getCurrentDir()
"""

proc runDependencyInstallHooks(dependency: LockedDependency) =
  var nimbleFiles: seq[string]
  for file in listFiles(dependency.path):
    if file.endsWith(".nimble"):
      nimbleFiles.add file
  if nimbleFiles.len == 0:
    return
  if nimbleFiles.len != 1:
    dependencyError("Expected at most one Nimble file in " & dependency.path)
  let nimbleFile = nimbleFiles[0].absolutePath
  var hasHook = false
  for line in readFile(nimbleFile).splitLines:
    let words = line.strip.splitWhitespace
    if words.len >= 2 and words[0] in ["before", "after"] and
        words[1] == "install:":
      hasHook = true
      break
  if not hasHook:
    return

  var script = ""
  for i in 0 ..< 100:
    let candidate = dependency.path / ("nev_install_hook_" & $i & ".nims")
    if not fileExists(candidate):
      script = candidate
      break
  if script.len == 0:
    dependencyError("Cannot create install hook script in " & dependency.path)
  let compiler = if nimCompiler.contains(DirSep) or nimCompiler.contains('/') or nimCompiler.contains('\\'):
      nimCompiler.absolutePath
    else: nimCompiler
  writeFile(script, installHookPrelude & "\ninclude " & nimbleFile.escape & "\n")
  try:
    echo "Run install hooks for ", dependency.name
    withDir dependency.path:
      exec compiler.quoteShell & " e --hints:off -d:atlas " & script.quoteShell
  finally:
    rmFile script

proc restoreDependencies() =
  var dependencies: seq[LockedDependency]
  var paths = initTable[string, string]()
  try:
    let lock = parseJson(readFile(lockFile))
    if lock.kind != JObject or not lock.hasKey("items") or lock["items"].kind != JObject:
      dependencyError("Lock file must contain an 'items' object: " & lockFile)
    for name, item in lock["items"].pairs:
      if item.kind != JObject:
        dependencyError("Invalid lock entry: " & name)
      for field in ["dir", "url", "commit"]:
        if not item.hasKey(field) or item[field].kind != JString or item[field].getStr.len == 0:
          dependencyError("Missing or invalid '" & field & "' in lock entry: " & name)
      let dir = item["dir"].getStr.replace('\\', '/')
      if not dir.startsWith("$deps/"):
        dependencyError("Expected a $deps/ directory for " & name & ": " & dir)
      let relative = dir[6..^1]
      for part in relative.split('/'):
        if part.len == 0 or part in [".", ".."] or part.contains(':'):
          dependencyError("Invalid dependency directory for " & name & ": " & dir)
      let path = (depsDir / relative).absolutePath
      let key = when defined(windows): path.toLowerAscii else: path
      if paths.hasKey(key):
        dependencyError("Duplicate dependency directory " & dir & " in entries " & paths[key] & " and " & name)
      paths[key] = name
      let commit = item["commit"].getStr.toLowerAscii
      if commit.len != 40 or commit.strip(chars = {'0'..'9', 'a'..'f'}).len != 0:
        dependencyError("Expected a full Git commit hash for " & name)
      let url = item["url"].getStr
      if url.startsWith("-"):
        dependencyError("Invalid repository URL for " & name)
      dependencies.add LockedDependency(name: name, path: path, url: url, commit: commit)
  except CatchableError as e:
    dependencyError("Failed to read " & lockFile & ": " & e.msg)

  var restored, skipped = 0
  var pending: seq[tuple[dependency: LockedDependency, marker: string]]
  for dependency in dependencies:
    let path = dependency.path
    var cloned = false
    if not dirExists(path):
      if fileExists(path):
        dependencyError("Dependency path is a file: " & path)
      mkDir path.parentDir
      echo "Clone ", dependency.name, " into ", path
      exec "git clone -- " & dependency.url.quoteShell & " " & path.quoteShell
      cloned = true
    if not dirExists(path / ".git") and not fileExists(path / ".git"):
      dependencyError("Dependency directory is not a Git checkout: " & path)
    let root = gitOutput(path, "rev-parse --show-toplevel").replace('/', DirSep).absolutePath
    let isRoot = when defined(windows): root.toLowerAscii == path.toLowerAscii
      else: root == path
    if not isRoot:
      dependencyError("Dependency directory is not the repository root: " & path)
    let markerPath = gitOutput(path, "rev-parse --git-path nev-install-pending")
    let marker = if markerPath.isAbsolute: markerPath else: path / markerPath
    let head = gitOutput(path, "rev-parse --verify HEAD")
    if head.toLowerAscii == dependency.commit and not cloned and not fileExists(marker):
      echo "Up to date: ", dependency.name
      inc skipped
      continue
    if head.toLowerAscii != dependency.commit:
      if gitOutput(path, "status --porcelain --untracked-files=all").len != 0:
        dependencyError("Refusing to change a dirty dependency checkout: " & path)
      writeFile(marker, dependency.commit)
      let (_, commitCode) = gorgeEx("git --no-pager -C " & path.quoteShell &
        " cat-file -e " & (dependency.commit & "^{commit}").quoteShell)
      if commitCode != 0:
        discard gitOutput(path, "fetch --no-tags -- " & dependency.url.quoteShell & " " & dependency.commit)
      echo "Check out ", dependency.name, " at ", dependency.commit
      discard gitOutput(path, "checkout --detach " & dependency.commit)
      if gitOutput(path, "rev-parse HEAD").toLowerAscii != dependency.commit:
        dependencyError("Commit verification failed for " & dependency.name)
    else:
      writeFile(marker, dependency.commit)
    pending.add (dependency, marker)

  for item in pending:
    runDependencyInstallHooks(item.dependency)
    rmFile item.marker
    inc restored
  echo "Dependencies: ", restored, " restored, ", skipped, " already up to date."

const staticLibDir = "nimcache" / "nuigi-static" / "libs"
const staticLibraries = when defined(windows):
    ["SDL3.lib", "freetype.lib"]
  else:
    ["libSDL3.a", "libfreetype.a"]

const nimWasmtimeBuildDebug {.booldefine.}: bool = false
const nimWasmtimeBuildMusl {.booldefine.}: bool = false
const nimWasmtimeOverride {.strdefine.}: string = ""
const nimWasmtimeFeatureProfiling {.booldefine.}: bool = true
const nimWasmtimeFeatureWat {.booldefine.}: bool = true
const nimWasmtimeFeatureCache {.booldefine.}: bool = true
const nimWasmtimeFeatureParallelCompilation {.booldefine.}: bool = true
const nimWasmtimeFeatureWasi {.booldefine.}: bool = true
const nimWasmtimeFeatureLogging {.booldefine.}: bool = true
const nimWasmtimeFeatureDisableLogging {.booldefine.}: bool = false
const nimWasmtimeFeatureCoredump {.booldefine.}: bool = true
const nimWasmtimeFeatureAddr2Line {.booldefine.}: bool = true
const nimWasmtimeFeatureDemangle {.booldefine.}: bool = true
const nimWasmtimeFeatureThreads {.booldefine.}: bool = true
const nimWasmtimeFeatureGC {.booldefine.}: bool = true
const nimWasmtimeFeatureAsync {.booldefine.}: bool = true
const nimWasmtimeFeatureCranelift {.booldefine.}: bool = true
const nimWasmtimeFeatureWinch {.booldefine.}: bool = true
const nimWasmtimeFeatureComponentModel {.booldefine.}: bool = false
const nimWasmtimeFeatureDebugBuiltins {.booldefine.}: bool = false
const nimWasmtimeFeaturePoolingAllocator {.booldefine.}: bool = false
const wasmtimeFeatures = [
  ("WASMTIME_FEATURE_PROFILING", "profiling", nimWasmtimeFeatureProfiling),
  ("WASMTIME_FEATURE_WAT", "wat", nimWasmtimeFeatureWat),
  ("WASMTIME_FEATURE_CACHE", "cache", nimWasmtimeFeatureCache),
  ("WASMTIME_FEATURE_PARALLEL_COMPILATION", "parallel-compilation", nimWasmtimeFeatureParallelCompilation),
  ("WASMTIME_FEATURE_WASI", "wasi", nimWasmtimeFeatureWasi),
  ("WASMTIME_FEATURE_LOGGING", "logging", nimWasmtimeFeatureLogging),
  ("WASMTIME_FEATURE_DISABLE_LOGGING", "disable-logging", nimWasmtimeFeatureDisableLogging),
  ("WASMTIME_FEATURE_COREDUMP", "coredump", nimWasmtimeFeatureCoredump),
  ("WASMTIME_FEATURE_ADDR2LINE", "addr2line", nimWasmtimeFeatureAddr2Line),
  ("WASMTIME_FEATURE_DEMANGLE", "demangle", nimWasmtimeFeatureDemangle),
  ("WASMTIME_FEATURE_THREADS", "threads", nimWasmtimeFeatureThreads),
  ("WASMTIME_FEATURE_GC", "gc", nimWasmtimeFeatureGC),
  ("WASMTIME_FEATURE_ASYNC", "async", nimWasmtimeFeatureAsync),
  ("WASMTIME_FEATURE_CRANELIFT", "cranelift", nimWasmtimeFeatureCranelift),
  ("WASMTIME_FEATURE_WINCH", "winch", nimWasmtimeFeatureWinch),
  ("WASMTIME_FEATURE_COMPONENT_MODEL", "component-model", nimWasmtimeFeatureComponentModel),
  ("WASMTIME_FEATURE_DEBUG_BUILTINS", "debug-builtins", nimWasmtimeFeatureDebugBuiltins),
  ("WASMTIME_FEATURE_POOLING_ALLOCATOR", "pooling-allocator", nimWasmtimeFeaturePoolingAllocator),
]

proc wasmtimeSourceDir(): string =
  if nimWasmtimeOverride.len > 0:
    nimWasmtimeOverride
  else:
    depsDir / "nimwasmtime" / "src" / "wasmtime"

proc buildWasmtime(musl = false) =
  let sourceDir = wasmtimeSourceDir()
  let confPath = sourceDir / "crates" / "c-api" / "include" / "wasmtime" / "conf.h.in"
  if not fileExists(confPath):
    dependencyError("Wasmtime source not found at " & sourceDir)

  withDir sourceDir:
    var features: seq[string]
    var conf = readFile(confPath)
    for (defineName, featureName, enabled) in wasmtimeFeatures:
      if enabled:
        features.add featureName
        conf = conf.replace("#cmakedefine " & defineName, "#define " & defineName)
      else:
        conf = conf.replace("#cmakedefine " & defineName, "/* #undef " & defineName & " */")
    features.add "gc-null"
    writeFile("crates/c-api/include/wasmtime/conf.h", conf)

    var cargoArgs = @["cargo", "build", "-p", "wasmtime-c-api", "--no-default-features"]
    if not nimWasmtimeBuildDebug:
      cargoArgs.add "--release"
    if musl:
      cargoArgs.add "--target=x86_64-unknown-linux-musl"
    cargoArgs.add "--features"
    cargoArgs.add features.join(",")
    echo "Build Wasmtime: ", cargoArgs.join(" ")
    exec cargoArgs.join(" ")

proc copyWasmtimeDll() =
  when defined(windows):
    let buildType = if nimWasmtimeBuildDebug: "debug" else: "release"
    let dll = wasmtimeSourceDir() / "target" / buildType / "wasmtime.dll"
    mkDir "bin"
    cpFile2 dll, "bin"
  else:
    echo "Wasmtime DLL is only required on Windows."

proc buildAndCopyWasmtime(musl = false) =
  buildWasmtime(musl)
  copyWasmtimeDll()

proc wasmtimeCompilerArgs(musl = false): string =
  var args = @[
    "-u:nimWasmtimeBuild",
    "-d:nimWasmtimeBuildDebug=" & $nimWasmtimeBuildDebug,
    "-d:nimWasmtimeBuildMusl=" & $musl,
  ]
  for (defineName, _, enabled) in wasmtimeFeatures:
    let nimDefine = defineName.replace("WASMTIME_FEATURE_", "nimWasmtimeFeature")
    args.add "-d:" & nimDefine & "=" & $enabled
  if nimWasmtimeOverride.len > 0:
    args.add ("-d:nimWasmtimeOverride=" & nimWasmtimeOverride).quoteShell
  args.join(" ")

proc compileIconResource(): string =
  when defined(windows):
    mkDir "bin"
    exec "llvm-rc /nologo /fo bin\\nev.res res\\icon.rc"
    result = " -d:noRes --passL:bin/nev.res"

proc requireNuigi() =
  if not fileExists(nuigiDir / "build.nim"):
    echo "[ERROR] Nuigi checkout not found at ", nuigiDir,
      ". Set --nuigi-dir:<path> or NUIGI_DIR."
    quit 1

proc copyStaticLibrary(buildDir, sourceName, targetName: string) =
  for path in walkDirRec(buildDir):
    if path.extractFilename.toLowerAscii == sourceName.toLowerAscii:
      mkDir staticLibDir
      cpFile path, staticLibDir / targetName
      return
  echo "[ERROR] Static library ", sourceName, " not found in ", buildDir
  quit 1

proc buildNuigiStaticDependencies() =
  requireNuigi()
  let buildSource = readFile(nuigiDir / "build.nim")
  if not buildSource.contains("\"sdl3-static\"") or
      not buildSource.contains("\"freetype-static\""):
    echo "[ERROR] This Nuigi checkout does not support static dependency builds.",
      " Update it or select a newer checkout with --nuigi-dir:<path>."
    quit 1
  when defined(linux):
    let sdlSource = nuigiDir / "vendor" / "SDL"
    if not dirExists(sdlSource):
      mkDir(nuigiDir / "vendor")
      withDir nuigiDir / "vendor":
        exec "git clone https://github.com/libsdl-org/SDL"
    exec "cmake -S " & sdlSource.quoteShell & " -B " &
      (nuigiDir / "build" / "sdl3_static").quoteShell &
      " -DCMAKE_BUILD_TYPE=Release -DSDL_SHARED=OFF -DSDL_STATIC=ON" &
      " -DCMAKE_POSITION_INDEPENDENT_CODE=ON" &
      " -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF" &
      " -DSDL_X11_XSCRNSAVER=OFF -DSDL_X11_XTEST=OFF"
  withDir nuigiDir:
    exec nimCompiler.quoteShell & " c -o:bin/nev-nuigi-build build.nim"
    let builder = ("bin" / "nev-nuigi-build" &
      (when defined(windows): ".exe" else: "")).absolutePath.quoteShell
    exec builder & " sdl3-static"
    exec builder & " freetype-static"
  when defined(windows):
    copyStaticLibrary(nuigiDir / "build" / "sdl3_static", "SDL3-static.lib", staticLibraries[0])
    copyStaticLibrary(nuigiDir / "build" / "freetype_static", "freetype.lib", staticLibraries[1])
  else:
    copyStaticLibrary(nuigiDir / "build" / "sdl3_static", staticLibraries[0], staticLibraries[0])
    copyStaticLibrary(nuigiDir / "build" / "freetype_static", staticLibraries[1], staticLibraries[1])

proc buildNev(output = "", extraArgs = "", cacheDir = "nimcache/nev-static") =
  requireNuigi()
  echo &"Build nev..."
  var linkArgs = ""
  for library in staticLibraries:
    let path = (staticLibDir / library).absolutePath
    if not fileExists(path):
      echo "[ERROR] Missing ", path, ". Run nuigi-deps-static first."
      quit 1
    linkArgs.add " " & ("--passL:" & path.quoteShell).quoteShell
  when defined(windows):
    for library in ["kernel32", "user32", "gdi32", "winmm", "imm32",
        "ole32", "oleaut32", "version", "uuid", "advapi32", "setupapi",
        "shell32", "hid", "mincore", "dinput8"]:
      linkArgs.add " --passL:-l" & library
  elif defined(linux):
    linkArgs.add " --passL:-lm --passL:-ldl --passL:-lpthread"
  # Override only these dynlibs so absolute archives win over local library paths.
  let staticArgs = "-d:sdlPlatform -d:nuiNoHarfbuzz -u:sdl3 -u:freetypeStatic --dynlibOverride:SDL3 --dynlibOverride:freetype"
  let pathArgs = " " & ("--path:" & (nuigiDir / "src")).quoteShell &
    " " & ("--path:" & (nuigiDir / "vendor" / "nimfreetype")).quoteShell
  mkDir "bin"
  let outputPath = "bin" / (if output.len > 0: output
    else: (when defined(windows): "nev.exe" else: "nev"))
  exec nimCompiler.quoteShell & " c -o:" & outputPath & " --opt:speed --cc:clang --passC:-Wno-incompatible-function-pointer-types -d:enableSystemClipboard=true -d:exposeScriptingApi --debuginfo:on -g --lineDir:off --passC:-g --passC:-std=gnu11 --nimcache:" & cacheDir & " " &
    wasmtimeCompilerArgs() & " " & staticArgs & pathArgs & linkArgs & compileIconResource() & " " & extraArgs & " src/desktop_main.nim"
  let buildType = if extraArgs.contains("-d:useDynlib"): "dynamic" else: "static"
  recordSuccessfulBuild(buildType, outputPath)
  echo &"Build nev done"

proc wasmCompilerArgs(): string =
  let emcc = when defined(windows): "emcc.bat" else: "emcc"
  let pathArgs = " " & ("--path:" & (nuigiDir / "src")).quoteShell &
    " " & ("--path:" & (nuigiDir / "vendor" / "nimfreetype")).quoteShell
  result = nimCompiler.quoteShell & " c --os:linux --cpu:wasm32 --cc:clang" &
    " --clang.exe:" & emcc & " --clang.linkerexe:" & emcc &
    " --clang.cpp.exe:" & emcc & " --clang.cpp.linkerexe:" & emcc &
    " --mm:arc --exceptions:goto --threads:on --passC:-pthread -d:noSignalHandler -d:wasm -d:emscripten -u:sysFatalInt3" &
    " -d:enableTerminal=false -d:sdlPlatform -d:freetypeStatic -d:sdl3" & pathArgs

const wasmSdlDir = "nimcache" / "nuigi-wasm-pthreads"
const libgit2Version = "v1.9.7"
const wasmGitDir = "nimcache" / ("libgit2-wasm-" & libgit2Version)
const coiServiceWorkerCommit = "7b1d2a092d0d2dd2b7270b6f12f13605de26f214"
const browserSeedSourceDir = "assets" / "browser_seed"

proc downloadCoiServiceWorker() =
  mkDir "build"
  let baseUrl = "https://raw.githubusercontent.com/gzuidhof/coi-serviceworker/" &
    coiServiceWorkerCommit & "/"
  for (source, destination) in [
      ("coi-serviceworker.js", "coi-serviceworker.js"),
      ("LICENSE", "coi-serviceworker.LICENSE")]:
    let outputPath = "build" / destination
    let temporaryPath = outputPath & ".download"
    try:
      exec "curl --fail --location --retry 3 --output " & temporaryPath.quoteShell &
        " " & (baseUrl & source).quoteShell
      mvFile temporaryPath, outputPath
    finally:
      if fileExists(temporaryPath):
        rmFile temporaryPath
  echo "Downloaded coi-serviceworker at ", coiServiceWorkerCommit

proc copyNimonyWeb() =
  # The Nimony worker and its toolchain (built by tools/nimony_wasm.py) live outside the Emscripten module.
  mkDir "build" / "nimony"
  for file in listFiles("assets" / "nimony"):
    if not file.endsWith("check.html"):
      cpFile file, "build" / "nimony" / file.extractFilename
  if dirExists "nimony-wasm":
    for file in listFiles("nimony-wasm"):
      cpFile file, "build" / "nimony" / file.extractFilename
  else:
    echo "[WARN] nimony-wasm not found, run tools/nimony_wasm.py to include the Nimony toolchain"

proc buildWasmSdl() =
  requireNuigi()
  let sourceDir = nuigiDir / "vendor" / "SDL"
  if not fileExists(sourceDir / "CMakeLists.txt"):
    echo "[ERROR] SDL source not found at ", sourceDir, ". Initialize Nuigi's SDL dependency first."
    quit 1
  let emcmake = when defined(windows): "emcmake.bat" else: "emcmake"
  exec emcmake & " cmake -S " & sourceDir.quoteShell & " -B " & wasmSdlDir.quoteShell &
    " -G Ninja -DCMAKE_BUILD_TYPE=Release -DSDL_SHARED=OFF -DSDL_STATIC=ON" &
    " -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DSDL_WERROR=OFF -DSDL_PTHREADS=ON" &
    " -DCMAKE_C_FLAGS=-pthread -DCMAKE_CXX_FLAGS=-pthread -DCMAKE_EXE_LINKER_FLAGS=-pthread"
  exec "cmake --build " & wasmSdlDir.quoteShell & " --parallel 4"

proc buildWasmGit() =
  let sourceDir = depsDir / "libgit2"
  if not dirExists(sourceDir):
    mkDir depsDir
    exec "git clone --depth 1 --branch " & libgit2Version &
      " https://github.com/libgit2/libgit2 " & sourceDir.quoteShell
  let emcmake = when defined(windows): "emcmake.bat" else: "emcmake"
  exec emcmake & " cmake -S " & sourceDir.quoteShell & " -B " & wasmGitDir.quoteShell &
    " -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF" &
    " -DBUILD_TESTS=OFF -DBUILD_CLI=OFF -DBUILD_EXAMPLES=OFF" &
    " -DUSE_HTTPS=OFF -DUSE_SSH=OFF -DUSE_GSSAPI=OFF -DUSE_NTLMCLIENT=OFF" &
    " -DUSE_BUNDLED_ZLIB=ON -DREGEX_BACKEND=builtin -DUSE_THREADS=ON" &
    " -DCMAKE_C_FLAGS=-pthread -DCMAKE_EXE_LINKER_FLAGS=-pthread"
  exec "cmake --build " & wasmGitDir.quoteShell & " --parallel 4"
  if not fileExists(wasmGitDir / "libgit2.a"):
    echo "[ERROR] libgit2 WASM archive not found at ", wasmGitDir / "libgit2.a"
    quit 1

proc prepareWasmRepository(): string =
  result = "build" / "browser-seed"
  if dirExists(result):
    rmDir result
  cpDir browserSeedSourceDir, result
  exec "git init --initial-branch=main --template= " & result.quoteShell
  let git = "git -C " & result.quoteShell &
    " -c user.name=\"Nev Example\" -c user.email=example@nev.invalid" &
    " -c commit.gpgsign=false -c core.hooksPath= -c core.autocrlf=false"
  exec git & " add --all --force"
  exec git & " commit -m \"Initial example repository\""

proc browserSeedHash(): string =
  var files: seq[string]
  for path in walkDirRec(browserSeedSourceDir):
    files.add path
  files.sort()
  var contents = ""
  for path in files:
    contents.add path & "\0" & readFile(path) & "\0"
  $hash(contents)

proc wasmRepositoryEmbedArgs(): string =
  mkDir "build"
  let seedDir = prepareWasmRepository()
  when defined(windows):
    # Emscripten's file packager skips directories with the Windows hidden attribute.
    exec "attrib -H " & (seedDir / ".git").quoteShell
  " --embed-file " & (seedDir.replace('\\', '/') & "@/nev-browser-seed").quoteShell

proc wasmDirectoryEmbedArgs(): string =
  for (source, destination) in wasmEmbeds:
    if not dirExists(source):
      echo "[ERROR] WASM embed directory not found: ", source
      quit 1
    result.add " --embed-file " & (source.replace('\\', '/').replace("@", "@@") &
      "@" & destination.replace("@", "@@")).quoteShell

proc testWasmGit() =
  buildWasmGit()
  let embedArgs = wasmRepositoryEmbedArgs()
  let emcc = when defined(windows): "emcc.bat" else: "emcc"
  let output = wasmGitDir / "test-libgit2.js"
  exec emcc & " " & ("tools" / "test_libgit2_wasm.c").quoteShell &
    " " & ("-I" & (depsDir / "libgit2" / "include")).quoteShell &
    " " & (wasmGitDir / "libgit2.a").quoteShell &
    " -pthread -sENVIRONMENT=node -sEXIT_RUNTIME=1 -sSTACK_SIZE=1048576" & embedArgs &
    " -o " & output.quoteShell
  exec "node " & output.quoteShell

proc buildNevWasm(release = false) =
  requireNuigi()
  let directoryEmbedArgs = wasmDirectoryEmbedArgs()
  mkDir "build"
  if not fileExists(wasmSdlDir / "libSDL3.a"):
    echo "[ERROR] Threaded SDL3 WASM archive not found. Run nuigi-deps-wasm first."
    quit 1
  buildWasmGit()
  let embedArgs = wasmRepositoryEmbedArgs()
  let gitArgs = " " & ("--passC:-I" & (depsDir / "libgit2" / "include").absolutePath).quoteShell &
    " " & ("--passL:" & (wasmGitDir / "libgit2.a").absolutePath).quoteShell
  # Nim does not track embedded files, so the hash forces a relink when the seed changes.
  let compileArgs = (if release: " --opt:size --debuginfo:off --passC:-g0" else: "") & gitArgs &
    " -d:browserSeedHash=" & browserSeedHash()
  let linkMode = if release: "-Oz -g0" else: "-g -gsource-map"
  let cacheDir = if release: "nimcache/nev-wasm-release" else: "nimcache/nev-wasm"
  let linkArgs = " " & ("--passL:-L" & wasmSdlDir.absolutePath).quoteShell & " --passL:-lSDL3" &
    " " & ("--passL:-pthread -sPTHREAD_POOL_SIZE=4 -sSTANDALONE_WASM=0 -sERROR_ON_UNDEFINED_SYMBOLS=0 -sSTACK_SIZE=1048576 " &
      linkMode & " -lidbfs.js --pre-js assets/browser_persistence.js" &
      embedArgs & directoryEmbedArgs &
      " -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=134217728 -sMAXIMUM_MEMORY=4294967296 -obuild/nev.js").quoteShell
  exec wasmCompilerArgs() & compileArgs & " -o:build/nev.js --nimcache:" & cacheDir &
    linkArgs & " src/browser_main.nim"
  cpFile "assets/nev.html", "build/index.html"
  copyNimonyWeb()
  if release and fileExists("build/nev.wasm.map"):
    rmFile "build/nev.wasm.map"

proc buildWasmFiles(files: openArray[string]) =
  requireNuigi()
  if files.len == 0:
    echo "[ERROR] No Nim files found to compile."
    exitCode = 1
    return

  var failed: seq[string]
  for file in files:
    let displayName = relativePath(file, repoRoot)
    let cacheDir = repoRoot / "nimcache" / "nev-wasm-files" / $hash(file)
    let command = wasmCompilerArgs() & " --noLinking:on --noMain:on " &
      ("--nimcache:" & cacheDir).quoteShell & " " & file.quoteShell
    echo "\n=== Compiling ", displayName, " ==="
    let (output, code) = runFromRepo(command)
    if output.len > 0:
      echo output
    if code == 0:
      echo "[PASS] ", displayName
    else:
      echo "[FAIL] ", displayName, " (exit code ", code, ")"
      failed.add displayName

  echo "\nWASM files: ", files.len - failed.len, " passed, ", failed.len, " failed."
  if failed.len > 0:
    echo "Failed files:"
    for file in failed:
      echo "  ", file
    exitCode = 1

proc wasmSourceFiles(): seq[string] =
  for directory in ["src", "modules"]:
    for path in walkDirRec(repoRoot / directory):
      if path.splitFile.ext == ".nim":
        result.add path
  result.sort()

proc buildModules(force: bool) =
  warnIfStaticBuild()
  let forceArg = if force: " -f" else: ""
  if nimCompilerOverridden:
    exec nimCompiler.quoteShell & " c -o:bin/nev-build-helper --nimcache:nimcache/nev-build-helper build.nim"
    exec "./bin/nev-build-helper" & forceArg & " " & ("--nim:" & nimCompiler).quoteShell
  else:
    exec "./bin/build.exe" & forceArg

var optParser = initOptParser("")
for kind, key, val in optParser.getopt():
  case kind
  of cmdArgument:
    cmds.add key

  of cmdLongOption, cmdShortOption:
    case key
    of "cache":
      isCINimbleCached = val
    of "nim":
      if val.len == 0:
        echo "[ERROR] --nim requires a compiler executable."
        quit 1
      nimCompiler = if val.contains('/') or val.contains('\\'): val.absolutePath else: val
      nimCompilerOverridden = true
    of "wasm-embed":
      var source = ""
      var destination = ""
      var separator = false
      var i = 0
      while i < val.len:
        if val[i] == '@' and i + 1 < val.len and val[i + 1] == '@':
          if separator: destination.add '@' else: source.add '@'
          inc i, 2
        elif val[i] == '@' and not separator:
          separator = true
          inc i
        elif val[i] == '@':
          echo "[ERROR] Escape '@' in --wasm-embed paths as '@@'."
          quit 1
        else:
          if separator: destination.add val[i] else: source.add val[i]
          inc i
      if not separator or source.len == 0 or destination.len == 0:
        echo "[ERROR] --wasm-embed requires SOURCE@/DESTINATION."
        quit 1
      if not destination.startsWith("/") or '\\' in destination or
          ".." in destination.split('/'):
        echo "[ERROR] --wasm-embed destination must be an absolute browser path without '..': ", destination
        quit 1
      wasmEmbeds.add (source.absolutePath, destination)
    of "nuigi-dir":
      if val.len == 0:
        echo "[ERROR] --nuigi-dir requires a checkout path."
        quit 1
      nuigiDir = val.absolutePath
      nuigiPinDir = nuigiDir
    of "memory-profiler-dir":
      if val.len == 0:
        echo "[ERROR] --memory-profiler-dir requires a checkout path."
        quit 1
      memoryProfilerDir = val.absolutePath
    of "deps-dir", "lock-file":
      if val.len == 0:
        dependencyError("--" & key & " requires a path.")
      if key == "deps-dir":
        depsDir = val.absolutePath
      else:
        lockFile = val.absolutePath
    of "help", "h":
      echo """Nev build commands (run from the repository root):
  nuigi-deps-static  Build and stage Nuigi's static SDL3 and FreeType archives.
  nuigi-deps-wasm    Build Nuigi's SDL3 for WASM with pthread support.
  libgit2-wasm       Clone libgit2 if absent and build a local-only WASM static library.
  test-libgit2-wasm  Build libgit2 and test reading the embedded example repository.
  update-nuigi       Pin Nuigi to the local checkout's HEAD in atlas.lock.
  build              Build static Nuigi dependencies and the static Nev executable.
  build-static      Build nev-static using those archives, without HarfBuzz/FriBidi.
  build-static-incremental  Build static Nev with Nim's experimental incremental compiler.
  build-dynamic     Like build-static, but load modules as DLLs from native_plugins.
  build-wasm        Attempt an experimental Emscripten build (requires SDL3 WASM).
  build-wasm-release  Build size-optimized WASM without debug information or source maps.
  download-coi-serviceworker  Download the pinned, unminified isolation worker and license.
  build-wasm-file FILE  Compile one Nim file to WASM objects without linking.
  build-wasm-all    Compile all Nim files under src and modules to WASM objects.
  modules           Rebuild changed modules (DLLs) and regenerate module imports.
  modules-f         Force a rebuild of all modules.
  test NAME         Compile and run one unit test (name or path under tests/unit).
  test-all          Compile and run every unit test under tests/unit.
  test-list         List unit tests under tests/unit.
  test-clean        Remove binaries, logs, and Nim cache created by test commands.
  stacktracer       Build the Rust stack tracer for allocation profiling.
  build-perf        Build nev-perf with .perfprof performance recording enabled.
  build-memory-profiler  Build Nev recording allocations to a .memprof file for the Memory Profiler app.
  wasmtime          Build Wasmtime and copy its DLL into bin (Windows).
  deps              Clone/check out dependencies at the commits in atlas.lock.
  pin               Pin atlas.lock to the commits currently checked out in deps.
  --deps-dir:PATH    Dependency destination (default: deps).
  --lock-file:PATH   Dependency lock file (default: atlas.lock).
  --nim:PATH         Nim compiler executable (default: nim on PATH).
  --wasm-embed:SOURCE@/DESTINATION  Embed a directory; repeatable, escape '@' as '@@'.
  --nuigi-dir:PATH   Nuigi checkout (update-nuigi defaults to C:\dev\nuigi;
                     other commands default to NUIGI_DIR or deps/nuigi).
  --memory-profiler-dir:PATH  Memory Profiler checkout (default: MEMORY_PROFILER_DIR
                     or C:\dev\memory-profiler).
The build-wasm target is experimental and expects an activated Emscripten SDK."""
      quit 0

  of cmdEnd: assert(false) # cannot happen

echo &"Run commands {cmds}"
var i = 0
while i < cmds.len:
  defer:
    inc i
  case cmds[i]
  of "test":
    if i + 1 >= cmds.len:
      echo "[ERROR] Usage: test NAME"
      exitCode = 1
    else:
      let testFile = resolveUnitTest(cmds[i + 1])
      inc i
      runUnitTests([testFile])

  of "test-all":
    runUnitTests(unitTestFiles())

  of "test-list":
    for testFile in unitTestFiles():
      echo relativePath(testFile, unitTestRoot.absolutePath)

  of "test-clean":
    clearUnitTestOutputs()

  of "wasmtime":
    buildAndCopyWasmtime(nimWasmtimeBuildMusl)

  of "deps":
    restoreDependencies()

  of "pin":
    pinDependencies()

  of "update-nuigi":
    updateNuigiPin()

  of "ci-release":
    when defined(windows):
      cmds.add @["release-win", "package-win"]
    else:
      cmds.add @["release-linux", "package-linux"]
  of "ci-debug":
    when defined(windows):
      cmds.add @["debug-win", "package-win"]
    else:
      cmds.add @["debug-linux", "package-linux"]

  of "release-win":
    echo &"Build release for windows..."
    buildAndCopyWasmtime()
    buildNuigiStaticDependencies()
    let ciArgs = " -D:forceLogToFile -D:isCI " &
      ("-D:isCINimbleCached=" & isCINimbleCached).quoteShell
    buildNev("nev.exe", "-D:enableGui=false -D:enableTerminal=true --app:console" & ciArgs)
    buildNev("nevg.exe", "-D:enableGui=true -D:enableTerminal=false --app:gui" & ciArgs)

  of "build":
    restoreDependencies()
    buildAndCopyWasmtime()
    buildNuigiStaticDependencies()
    buildNev()

  of "nuigi-deps-static":
    buildNuigiStaticDependencies()

  of "nuigi-deps-wasm":
    buildWasmSdl()

  of "libgit2-wasm":
    buildWasmGit()

  of "test-libgit2-wasm":
    testWasmGit()

  of "modules":
    buildModules(false)

  of "modules-f":
    buildModules(true)

  of "build-dynamic":
    buildNev(extraArgs="-d:useDynlib", cacheDir="nimcache/nev-dynamic")

  of "build-static":
    buildNev()

  of "build-wasm":
    buildNevWasm()

  of "build-wasm-release":
    buildNevWasm(release = true)

  of "download-coi-serviceworker":
    downloadCoiServiceWorker()

  of "build-wasm-file":
    if i + 1 >= cmds.len:
      echo "[ERROR] Usage: build-wasm-file FILE"
      exitCode = 1
    else:
      inc i
      let file = cmds[i].absolutePath
      if not fileExists(file) or file.splitFile.ext.toLowerAscii != ".nim":
        echo "[ERROR] Nim source file not found: ", cmds[i]
        exitCode = 1
      else:
        buildWasmFiles([file])

  of "build-wasm-all":
    buildWasmFiles(wasmSourceFiles())

  of "build-static-incremental":
    buildNev(extraArgs="--incremental:on", cacheDir="nimcache/nev-static-incremental")

  of "build-perf":
    let output = when defined(windows): "nev-perf.exe" else: "nev-perf"
    buildNev(output, "-d:perfProfiler -d:nuigiPerfProfiler", "nimcache/nev-perf")

  of "stacktracer":
    withDir "stacktracer":
      exec "cargo build --release"
    when defined(windows):
      mkDir "bin"
      cpFile2 "stacktracer" / "target" / "release" / "stacktracer.dll", "bin"

  of "build-memory-profiler":
    let output = when defined(windows): "nev-memory-profiler.exe" else: "nev-memory-profiler"
    let stacktracer = "stacktracer" / "target" / "release" /
      (when defined(windows): "stacktracer.dll.lib" else: "libstacktracer.a")
    if not fileExists(stacktracer):
      echo "[ERROR] Missing ", stacktracer,
        ". Run `nim .\\tools\\nev_build.nims stacktracer` first."
      quit 1
    when defined(windows):
      if not fileExists("bin" / "stacktracer.dll"):
        echo "[ERROR] Missing bin\\stacktracer.dll. Run " &
          "`nim .\\tools\\nev_build.nims stacktracer` first."
        quit 1
    if not fileExists(memoryProfilerDir / "lib" / "debug_allocator.nim"):
      echo "[ERROR] Memory profiler checkout not found at ", memoryProfilerDir,
        ". Set --memory-profiler-dir:<path> or MEMORY_PROFILER_DIR."
      quit 1
    let stacktracerArg = ("--passL:" & stacktracer.absolutePath.quoteShell).quoteShell
    let profilerArgs = " " & ("--path:" & (memoryProfilerDir / "lib")).quoteShell &
      " " & ("--path:" & (memoryProfilerDir / "src")).quoteShell &
      " " & ("-d:memoryProfilerSessionsDir=" & (memoryProfilerDir / "sessions")).quoteShell
    buildNev(output, "-d:memoryProfiler --debugger:native " & stacktracerArg & profilerArgs,
      "nimcache/nev-memory-profiler")

  of "debug-win":
    echo &"Build debug for windows..."
    # exec """nim c --out:nev.exe -D:enableGui=true -D:enableTerminal=true -d:exposeScriptingApi -D:isCI -D:isCINimbleCached={isCINimbleCached} --cc:clang --passC:-Wno-incompatible-function-pointer-types "--passL:-ladvapi32.lib -luser32.lib" --passC:-std=gnu11 src/desktop_main.nim"""
    buildAndCopyWasmtime()
    buildNuigiStaticDependencies()
    buildNev()

  of "package-win":
    echo &"Package for windows..."
    mkDir releaseWindows
    copySharedFilesTo releaseWindows
    cpFile2 "bin" / "nev.exe", releaseWindows, optional=true
    cpFile2 "bin" / "nevg.exe", releaseWindows, optional=true
    cpFile2 "bin" / "nevt.exe", releaseWindows, optional=true
    cpFile2 "bin" / "wasmtime.dll", releaseWindows, optional=true

    if fileExists(&"{releaseWindows}.zip"):
      echo &"Remove existing {releaseWindows}.zip"
      rmFile(&"{releaseWindows}.zip")

    echo &"Create {releaseWindows}.zip"
    exec(&"powershell -Command Compress-Archive -Force -Path {releaseWindows} -DestinationPath {releaseWindows}.zip")

  of "release-linux":
    buildWasmtime()
    buildNuigiStaticDependencies()
    echo &"Build release for Linux..."
    let ciArgs = " -D:forceLogToFile -D:isCI " &
      ("-D:isCINimbleCached=" & isCINimbleCached).quoteShell
    buildNev("nev", "-D:enableGui=false -D:enableTerminal=true --app:console" & ciArgs)
    buildNev("nevg", "-D:enableGui=true -D:enableTerminal=false --app:gui" & ciArgs)
    buildWasmtime(musl=true)
    buildNev("nev-musl", "-D:enableGui=false -D:enableTerminal=true --app:console -d:musl" & ciArgs)

  of "debug-linux":
    echo &"Build debug for linux..."
    # exec &"""nim c --out:nev --cc:clang --passC:-Wno-incompatible-function-pointer-types -D:enableGui=true -D:enableTerminal=true --passC:-std=gnu11 -d:exposeScriptingApi -D:isCI -D:isCINimbleCached={isCINimbleCached} src/desktop_main.nim"""
    buildWasmtime()
    buildNuigiStaticDependencies()
    buildNev()

  of "package-linux":
    echo &"Package for linux..."
    mkDir releaseLinux
    copySharedFilesTo releaseLinux
    if fileExists "bin" / "nev":
      cpFile2 "bin" / "nev", releaseLinux
      if fileExists "bin" / "nevg":
        cpFile2 "bin" / "nevg", releaseLinux

      echo &"Create {releaseLinux}.tar"
      exec(&"tar -jcvf {releaseLinux}.tar {releaseLinux}")

    if fileExists "bin" / "nev-musl":
      mkDir releaseLinuxMusl
      copySharedFilesTo releaseLinuxMusl
      if fileExists "bin" / "nev":
        cpFile2 "bin" / "nev-musl", releaseLinuxMusl
        mvFile(releaseLinuxMusl / "nev-musl", releaseLinuxMusl / "nev")

      echo &"Create {releaseLinuxMusl}.tar"
      exec(&"tar -jcvf {releaseLinuxMusl}.tar {releaseLinuxMusl}")

  else:
    echo &"Unknown command '{cmds[i]}'"
    quit 1

quit exitCode
