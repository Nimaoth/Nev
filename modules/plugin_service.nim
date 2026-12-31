#use command_service stats input_handler
import std/[json, tables, options, strformat]
import misc/[custom_async]
import lisp
import service, config_provider, command_service
import core_settings

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe.}
{.push raises: [].}

type PluginCommandLoadBehaviour* = enum
  DontRun = "dont-run"
  AsyncRun = "async-run"
  WaitAndRun = "wait-and-run"
  AsyncOrWait = "async-or-wait"

type
  WasiPermissions* = enum None = "none", Reduced = "reduced", Full = "full"

  FilesystemPermissions* = object
    allowAll*: Option[bool]
    disallowAll*: Option[bool]
    allow*: seq[string]
    disallow*: seq[string]

  PluginPermissions* = object
    filesystemRead*: FilesystemPermissions
    filesystemWrite*: FilesystemPermissions
    commands*: CommandPermissions
    wasi*: Option[WasiPermissions]
    wasiPreopenDirs*: seq[tuple[host, guest: string, read, write: bool]]
    time*: bool

  PluginInstanceBase* = ref object of RootObj
    setPermissionsImpl*: proc(self: PluginInstanceBase, permissions: PluginPermissions) {.gcsafe, raises: [].}

  PluginCommandDescription* = object
    parameters*: seq[tuple[name: string, `type`: string]]
    returnType*: string
    description*: string

  PluginManifest* = object
    name*: string
    id*: string
    path*: string
    authors*: seq[string]
    repository*: string
    autoLoad*: bool
    autoReload*: bool = false
    apiVersion*: int = -1
    wasm*: string
    permissions*: JsonNode
    load*: seq[JsonNode]
    commands*: Table[string, PluginCommandDescription]

  PluginState* = enum Unloaded, Loading, Loaded, Disabled, Failed

  Plugin* = ref object
    manifest*: PluginManifest
    state*: PluginState
    pluginSystem*: PluginSystem
    instance*: PluginInstanceBase
    dirty*: bool ## True if there are changes on disk for the plugin
    settings*: ConfigStore
    permissions*: PluginPermissions
    loadOnCommand*: bool = true
    registeredLoadCommands: Table[string, CommandId]

  PluginSystem* = ref object of RootObj
    deinitImpl*: proc(self: PluginSystem) {.gcsafe, raises: [].}
    reloadImpl*: proc(self: PluginSystem): Future[void] {.gcsafe, async: (raises: []).}
    postInitializeImpl*: proc(self: PluginSystem): bool {.gcsafe, raises: [].}
    getCurrentContextImpl*: proc(self: PluginSystem): string {.gcsafe, raises: [].}
    tryLoadPluginImpl*: proc(self: PluginSystem, plugin: Plugin, state: seq[uint8] = @[]): Future[bool] {.async: (raises: [IOError]).}
    unloadPluginImpl*: proc(self: PluginSystem, plugin: Plugin): Future[void] {.async: (raises: []).}
    dispatchDynamicImpl*: proc(self: PluginSystem, name: string, args: LispVal, namedArgs: LispVal): LispVal {.gcsafe, raises: [].}
    savePluginStateImpl*: proc(self: PluginSystem, plugin: Plugin): seq[uint8] {.gcsafe, raises: [].}

  PluginService* = ref object of DynamicService
    pluginSystems*: seq[PluginSystem]
    currentPluginSystem*: Option[PluginSystem] = PluginSystem.none
    plugins*: seq[Plugin]

func serviceName*(_: typedesc[PluginService]): string = "PluginService"

{.push modrtl, gcsafe, raises: [].}
proc pluginsAddPluginSystem(self: PluginService, pluginSystem: PluginSystem)
proc pluginsLoadPlugins(self: PluginService)
proc pluginsUnloadPlugin(self: PluginService, path: string) {.async.}
proc pluginsLoadPlugin(self: PluginService, path: string) {.async.}
proc pluginsReloadPlugin(self: PluginService, path: string) {.async.}
proc pluginsLoadBuiltPlugin(self: PluginService, wasmPath: string): Future[string] {.async: (raises: []).}
{.pop.}

proc addPluginSystem*(self: PluginService, pluginSystem: PluginSystem) = pluginsAddPluginSystem(self, pluginSystem)
proc loadPlugins*(self: PluginService) = pluginsLoadPlugins(self)
proc unloadPlugin*(self: PluginService, path: string) {.async.} = await pluginsUnloadPlugin(self, path)
proc loadPlugin*(self: PluginService, path: string) {.async.} = await pluginsLoadPlugin(self, path)
proc reloadPlugin*(self: PluginService, path: string) {.async.} = await pluginsReloadPlugin(self, path)
proc loadBuiltPlugin*(self: PluginService, wasmPath: string): Future[string] {.async: (raises: []).} =
  ## Returns an error message, or an empty string on success.
  return await pluginsLoadBuiltPlugin(self, wasmPath)

proc deinit*(self: PluginSystem) =
  if self.deinitImpl != nil:
    self.deinitImpl(self)

proc reload*(self: PluginSystem): Future[void] {.async: (raises: []).} =
  if self.reloadImpl != nil:
    await self.reloadImpl(self)

proc postInitialize*(self: PluginSystem): bool =
  if self.postInitializeImpl != nil:
    return self.postInitializeImpl(self)
  return true

proc getCurrentContext*(self: PluginSystem): string =
  if self.getCurrentContextImpl != nil:
    return self.getCurrentContextImpl(self)
  return ""

proc tryLoadPlugin*(self: PluginSystem, plugin: Plugin, state: seq[uint8] = @[]): Future[bool] {.async: (raises: [IOError]).} =
  if self.tryLoadPluginImpl != nil:
    return await self.tryLoadPluginImpl(self, plugin, state)
  return false

proc unloadPlugin*(self: PluginSystem, plugin: Plugin): Future[void] {.async: (raises: []).} =
  if self.unloadPluginImpl != nil:
    await self.unloadPluginImpl(self, plugin)

proc dispatchDynamic*(self: PluginSystem, name: string, args: LispVal, namedArgs: LispVal): LispVal =
  if self.dispatchDynamicImpl != nil:
    return self.dispatchDynamicImpl(self, name, args, namedArgs)
  return newNil()

proc savePluginState*(self: PluginSystem, plugin: Plugin): seq[uint8] =
  if self.savePluginStateImpl != nil:
    return self.savePluginStateImpl(self, plugin)
  return @[]

proc setPermissions*(self: PluginInstanceBase, permissions: PluginPermissions) =
  if self.setPermissionsImpl != nil:
    self.setPermissionsImpl(self, permissions)

proc desc*(self: Plugin): string = &"'{self.manifest.name}' ({self.manifest.path})"

when implModule:
  import std/[macros, os, sugar, strutils]
  import misc/[custom_logger, util, myjsonutils, event]
  import nimsumtree/[arc]
  import vfs_service, vfs, input_handler/input_handler, stats

  logCategory "plugins"

  type

    PluginDirectory* = ref object
      path*: string
      watchHandle*: VFSWatchHandle

    VFSEvent = tuple
      pluginFolder: PluginDirectory
      path: string
      newPath: string
      action: FileEventAction

    PluginServiceImpl* = ref object of PluginService
      events: EventHandlerService
      vfs: VFS
      commands*: CommandService
      configService*: ConfigService
      settings*: ConfigStore

      pluginFolders*: seq[PluginDirectory]
      pathToPlugin*: Table[string, Plugin]
      idToPlugin*: Table[string, Plugin]

      autoLoadPlugins: bool = false

      isHandlingVFSEvents: bool
      vfsEvents: seq[VFSEvent]

  func serviceName*(_: typedesc[PluginServiceImpl]): string = "PluginService"

  proc addPluginFolder(self: PluginServiceImpl, path: string) {.async.}
  proc registerPluginCommands(self: PluginServiceImpl, plugin: Plugin)

  proc initPluginService(self: PluginServiceImpl): Future[Result[void, ref CatchableError]] {.async: (raises: []).} =
    self.events = self.services.getServiceChecked(EventHandlerService)
    self.vfs = self.services.getServiceChecked(VFSService).vfs
    self.commands = self.services.getServiceChecked(CommandService)
    self.configService = self.services.getServiceChecked(ConfigService)
    self.settings = self.configService.runtime

    asyncSpawn self.addPluginFolder("app://plugins")
    asyncSpawn self.addPluginFolder("config://plugins")
    return ok()

  proc updatePermissions(self: PluginServiceImpl, plugin: Plugin) =
    try:
      plugin.settings.set("permissions", plugin.manifest.permissions)
      let permissionsJson = plugin.settings.get("permissions", newJObject())
      plugin.permissions = permissionsJson.jsonTo(PluginPermissions, Joptions(allowExtraKeys: true, allowMissingKeys: true))
      if plugin.instance != nil:
        plugin.instance.setPermissions(plugin.permissions)
    except CatchableError as e:
      log lvlError, &"Failed to parse permissions for {plugin.desc}: {e.msg}"

  proc updateLoadedPluginCount(self: PluginServiceImpl) =
    if getService(StatsService).getSome(stats):
      var num = 0
      for plugin in self.plugins:
        if plugin.state == Loaded:
          inc num
      stats.set("Loaded Plugins", num)

  proc loadPlugin*(self: PluginServiceImpl, plugin: Plugin, state: seq[uint8] = @[]) {.async: (raises: []).} =
    if plugin.state notin {PluginState.Unloaded, PluginState.Failed}:
      return

    defer:
      self.updateLoadedPluginCount()

    log lvlInfo, &"Load plugin {plugin.desc}"
    plugin.state = Loading
    self.updatePermissions(plugin)
    for ps in self.pluginSystems:
      try:
        if ps.tryLoadPlugin(plugin, state).await:
          plugin.state = Loaded
          plugin.dirty = false
          return
      except IOError as e:
        plugin.state = Failed
        log lvlWarn, &"Plugin {plugin.desc} could not be loaded: {e.msg}"

    plugin.state = Failed
    log lvlWarn, &"Plugin {plugin.desc} could not be loaded."

  proc unloadPlugin*(self: PluginServiceImpl, plugin: Plugin) {.async: (raises: []).} =
    if plugin.state != PluginState.Loaded:
      return

    defer:
      self.updateLoadedPluginCount()

    for id in plugin.registeredLoadCommands.values:
      self.commands.unregisterCommand(id)
    plugin.registeredLoadCommands.clear()

    if plugin.pluginSystem != nil:
      log lvlInfo, &"Unload plugin {plugin.desc}"
      await plugin.pluginSystem.unloadPlugin(plugin)
      plugin.pluginSystem = nil
      plugin.instance = nil

      # Register these commands again so the plugin can get loaded again when running one of these commands
      self.registerPluginCommands(plugin)

    plugin.state = PluginState.Unloaded

  proc reloadPlugin*(self: PluginServiceImpl, plugin: Plugin) {.async: (raises: []).} =
    if plugin.state == PluginState.Disabled:
      return

    var state = newSeq[uint8]()
    if plugin.state == PluginState.Loaded and plugin.pluginSystem != nil:
      log lvlInfo, &"Save plugin state {plugin.desc}"
      state = plugin.pluginSystem.savePluginState(plugin)

    await self.unloadPlugin(plugin)
    await self.loadPlugin(plugin, state)

  proc pluginsUnloadPlugin(self: PluginService, path: string) {.async.} =
    let self = self.PluginServiceImpl
    for p in self.plugins:
      if p.manifest.path == path:
        await self.unloadPlugin(p)
        return

  proc pluginsLoadPlugin(self: PluginService, path: string) {.async.} =
    let self = self.PluginServiceImpl
    for p in self.plugins:
      if p.manifest.path == path:
        await self.loadPlugin(p)
        return

  proc pluginsReloadPlugin(self: PluginService, path: string) {.async.} =
    let self = self.PluginServiceImpl
    for p in self.plugins:
      if p.manifest.path == path:
        await self.reloadPlugin(p)
        return

  proc pluginsLoadPlugins(self: PluginService) =
    let self = self.PluginServiceImpl
    self.autoLoadPlugins = true
    for p in self.plugins:
      if not p.manifest.autoLoad:
        continue
      if p.state == PluginState.Unloaded:
        asyncSpawn self.loadPlugin(p)

  proc registerPluginCommands(self: PluginServiceImpl, plugin: Plugin) =
    for (name, desc) in plugin.manifest.commands.pairs:
      let name = plugin.manifest.id & "." & name
      capture name, desc:
        let id = self.commands.registerCommand(command_service.Command(
          name: name,
          parameters: desc.parameters,
          description: desc.description,
          execute: (proc(args: string): string =
            if plugin.state == PluginState.Unloaded and plugin.loadOnCommand:
              var commandLoadBehaviour = self.settings.getPluginsCommandLoadBehaviour()
              if commandLoadBehaviour == core_settings.PluginCommandLoadBehaviour.AsyncOrWait:
                if desc.returnType == "":
                  commandLoadBehaviour = core_settings.PluginCommandLoadBehaviour.AsyncRun
                else:
                  commandLoadBehaviour = core_settings.PluginCommandLoadBehaviour.WaitAndRun

              let fut = self.loadPlugin(plugin)
              case commandLoadBehaviour
              of core_settings.PluginCommandLoadBehaviour.DontRun:
                asyncSpawn fut

              of core_settings.PluginCommandLoadBehaviour.AsyncRun:
                fut.thenIt:
                  if plugin.state == Loaded:
                    discard self.commands.executeCommand(name & " " & args)

              of core_settings.PluginCommandLoadBehaviour.WaitAndRun:
                try:
                  waitFor fut
                  if plugin.state == Loaded:
                    return self.commands.executeCommand(name & " " & args).get("")
                  return ""
                except CatchableError as e:
                  log lvlWarn, &"Failed to wait for plugin to load: {e.msg}"
                  return ""

              of core_settings.PluginCommandLoadBehaviour.AsyncOrWait:
                assert false
          )
        ), override = true)
        plugin.registeredLoadCommands[name] = id

  proc createPlugin(self: PluginServiceImpl, manifest: sink PluginManifest, autoLoad = true) =
    log lvlInfo, &"Register plugin {manifest}"
    if self.idToPlugin.contains(manifest.id):
      log lvlWarn, &"Failed to register plugin manifest\n{manifest}\nPlugin with same id already exists:\n{self.idToPlugin[manifest.id].manifest}"
      return

    let plugin = Plugin(
      manifest: manifest.ensureMove,
    )
    if plugin.manifest.permissions == nil:
      plugin.manifest.permissions = newJObject()

    plugin.settings = self.configService.addStore("plugin-" & plugin.manifest.id, &"settings://plugin/{plugin.manifest.id}")
    plugin.settings.prefix = "plugin." & plugin.manifest.id
    self.updatePermissions(plugin)
    self.plugins.add(plugin)
    self.pathToPlugin[plugin.manifest.path] = plugin
    self.idToPlugin[plugin.manifest.id] = plugin
    self.registerPluginCommands(plugin)

    # todo: reimplement this once cacheFile works with any VFS. Don't depend on local vfs here.
    # if plugin.manifest.autoLoad:
    #   self.services.getServiceChecked(VFSService).localVfs.cacheFile(self.vfs.localize(plugin.manifest.wasm))

    # todo: maybe this should be just subscribed once when the service starts and then loop over all loaded plugins
    discard self.settings.onConfigChanged.subscribe proc(key: string) =
      if key == "" or key == "permissions" or key.startsWith("permissions"):
        self.updatePermissions(plugin)

    if autoLoad and self.autoLoadPlugins and plugin.manifest.autoLoad:
      asyncSpawn self.loadPlugin(plugin)

  proc addManifestFromFile(self: PluginServiceImpl, pluginFolder: PluginDirectory, file: string) {.async.} =
    if file.endsWith(".m.wasm"):
      var name = file.splitPath.tail
      name.removeSuffix(".m.wasm")
      self.createPlugin(PluginManifest(
        name: name,
        id: name,
        path: pluginFolder.path // file,
        wasm: pluginFolder.path // file,
        permissions: newJObject(),
      ))

  proc addManifestFromFolder(self: PluginServiceImpl, pluginFolder: PluginDirectory, folder: string) {.async.} =
    try:
      let manifestJson = self.vfs.read(pluginFolder.path // folder // "manifest.json").await
      var manifest = manifestJson.parseJson().jsonTo(PluginManifest, Joptions(allowExtraKeys: true, allowMissingKeys: true))
      manifest.path = pluginFolder.path // folder
      manifest.id = folder
      if manifest.wasm != "":
        manifest.wasm = pluginFolder.path // folder // manifest.wasm
      if manifest.permissions == nil:
        manifest.permissions = newJObject()
      self.createPlugin(manifest)
    except IOError as e:
      log lvlError, &"Failed to find manifest.json in '{folder}': {e.msg}"
    except ValueError as e:
      log lvlError, &"Failed to parse manifest.json in '{folder}': {e.msg}"
    except CatchableError as e:
      log lvlError, &"Failed to load manifest.json in '{folder}': {e.msg}"

  proc getPlugin(self: PluginServiceImpl, path: string): Option[Plugin] =
    if self.pathToPlugin.contains(path):
      return self.pathToPlugin[path].some
    return Plugin.none

  proc sameFile(self: PluginServiceImpl, a, b: string): bool =
    if a.len == 0 or b.len == 0:
      return false
    let (aVfs, aPath) = self.vfs.getVFS(a)
    let (bVfs, bPath) = self.vfs.getVFS(b)
    return aVfs == bVfs and aPath.normalizePathUnix == bPath.normalizePathUnix

  proc pluginsLoadBuiltPlugin(self: PluginService, wasmPath: string): Future[string] {.async: (raises: []).} =
    let self = self.PluginServiceImpl
    let folder = wasmPath.parentDirectory
    let manifestPath = folder // "manifest.json"
    var plugin: Plugin
    for existing in self.plugins:
      if self.sameFile(existing.manifest.wasm, wasmPath) or self.sameFile(existing.manifest.path, folder):
        plugin = existing
        break

    if plugin == nil:
      var manifest: PluginManifest
      if (await self.vfs.getFileKind(manifestPath)) == FileKind.File.some:
        try:
          let text = await self.vfs.read(manifestPath)
          manifest = text.parseJson().jsonTo(PluginManifest, Joptions(allowExtraKeys: true, allowMissingKeys: true))
        except CatchableError as e:
          return &"Failed to read plugin manifest '{manifestPath}': {e.msg}"
        manifest.path = folder
        manifest.id = folder.splitPath.tail
        if manifest.wasm.len > 0:
          manifest.wasm = folder // manifest.wasm
        if not self.sameFile(manifest.wasm, wasmPath):
          return &"Plugin manifest '{manifestPath}' does not point to '{wasmPath}'."
      else:
        var name = wasmPath.splitPath.tail
        name.removeSuffix(".m.wasm")
        manifest = PluginManifest(name: name, id: name, path: wasmPath, wasm: wasmPath,
          permissions: newJObject())

      # A watcher may have registered the plugin while the manifest was being read.
      for existing in self.plugins:
        if self.sameFile(existing.manifest.wasm, wasmPath) or self.sameFile(existing.manifest.path, folder):
          plugin = existing
          break
      if plugin == nil:
        if self.idToPlugin.contains(manifest.id):
          return &"Plugin id '{manifest.id}' is already registered for another path."
        let id = manifest.id
        self.createPlugin(manifest, autoLoad = false)
        plugin = self.idToPlugin[id]

    if not self.sameFile(plugin.manifest.wasm, wasmPath):
      return &"Registered plugin {plugin.desc} does not point to '{wasmPath}'."
    if plugin.state == PluginState.Loading:
      return &"Plugin {plugin.desc} is already loading."
    if plugin.state == PluginState.Disabled:
      return &"Plugin {plugin.desc} is disabled."
    await self.reloadPlugin(plugin)
    if plugin.state != PluginState.Loaded:
      return &"Failed to load plugin {plugin.desc}; see the log for details."
    return ""

  proc handleVFSEvents(self: PluginServiceImpl) {.async.} =
    boolLock(self.isHandlingVFSEvents)
    var i = 0
    while i < self.vfsEvents.len:
      defer:
        inc i

      let e = self.vfsEvents[i]
      case e.action
      of FileEventAction.Modify:
        let fullPath = e.pluginFolder.path // e.path
        let isDir = self.vfs.getFileKind(fullPath).await
        let (container, _) = e.path.splitPath
        if isDir.getSome(isDir):
          let pluginPathRelative = if container == "":
            e.path
          else:
            container
          let pluginPath = e.pluginFolder.path // pluginPathRelative

          if self.getPlugin(pluginPath).getSome(existingPlugin):
            log lvlInfo, &"Plugin file '{fullPath}' changed"
            existingPlugin.dirty = true
            if existingPlugin.manifest.autoReload and isDir == FileKind.Directory:
              asyncSpawn self.reloadPlugin(existingPlugin)
          else:
            log lvlInfo, "New plugin ", pluginPath
            if container != "" or isDir == FileKind.Directory:
              await self.addManifestFromFolder(e.pluginFolder, pluginPathRelative)
            else:
              await self.addManifestFromFile(e.pluginFolder, pluginPathRelative)


      else:
        discard

    self.vfsEvents.setLen(0)

  proc loadPluginManifests(self: PluginServiceImpl, pluginFolder: PluginDirectory) {.async.} =
    log lvlInfo, &"Load plugin manifests from '{pluginFolder.path}'"
    let root = pluginFolder.path
    let listing = await self.vfs.getDirectoryListing(root)

    for path in listing.files:
      await self.addManifestFromFile(pluginFolder, path)

    for path in listing.folders:
      await self.addManifestFromFolder(pluginFolder, path)

    if self.settings.getPluginsWatchPluginDirectories():
      log lvlInfo, &"Watch plugin pluginFolder: {pluginFolder.path}"
      pluginFolder.watchHandle = self.vfs.watch(pluginFolder.path, proc(events: seq[PathEvent]) =
        var vfsEvents = newSeq[VFSEvent]()
        for event in events:
          vfsEvents.add (pluginFolder, event.name.normalizeNativePath, event.newName.normalizeNativePath, event.action)
        self.vfsEvents.add vfsEvents
        asyncSpawn self.handleVFSEvents()
      )

  proc addPluginFolder(self: PluginServiceImpl, path: string) {.async.} =
    for it in self.pluginFolders:
      if it.path == path:
        return

    log lvlInfo, &"Add plugin folder '{path}'"
    self.pluginFolders.add PluginDirectory(path: path)
    await self.loadPluginManifests(self.pluginFolders.last)

  {.pop.} # raises

  template withPluginSystem*(self: PluginServiceImpl, pluginSystem: untyped, body: untyped): untyped =
    if pluginSystem.isNotNil:
      let oldScriptContext = self.currentPluginSystem
      {.push hint[ConvFromXtoItselfNotNeeded]:off.}
      self.currentPluginSystem = pluginSystem.PluginSystem.some
      {.pop.}
      defer:
        self.currentPluginSystem = oldScriptContext
      body

  proc bindKeys*(self: PluginServiceImpl, context: string, subContext: string, keys: string, action: string, arg: string = "", description: string = "", source: tuple[filename: string, line: int, column: int] = ("", 0, 0)) =
    let command = if arg.len == 0: action else: action & " " & arg
    log(lvlInfo, fmt"Adding command to '{context}': ('{subContext}', '{keys}', '{command}')")

    let (context, subContext) = if (let i = context.find('#'); i != -1):
      (context[0..<i], context[i+1..^1] & subContext)
    else:
      (context, subContext)

    if description.len > 0:
      self.events.commandDescriptions[context & subContext & keys] = description

    var source = source
    if self.currentPluginSystem.getSome(pluginSystem):
      source.filename = pluginSystem.getCurrentContext() & source.filename

    self.events.getEventHandlerConfig(context).addCommand(subContext, keys, command, source)
    self.events.invalidateCommandToKeysMap()

  include generated/plugin_service_commands

  proc pluginsAddPluginSystem(self: PluginService, pluginSystem: PluginSystem) =
    self.PluginServiceImpl.pluginSystems.add pluginSystem

  proc init_module_plugin_service*() {.cdecl, exportc, dynlib.} =
    getServices().addService(PluginServiceImpl(
      initImpl: proc(self: Service): Future[Result[void, ref CatchableError]] {.async: (raises: []).} =
        return await self.PluginServiceImpl.initPluginService()
    ), @[EventHandlerService.serviceName, VFSService.serviceName, CommandService.serviceName, ConfigService.serviceName])
    registerCommands(getServiceChecked(CommandService))
