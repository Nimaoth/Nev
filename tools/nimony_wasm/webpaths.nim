## Included by Nimony's semos in the browser compiler.
## The worker mounts a project at /src, one search root per installed package
## at /packages/<name>, and the compiler's own library at /nimony/lib.
import std/json
from std/strutils import endsWith, join

# The worker assigns one ID to each mounted source for the whole run.
var webIds: JsonNode

proc webModuleSuffix(f: string): string =
  let path = normalizedPath(absolutePath(f))
  if webIds.isNil:
    if not os.fileExists("modules.json") and path == os.getCurrentDir() / "main.nim":
      return "mai3r4ykk" # legacy single-file worker
    webIds = json.parseFile("modules.json")
  result = webIds{path}.getStr()
  if result.len == 0: quit "Error: unknown source path: " & path

proc webError(info: NifLineInfo; message: string) {.noreturn.} =
  quit infoToStr(info) & " Error: " & message

# The project root is / under WASI, which already ends in a slash.
proc slashed(root: string): string =
  if root.endsWith("/"): root else: root & "/"

proc resolveFile*(paths: openArray[string]; origin, toResolve: string;
                  info: NifLineInfo = NoLineInfo): string =
  result = ""
  let file = toResolve.addFileExt(".nim")
  if not file.endsWith(".nim") or '\0' in file: return ""
  let project = os.getCurrentDir()
  let packages = project.parentDir / "packages" & "/"
  let lib = stdlibDir()
  let source = normalizedPath(absolutePath(origin))

  proc existing(root, path: string): string =
    let candidate = normalizedPath(path)
    if candidate.startsWith(slashed(root)) and os.fileExists(candidate):
      return candidate
    return ""

  # Re-exports may already contain absolute paths.
  if file.isAbsolute:
    for root in paths:
      result = existing(root, file)
      if result.len > 0: return
    return ""
  if file.startsWith("std/"):
    return existing(lib / "std", lib / file)

  let explicitPkg = file.startsWith("pkg/")
  if not explicitPkg:
    for root in paths:
      if source.startsWith(slashed(root)):
        result = existing(root, source.parentDir / file)
        if result.len > 0: return
        break
    if file.startsWith("./") or file.startsWith("../"): return ""
    result = existing(project, project / file)
    if result.len > 0: return

  let name = if explicitPkg: file.substr(4) else: file
  var matches: seq[string] = @[]
  for root in paths:
    if root.startsWith(packages):
      let candidate = existing(root, root / name)
      if candidate.len > 0 and candidate notin matches:
        matches.add candidate
  if matches.len > 1:
    matches.sort()
    webError(info, "ambiguous import '" & toResolve & "': " & matches.join(", "))
  if matches.len == 1: result = matches[0]

proc resolveImport*(paths: openArray[string]; origin: string; toResolve: string): string =
  resolveFile(paths, origin, toResolve)

proc resolveInclude*(paths: openArray[string]; origin, toResolve: string; info: NifLineInfo): string =
  result = resolveFile(paths, origin, toResolve, info)
  if isToolchainFile(result):
    webError(info, "cannot include a precompiled standard module: " & toResolve)

proc webPluginError*(path: string; info: NifLineInfo) {.noreturn.} =
  webError(info, "compiler plugins are unsupported in the browser: " & path.addFileExt(".nim"))

proc webInput(path, id: string; isInclude: bool; info: NifLineInfo = NoLineInfo): string =
  result = id & ".p.nif"
  let required = if isInclude: result else: id & ".s.nif"
  if not os.fileExists(required):
    # The worker satisfies one active import or include, then retries nimsem.
    var request = %*{"path": path, "include": isInclude}
    if info.isValid: request["location"] = %infoToStr(info)
    writeFile("request.json", $request)
    quit 75

proc webImport*(path, id: string; file: auto; info: NifLineInfo) =
  if file.plugin.len > 0: webPluginError(file.plugin, info)
  if file.isCyclic:
    webError(info, "cyclic import groups are unsupported in the browser: " & shortenDir(path))
  if not isToolchainFile(path): discard webInput(path, id, false, info)
