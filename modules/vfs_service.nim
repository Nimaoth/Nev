#use lisp vfs_https log
import service, vfs

export vfs

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe.}
{.push raises: [].}

type
  VFSService* = ref object of DynamicService
    vfs*: VFS

func serviceName*(_: typedesc[VFSService]): string = "VFSService"

when implModule:
  import std/[tables, options, json]
  import results
  import misc/[custom_async, custom_logger, myjsonutils, util, custom_regex]
  import command_service, vfs_config, app_options
  import vfs_local
  when defined(emscripten):
    import vfs_embedded
    import vfs_https
    from log import logSetFileSink

    var logsVfs: VFS

  logCategory "vfs-service"

  proc localizePath*(self: VFSService, path: string): string

  proc getStateDir*(): string {.tags: [ReadEnvEffect, ReadIOEffect].} =
    when defined(windows):
      result = getEnv("APPDATA")
    elif defined(macosx):
      result = getDataDir()
    else:
      result = getEnv("XDG_STATE_HOME", getEnv("HOME") / ".local" / "state")
    result.normalizePathEnd(trailingSep = true)

  proc newVFSService(): VFSService =
    log lvlInfo, &"VFSService.init"
    let self = VFSService()

    let localVfs2 = newVFSLocal()

    self.vfs = newVFS()
    self.vfs.mount("", newVFS())
    self.vfs.mount("local://", localVfs2)
    self.vfs.mount("", newVFSLink(localVfs2, ""))
    when defined(emscripten):
      self.vfs.mount("app://", newVFSEmbedded())
      self.vfs.mount("https://", newVFSHttps())
      self.vfs.mount("http://", newVFSHttp())
    else:
      self.vfs.mount("app://", newVFSLink(localVfs2, getAppRootDir().normalizeNativePath))
    self.vfs.mount("data://", newVFSLink(localVfs2, getDataDir().normalizeNativePath // "Nev"))
    when defined(emscripten):
      logsVfs = newVFSInMemory()
      self.vfs.mount("logs://", logsVfs)
      logSetFileSink(proc(channelName: string, line: string) {.nimcall, gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          logsVfs.vfsInMemoryAppend(channelName & ".log", line)
      )
    else:
      self.vfs.mount("logs://", newVFSLink(localVfs2, getDataDir().normalizeNativePath // "Nev/logs"))
    self.vfs.mount("config://", newVFSLink(localVfs2, getConfigDir().normalizeNativePath // "Nev"))
    self.vfs.mount("cache://", newVFSLink(localVfs2, getCacheDir().normalizeNativePath // "Nev"))
    self.vfs.mount("state://", newVFSLink(localVfs2, getStateDir().normalizeNativePath // "Nev"))
    when defined(emscripten):
      self.vfs.mount("unsaved://", newVFSInMemory())
    else:
      self.vfs.mount("unsaved://", newVFSLink(self.vfs.getVFS("app://", 1).vfs, "unsaved"))
    self.vfs.mount("temp://", newVFSLink(localVfs2, getTempDir().normalizeNativePath))
    self.vfs.mount("settings://", newVFSConfig())
    let edVFs = newVFSInMemory()
    self.vfs.mount("ed://", edVFs)
    self.vfs.mount("ws://", newVFS())

    var ignore = parseGlobs """
  *
  !*.json
  """

    when not defined(emscripten):
      localVfs2.cacheDir(self.localizePath("app://config"), ignore)

    let homeDir = getHomeDir().normalizePathUnix.catch:
      log lvlError, &"Failed to get home directory: {getCurrentExceptionMsg()}"
      ""
    if homeDir != "":
      self.vfs.mount("home://", newVFSLink(localVfs2, homeDir & "/"))

    localVfs2.cacheDir(self.localizePath("config://"), ignore)

    try:
      if getAppOptions().fileToOpen.getSome(file):
        let path = os.absolutePath(file).normalizeNativePath
        localVfs2.cacheFile(path)
        localVfs2.cacheFile(path // ".nev-session")
      localVfs2.cacheFile(getCurrentDir().normalizeNativePath // ".nev-session")
    except CatchableError as e:
      log lvlError, &"Failed to cache some files: {e.msg}"

    return self

  proc createVfs2*(self: VFSService, config: JsonNode): Option[VFS] =
    result = VFS.none
    if config.kind != JObject:
      log lvlError, &"Invalid config, expected object, got {config}"
      return

    let typ = config.fields.getOrDefault("type", newJNull()).getStr.catch:
      log lvlError, &"Invalid config, expected string property 'type', got {config}"
      return

    template expect(value: untyped, msg: untyped, got: untyped): untyped =
      try:
        value
      except:
        log lvlError, "Invalid config, expected " & msg & ", got " & got
        return

    case typ
    of "link":
      let targetMaxDepth = config.fields.getOrDefault("targetMaxDepth", newJInt(1)).getInt.expect("int 'targetMaxDepth'", $config)
      let targetName = config.fields.getOrDefault("target", newJNull()).jsonTo(Option[string]).catch:
        log lvlError, "Invalid config, target must be string or null: " & config.pretty
        return
      let (target, sub) = if targetName.getSome(t):
        self.vfs.getVFS(t, targetMaxDepth)
      else:
        (self.vfs, "")

      if sub != "":
        log lvlError, &"Unknown target '{targetName}', unmatched: '{sub}'"
        return VFS.none

      let targetPrefix = config.fields.getOrDefault("targetPrefix", newJString("")).getStr.expect("string 'targetPrefix'", $config)

      # log lvlInfo, &"create VFSLink {target.name}, {target.prefix}, {targetPrefix}"
      return newVFSLink(target, targetPrefix).some

    else:
      log lvlError, &"Invalid VFS config, unknown type '{typ}'"
      return VFS.none

  ###########################################################################

  proc mountVfs*(self: VFSService, parentPath: Option[string], prefix: string, config: JsonNode) =
    log lvlInfo, &"Mount VFS '{parentPath}', '{prefix}', {config}"
    let vfs = if parentPath.getSome(p):
      self.vfs.getVFS(p).vfs
    else:
      self.vfs

    if self.createVfs2(config).getSome(newVFS):
      vfs.mount(prefix, newVFS)

  proc normalizePath*(self: VFSService, path: string): string =
    return self.vfs.normalize(path)

  proc localizePath*(self: VFSService, path: string): string =
    return self.vfs.localize(path)

  proc writeFileSync*(self: VFSService, path: string, content: string) =
    try:
      waitFor self.vfs.write(path, content)
    except IOError as e:
      log lvlError, &"Failed to write file '{path}': {e.msg}"

  proc readFileSync*(self: VFSService, path: string): string =
    try:
      return waitFor self.vfs.read(path)
    except IOError as e:
      log lvlError, &"Failed to read file '{path}': {e.msg}"

  proc deleteFileSync*(self: VFSService, path: string) =
    try:
      discard waitFor self.vfs.delete(path)
    except IOError as e:
      log lvlError, &"Failed to delete file '{path}': {e.msg}"

  proc genTempPath*(self: VFSService, prefix: string, suffix: string, dir: string = "temp://", randLen: int = 8, checkExists: bool = true): string =
    self.vfs.genTempPath(prefix, suffix, dir, randLen, checkExists).waitFor

  # proc dumpVfsHierarchy*(self: VFSService) {.expose("vfs").} =
  #   log lvlInfo, "\n" & self.vfs.prettyHierarchy()

  include generated/vfs_service_commands

  proc init_module_vfs_service*() {.cdecl, exportc, dynlib.} =
    getServices().addService(newVFSService())
    registerCommands(getServiceChecked(CommandService))
