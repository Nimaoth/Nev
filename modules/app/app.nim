#use toolbar unsaved_saver
import misc/[timer, custom_async]
import app_options, service, platform
from scripting_api import Backend

const currentSourcePath2 = currentSourcePath()
include module_base

type AppBase* = ref object of RootObj
  closeRequested*: bool
  frameTimer*: Timer
  firstRenderDone*: bool
  logNextFrameTime*: bool = false
  disableLogFrameTime*: bool = true

{.push modrtl, gcsafe, raises: [].}
proc newApp*(backend: Backend, platform: Platform, services: Services, options = AppOptions()): Future[AppBase] {.async: (raises: []).}
proc appLoadPlugins(self: AppBase)
proc appShutdown(self: AppBase): Future[void] {.async: (raises: []).}
proc appRenderImpl(self: AppBase, frameIndex: int)
{.pop.}

proc loadPlugins*(self: AppBase) = appLoadPlugins(self)
proc shutdown*(self: AppBase): Future[void] {.async: (raises: []).} =
  await appShutdown(self)
proc render*(self: AppBase, frameIndex: int) = appRenderImpl(self, frameIndex)

when implModule:
  import std/[sequtils, strformat, strutils, tables, options, os, json, macros, sugar, streams, osproc, envvars]
  import nimsumtree/[rope]
  import misc/[id, util, event, myjsonutils, rect_utils, custom_logger, custom_async,
    delayed_task, custom_regex, custom_unicode, jsonex, generational_seq, fuzzy_matching, rope_utils]
  import workspace
  import config_provider
  import core_settings
  import input_handler/input_handler, document, document_editor, popup, theme, view, register
  import text_component, text_editor_component
  import finder, previewer, data_previewer
  import compilation_config, vfs, vfs_service
  import layout/[layout], session, command_service, command_line, toast, plugin_service
  import event_service, vcs
  import unsaved_saver
  import decoration_component, move_component, command_component
  import selector_popup/[selector_popup]
  import file_previewer

  import misc/async_process

  import scripting_api as api except DocumentEditor, Popup, SelectorPopup

  {.push gcsafe.}
  {.push raises: [].}

  logCategory "app"

  const configDirName = "." & appName
  const sessionExtension = &".{appName}-session"
  const defaultSessionName = sessionExtension
  const appConfigDir = "app://config"
  const homeConfigDir = "config://"
  const workspaceConfigDir = "ws0://" & configDirName

  let platformName = when defined(emscripten):
    "browser"
  elif defined(windows):
    "windows"
  elif defined(linux):
    "linux"
  elif defined(wasm):
    "wasm"
  else:
    "other"

  type
    # todo: this isn't necessary anymore
    OpenWorkspace = object
      name*: string
      settings*: JsonNode

  type EditorState = object
    fontSize: float32
    settingsFontSize: float32
    theme: string
    lineDistance: float32 = 4
    fontRegular: string
    fontBold: string
    fontItalic: string
    fontBoldItalic: string
    fallbackFonts: seq[string]
    workspaceFolder: OpenWorkspace

    astProjectWorkspaceId: string
    astProjectPath: Option[string]

    sessionData: JsonNode

  type
    App* = ref object of AppBase
      backend: Backend
      platform*: Platform
      fontRegular*: string
      fontBold*: string
      fontItalic*: string
      fontBoldItalic*: string
      uiFontRegular: string
      uiFontBold: string
      uiFontItalic: string
      uiFontBoldItalic: string
      fallbackFonts: seq[string]
      clearAtlasTimer*: Timer
      timer*: Timer
      lastBounds*: Rect
      appOptions: AppOptions

      insertInputTask: DelayedTask
      delayedInputs: seq[tuple[handle: EventHandler, input: int64, modifiers: Modifiers]]

      services*: Services
      config*: ConfigService
      session*: SessionService
      events*: EventHandlerService
      plugins*: PluginService
      registers: Registers
      vfsService*: VFSService
      commands*: CommandService
      commandLine*: CommandLineService
      toast*: ToastService
      themes*: ThemeService

      workspace*: Workspace
      vfs*: VFS

      initializeCalled: bool

      statusBarOnTop*: bool
      inputHistory*: string
      clearInputHistoryTask: DelayedTask

      layout*: LayoutService

      loadedFontSize: float
      loadedLineDistance: float
      configuredFontSize: float
      configuredTheme: string

      editors*: DocumentEditorService

      mEventHandlers*: seq[EventHandler]
      eventHandlers*: Table[string, EventHandler]
      modeEventHandler: EventHandler
      currentMode*: string

      sessionFile*: string
      pendingStateSave: Future[void].Raising([])

      currentLocationListIndex: int
      finderItems: seq[FinderItem]
      previewer: Option[Previewer]

      closeUnusedDocumentsTask: DelayedTask

      showNextPossibleInputsTask: DelayedTask
      nextPossibleInputs*: seq[tuple[input: string, description: string, continues: bool]]
      showNextPossibleInputs*: bool

      reloadThemeFromConfig: bool

  var gApp*: App = nil

  proc handleLog(self: App, level: Level, args: openArray[string])
  proc getActiveEditor*(self: App): Option[DocumentEditor]
  proc help*(self: App, about: string = "")
  proc setLocationList*(self: App, list: seq[FinderItem], previewer: Option[Previewer] = Previewer.none)
  proc closeUnusedDocuments*(self: App)
  proc addCommandScript*(self: App, context: string, keys: string, action: string, arg: string = "", description: string = "", source: tuple[filename: string, line: int, column: int] = ("", 0, 0))
  proc removeCommandScript*(self: App, context: string, keys: string)
  proc currentEventHandlers*(self: App): seq[EventHandler]
  proc defaultHandleCommand*(self: App, command: string): Option[string]
  proc loadConfigFrom*(self: App, root: string, name: string, changedFiles: seq[string] = @[]) {.async.}
  proc runLateCommandsFromAppOptions(self: App)
  proc exploreFiles*(self: App, root: string = "", showVFS: bool = false, normalize: bool = true, diff: bool = false, previewScale: float = 0.5, slot: string = "")

  type
    AppLogger* = ref object of Logger
      app: App

  method log*(self: AppLogger, level: Level, args: varargs[string, `$`]) =
    {.cast(gcsafe).}:
      self.app.handleLog(level, @args)

  proc handleKeyPress*(self: App, input: int64, modifiers: Modifiers)
  proc handleKeyRelease*(self: App, input: int64, modifiers: Modifiers)
  proc handleModsChanged*(self: App, old: Modifiers, new: Modifiers)
  proc handleRune*(self: App, input: int64, modifiers: Modifiers)
  proc handleDropFile*(self: App, path, content: string)

  # todo: remove this function
  proc setLocationList(self: App, list: seq[FinderItem], previewer: Option[Previewer] = Previewer.none) =
    self.currentLocationListIndex = 0
    self.finderItems = list
    self.previewer = previewer

  proc setTheme*(self: App, path: string, force: bool = false) {.async: (raises: []).} =
    self.reloadThemeFromConfig = false
    if not force and self.themes.theme.isNotNil and self.themes.theme.path == path:
      return
    let theme = theme.loadFromFile(self.vfs, path).await
    if theme.isSome:
      log(lvlInfo, fmt"Loaded theme {path}")
      self.themes.setTheme(theme.get)
    else:
      log(lvlError, fmt"Failed to load theme {path}")
    self.platform.requestRender(redrawEverything=true)

  proc runConfigCommands(self: App, key: string) =
    let startupCommands = self.config.runtime.get(key, newJArray())
    if startupCommands.isNil or startupCommands.kind != JArray:
      return

    for command in startupCommands:
      if command.kind == JString:
        log lvlInfo, &"[runConfigCommands: {key}] {command.getStr}"
        discard self.commands.executeCommand(command.getStr, record=false)
      if command.kind == JArray:
        let action = command[0].getStr
        let arg = command.elems[1..^1].mapIt($it).join(" ")
        log lvlInfo, &"[runConfigCommands: {key}] {action} {arg}"
        discard self.commands.executeCommand(action & " " & arg, record=false)

  proc setupDefaultKeybindings(self: App) =
    log lvlInfo, fmt"Applying default builtin keybindings"

    let editorConfig = self.events.getEventHandlerConfig("editor")
    let textConfig = self.events.getEventHandlerConfig("editor.text")
    let textCompletionConfig = self.events.getEventHandlerConfig("editor.text.completion")
    let commandLineConfig = self.events.getEventHandlerConfig("command-line-high")
    let selectorPopupConfig = self.events.getEventHandlerConfig("popup.selector")

    self.config.runtime.set("editor.text.cursor.movement.", "both")
    self.config.runtime.set("editor.text.cursor.wide.", false)

    editorConfig.addCommand("", "<C-x><C-x>", "quit")
    editorConfig.addCommand("", "<CAS-r>", "reload-plugin")
    editorConfig.addCommand("", "<C-w><LEFT>", "focus-prev-view")
    editorConfig.addCommand("", "<C-w><RIGHT>", "focus-next-view")
    editorConfig.addCommand("", "<C-w><C-x>", "hide-active-view")
    editorConfig.addCommand("", "<C-w><C-X>", "close-active-view")
    editorConfig.addCommand("", "<C-s>", "write-file")
    editorConfig.addCommand("", "<C-b><C-b>", "command-line")
    editorConfig.addCommand("", "<C-o>", "choose-file \"new\"")
    editorConfig.addCommand("", "<C-h>", "open-files \"new\"")

    textConfig.addCommand("", "<LEFT>", "move-cursor-column -1")
    textConfig.addCommand("", "<RIGHT>", "move-cursor-column 1")
    textConfig.addCommand("", "<HOME>", "move-first \"line\"")
    textConfig.addCommand("", "<END>", "move-last \"line\"")
    textConfig.addCommand("", "<UP>", "move-cursor-line -1")
    textConfig.addCommand("", "<DOWN>", "move-cursor-line 1")
    textConfig.addCommand("", "<S-LEFT>", "move-cursor-column -1 \"last\"")
    textConfig.addCommand("", "<S-RIGHT>", "move-cursor-column 1 \"last\"")
    textConfig.addCommand("", "<S-UP>", "move-cursor-line -1 \"last\"")
    textConfig.addCommand("", "<S-DOWN>", "move-cursor-line 1 \"last\"")
    textConfig.addCommand("", "<S-HOME>", "move-first \"line\" \"last\"")
    textConfig.addCommand("", "<S-END>", "move-last \"line\" \"last\"")
    textConfig.addCommand("", "<C-LEFT>", "move-cursor-column -1 \"last\"")
    textConfig.addCommand("", "<C-RIGHT>", "move-cursor-column 1 \"last\"")
    textConfig.addCommand("", "<C-UP>", "move-cursor-line -1 \"last\"")
    textConfig.addCommand("", "<C-DOWN>", "move-cursor-line 1 \"last\"")
    textConfig.addCommand("", "<C-HOME>", "move-first \"line\" \"last\"")
    textConfig.addCommand("", "<C-END>", "move-last \"line\" \"last\"")
    textConfig.addCommand("", "<BACKSPACE>", "delete-left")
    textConfig.addCommand("", "<DELETE>", "delete-right")
    textConfig.addCommand("", "<ENTER>", "insert-text \"\\n\"")
    textConfig.addCommand("", "<SPACE>", "insert-text \" \"")
    textConfig.addCommand("", "<C-n>", "get-completions")
    textConfig.addCommand("", "<C-p>", "get-completions")

    textConfig.addCommand("", "<C-z>", "undo")
    textConfig.addCommand("", "<C-y>", "redo")
    textConfig.addCommand("", "<C-c>", "copy")
    textConfig.addCommand("", "<C-v>", "paste")
    textConfig.addCommand("", "<CS-v>", "paste")

    textCompletionConfig.addCommand("", "<ESCAPE>", "hide-completions")
    textCompletionConfig.addCommand("", "<C-p>", "select-prev-completion")
    textCompletionConfig.addCommand("", "<C-n>", "select-next-completion")
    textCompletionConfig.addCommand("", "<C-y>", "apply-selected-completion")

    commandLineConfig.addCommand("", "<ESCAPE>", "exit-command-line")
    commandLineConfig.addCommand("", "<ENTER>", "execute-command-line")

    selectorPopupConfig.addCommand("", "<ENTER>", "accept")
    selectorPopupConfig.addCommand("", "<ESCAPE>", "cancel")
    selectorPopupConfig.addCommand("", "<UP>", "prev")
    selectorPopupConfig.addCommand("", "<DOWN>", "next")
    selectorPopupConfig.addCommand("", "<C-u>", "prev-x")
    selectorPopupConfig.addCommand("", "<C-d>", "next-x")

  proc addSessionToRecentSessions(self: App, session: string) {.async: (raises: []).} =
    try:
      var recentSessions = await self.session.getRecentSessions()
      let i = recentSessions.find(session)
      if i != -1:
        recentSessions.removeShift(i)
      recentSessions.add(session)
      log lvlInfo, &"Add session to recent sessions: {session} -> {recentSessions.toJson.pretty}"
      await self.vfs.write("data://sessions.json", recentSessions.toJson().pretty)
    except:
      log lvlError, &"Failed to update recent sessions: {getCurrentExceptionMsg()}"

  proc loadSession*(self: App) {.async: (raises: []).} =
    try:
      let stateJson = self.vfs.read(self.sessionFile).await.parseJson
      if self.config.runtime.getEditorKeepSessionHistory():
        await self.addSessionToRecentSessions(self.sessionFile)

      var state = stateJson.jsonTo(EditorState, JOptions(allowMissingKeys: true, allowExtraKeys: true))

      if stateJson.hasKey("workspaceFolders"):
        try:
          log lvlError, &"Old session file found"
          state.workspaceFolder = stateJson["workspaceFolders"][0].jsonTo(OpenWorkspace, JOptions(allowMissingKeys: true, allowExtraKeys: true))
        except:
          discard

      log(lvlInfo, fmt"Restoring session {self.sessionFile}")

      self.loadedLineDistance = state.lineDistance.float
      self.platform.lineDistance = state.lineDistance.float
      if state.fontRegular.len > 0: self.fontRegular = state.fontRegular
      if state.fontBold.len > 0: self.fontBold = state.fontBold
      if state.fontItalic.len > 0: self.fontItalic = state.fontItalic
      if state.fontBoldItalic.len > 0: self.fontBoldItalic = state.fontBoldItalic
      if state.fallbackFonts.len > 0: self.fallbackFonts = state.fallbackFonts
      self.platform.setFont(self.fontRegular, self.fontBold, self.fontItalic, self.fontBoldItalic, self.fallbackFonts)

      log(lvlInfo, fmt"Restoring workspace")
      if state.workspaceFolder.settings != nil:
        self.workspace.restore(state.workspaceFolder.settings)
        self.config.groups.add(workspaceConfigDir)
        await self.loadConfigFrom(workspaceConfigDir, "workspace")

      # Open current working dir as local workspace if no workspace exists yet
      if self.workspace.path == "":
        log lvlInfo, "No workspace open yet, opening current working directory as local workspace"
        self.workspace.addWorkspaceFolder(getCurrentDir().normalizePathUnix)
        self.config.groups.add(workspaceConfigDir)
        await self.loadConfigFrom(workspaceConfigDir, "workspace")

      if stateJson.hasKey("fontSize") and state.fontSize > 0 and
          (not stateJson.hasKey("settingsFontSize") or
           state.settingsFontSize == self.configuredFontSize.float32):
        self.loadedFontSize = state.fontSize.float
        if self.backend != Backend.Terminal:
          self.platform.fontSize = self.loadedFontSize
      if state.theme.len > 0:
        await self.setTheme(state.theme)

      if self.config.runtime.getEditorWatchWorkspaceConfig():
        log lvlInfo, &"Watch workspace config files: {workspaceConfigDir}"
        discard self.vfs.watch(workspaceConfigDir, proc(events: seq[PathEvent]) =
          let changedFiles = events.mapIt(it.name)
          asyncSpawn self.loadConfigFrom(workspaceConfigDir, "workspace", changedFiles)
        )

      # Restore open editors
      if self.appOptions.fileToOpen.getSome(path):
        try:
          let kind = self.vfs.getFileKind(path).await
          if kind.isNone or kind.get == FileKind.File:
            let editor = self.layout.openFile(path)
            if editor.getSome(editor) and self.appOptions.locationLine.getSome(ln) and self.appOptions.locationColumn.getSome(col):
              if editor.getTextEditorComponent().getSome(te):
                te.targetSelection = point(ln - 1, col - 1).toRange
                te.centerCursor(point(ln - 1, col - 1))
          elif kind.isSome and kind.get == FileKind.Directory:
            self.exploreFiles(path)
        except CatchableError as e:
          log lvlError, &"Failed to open file '{path}': {e.msg}"

      self.session.restoreSession(state.sessionData)

      # if self.layout.hiddenViews.len > 0:
      #   self.layout.addView self.layout.hiddenViews.pop
      # else:
      #   self.help()

      log lvlInfo, &"Finished loading session"
    except CatchableError:
      log(lvlError, fmt"Failed to load previous state from config file: {getCurrentExceptionMsg()}")

  proc loadKeybindingsFromJson*(self: App, json: JsonNodeEx, filename: string) =
    try:
      let oldScriptContext = self.plugins.currentPluginSystem
      self.plugins.currentPluginSystem = PluginSystem.none
      defer:
        self.plugins.currentPluginSystem = oldScriptContext

      for (context, commands) in json.fields.pairs:
        let loc = (line: commands.loc.line.int, column: commands.loc.column.int + 1)
        try:
          if (context.startsWith("<set-") or context.startsWith("<add-")) and context.endsWith(">"):
            let name = context[5..^2]
            var keys = newSeq[string]()
            let addLeaders = context.startsWith("<add-")

            if commands.kind == JString:
              keys = @[commands.getStr]
            elif commands.kind == JArray:
              keys = commands.jsonTo(seq[string]).catch:
                log lvlError, &"Invalid value for '{context}': {commands}. Expected string | string[]"
                continue

            if addLeaders:
              self.events.addKeyDefinitions(name, keys)
            else:
              self.events.setKeyDefinitions(name, keys)
            continue

          elif context.startsWith("-"):
            # e.g. "-vim.base": {...} -> remove commands in this context
            if commands.kind != JArray:
              log lvlError, &"Value has to be array for '{context}'"
              continue

            let actualContext = context[1..^1]
            for keys in commands.elems:
              if keys.kind == JString:
                self.removeCommandScript(actualContext, keys.getStr)
              else:
                log lvlError, &"Value has to be string in '{context}', but is {keys}"
            continue
        except CatchableError:
          log(lvlError, &"Invalid key definition in '{filename}:{loc.line}{loc.column}': {getCurrentExceptionMsg()}")

        if commands.kind != JObject:
          log lvlError, &"Invalid value for '{context}' in '{filename}', expected object, got {commands}"
          continue

        for (keys, command) in commands.fields.pairs:
          let loc = (filename: filename, line: command.loc.line.int, column: command.loc.column.int + 1)
          try:
            if command.kind == JObject:
              if command.hasKey("command"):
                let cmd = command["command"]
                var (name, args, ok) = cmd.parseCommand()
                if not ok:
                  log lvlError, &"Invalid command in keybinding settings '{filename}:{loc.line}:{loc.column}': {cmd}"
                else:
                  let description = command.fields.getOrDefault("description", newJexString("")).getStr
                  self.addCommandScript(context, keys, name, args, description, source = loc)
              else:
                let description = command.fields.getOrDefault("description", newJexString("")).getStr
                self.events.addCommandDescription(context, keys, description)

            else:
              let (name, args, ok) = command.parseCommand()
              if not ok:
                log lvlError, &"Invalid command in keybinding settings '{filename}:{loc.line}:{loc.column}': {command}"
              else:
                self.addCommandScript(context, keys, name, args, source = loc)

          except CatchableError:
            log(lvlError, &"Invalid command in '{filename}:{loc.line}{loc.column}': {getCurrentExceptionMsg()}")

    except CatchableError:
      log(lvlError, &"Failed to load keybindings from json: {getCurrentExceptionMsg()}\n{json.pretty}")

  proc preRender*(self: App, bounds: Rect) =
    if self.reloadThemeFromConfig:
      self.reloadThemeFromConfig = false
      asyncSpawn self.setTheme(self.config.runtime.getUiTheme())

  proc loadSettings*(self: App, key: string, filenames: seq[string], changedFiles: seq[string] = @[], name: string,
      loadFile: proc(self: App, context: string, path: string): Future[Option[string]] {.gcsafe, raises: [].}) {.async.} =

    var anyFilesChanged = changedFiles.len == 0
    if changedFiles.len > 0:
      for f in filenames:
        if f.splitPath.tail in changedFiles:
          anyFilesChanged = true
          break

    if not anyFilesChanged:
      return

    let futs = collect:
      for file in filenames:
        loadFile(self, "settings", file)

    let settings = allFinished(futs).await.mapIt(it.read)

    assert filenames.len == settings.len

    if key notin self.config.storeGroups:
      self.config.storeGroups[key] = @[]
    var deletedStores = self.config.storeGroups[key]
    var stores = newSeq[ConfigStore]()

    for i in 0..<filenames.len:
      if settings[i].isSome:
        let filename = filenames[i]
        log lvlInfo, &"Apply settings from {filename}, changed: {changedFiles}"
        var jsonex: JsonNodeEx = nil
        try:
          jsonex = settings[i].get.parseJsonex()
        except CatchableError:
          log(lvlError, &"Failed to load settings from {filename}: {getCurrentExceptionMsg()}")

        let name = filename.splitPath.tail

        if filename in self.config.stores:
          let store = self.config.stores[filename]
          if jsonex != nil and (changedFiles.len == 0 or name in changedFiles):
            store.setSettings(jsonex)
            store.originalText = settings[i].get
          stores.add(store)
          deletedStores.del(store)
        elif jsonex != nil:
          var name = name & "-" & filename.splitFile.name
          name = name.replace("-settings", "")
          let store = ConfigStore.new(name, filename, settings = jsonex)
          store.originalText = settings[i].get
          self.config.stores[filename] = store
          stores.add(store)

    for store in deletedStores:
      store.parent = nil
      store.setSettings(newJexObject())
      store.onConfigChanged.invoke("")

    for i in 1..stores.high:
      let child = stores[i]
      let parent = stores[i - 1]
      child.setParent(parent)

    if stores.len > 0:
      self.config.storeGroups[key] = stores
    else:
      self.config.storeGroups.del(key)

    self.config.reconnectGroups()

  proc loadSettingsFrom*(self: App, directory: string, changedFiles: seq[string] = @[], name: string,
      loadFile: proc(self: App, context: string, path: string): Future[Option[string]] {.gcsafe, raises: [].}) {.async.} =
    {.gcsafe.}:
      let filenames = @[
        &"{directory}/settings.json",
        &"{directory}/settings-{platformName}.json",
        &"{directory}/settings-{self.backend}.json",
        &"{directory}/settings-{platformName}-{self.backend}.json",
      ]
    await self.loadSettings(directory, filenames, changedFiles, name, loadFile)

  proc loadKeybindings*(self: App, directory: string,
      loadFile: proc(self: App, context: string, path: string): Future[Option[string]] {.gcsafe, raises: [].},
      changedFiles: seq[string] = @[]) {.async.} =
    var relevantFilesCHanged = changedFiles.len == 0
    for f in changedFiles:
      if f.contains("keybindings") and f.endsWith(".json"):
        relevantFilesCHanged = true
        break

    if not relevantFilesCHanged:
      return

    {.gcsafe.}:
      let filenames = [
        &"{directory}/keybindings.json",
        &"{directory}/keybindings-{platformName}.json",
        &"{directory}/keybindings-{self.backend}.json",
        &"{directory}/keybindings-{platformName}-{self.backend}.json",
      ]

    let settings = allFinished(
      loadFile(self, "keybindings", filenames[0]),
      loadFile(self, "keybindings", filenames[1]),
      loadFile(self, "keybindings", filenames[2]),
      loadFile(self, "keybindings", filenames[3]),
    ).await.mapIt(it.read)

    for i in 0..<filenames.len:
      if settings[i].isSome:
        try:
          log lvlInfo, &"Apply keybindings from {filenames[i]}"
          let json = settings[i].get.parseJsonex()
          self.loadKeybindingsFromJson(json, filenames[i])

        except CatchableError:
          log(lvlError, fmt"Failed to load keybindings from {filenames[i]}: {getCurrentExceptionMsg()}")

  proc loadConfigFileFrom(self: App, context: string, path: string):
      Future[Option[string]] {.async.} =
    try:
      let content = await self.vfs.read(path)
      log lvlInfo, &"Loaded {context} from '{path}'"
      return content.some
    except FileNotFoundError:
      return string.none
    except CatchableError:
      log(lvlError, fmt"Failed to load {context} from '{path}': {getCurrentExceptionMsg()}")

    return string.none

  proc loadConfigFrom*(self: App, root: string, name: string, changedFiles: seq[string] = @[]) {.async.} =
    log lvlInfo, &"Load settings and keybindings from '{root}' as '{name}'"
    await allFutures(
      self.loadSettingsFrom(root, changedFiles, name, loadConfigFileFrom),
      self.loadKeybindings(root, loadConfigFileFrom, changedFiles)
    )

  proc applySettingsFromAppOptions(self: App) =
    log lvlInfo, &"Apply settings provided through command line"
    for setting in self.appOptions.settings:
      let i = setting.find("=")
      if i == -1:
        log lvlError, &"Invalid setting '{setting}', expected 'path.to.setting=value'"
        continue

      let path = setting[0..<i]
      let value = setting[(i + 1)..^1].parseJson.catch:
        log lvlError, &"Failed to parse value as json for '{setting}': {getCurrentExceptionMsg()}"
        continue

      log lvlInfo, &"Set {setting}"
      self.config.runtime.set(path, value)

  proc applyFontSizeSetting(self: App) =
    let requestedSize = self.config.runtime.getUiFontSize()
    if requestedSize < 1:
      log lvlWarn, &"Invalid ui.font-size {requestedSize}; using 1"
    let configuredSize = max(1.0, requestedSize)
    if configuredSize != self.configuredFontSize:
      self.configuredFontSize = configuredSize
      self.loadedFontSize = configuredSize
      if self.backend != Backend.Terminal:
        self.platform.fontSize = configuredSize
      self.platform.requestRender(true)

  proc applyFontSettings(self: App) =
    self.applyFontSizeSetting()
    let runtimeConfig = self.config.runtime
    let fontRegular = runtimeConfig.getUiFontFamily()
    let fontBold = runtimeConfig.getUiFontFamilyBold()
    let fontItalic = runtimeConfig.getUiFontFamilyItalic()
    let fontBoldItalic = runtimeConfig.getUiFontFamilyBoldItalic()

    if fontRegular != self.fontRegular or
       fontBold != self.fontBold or
       fontItalic != self.fontItalic or
       fontBoldItalic != self.fontBoldItalic:
      log lvlInfo, &"Applying font settings: {fontRegular}, {fontBold}, {fontItalic}, {fontBoldItalic}"
      self.fontRegular = fontRegular
      self.fontBold = fontBold
      self.fontItalic = fontItalic
      self.fontBoldItalic = fontBoldItalic
      self.platform.setFont(self.fontRegular, self.fontBold, self.fontItalic, self.fontBoldItalic, self.fallbackFonts)

    let uiFontRegular = runtimeConfig.getUiUiFontFamily()
    let uiFontBold = runtimeConfig.getUiUiFontFamilyBold()
    let uiFontItalic = runtimeConfig.getUiUiFontFamilyItalic()
    let uiFontBoldItalic = runtimeConfig.getUiUiFontFamilyBoldItalic()
    if uiFontRegular != self.uiFontRegular or uiFontBold != self.uiFontBold or
        uiFontItalic != self.uiFontItalic or uiFontBoldItalic != self.uiFontBoldItalic:
      self.uiFontRegular = uiFontRegular
      self.uiFontBold = uiFontBold
      self.uiFontItalic = uiFontItalic
      self.uiFontBoldItalic = uiFontBoldItalic
      self.platform.setUiFont(uiFontRegular, uiFontBold, uiFontItalic, uiFontBoldItalic)

  proc runEarlyCommandsFromAppOptions(self: App) =
    log lvlInfo, &"Run early commands provided through command line"
    for command in self.appOptions.earlyCommands:
      let res = self.commands.executeCommand(command, record=false)
      log lvlInfo, &"'{command}' -> {res}"

  proc runLateCommandsFromAppOptions(self: App) =
    log lvlInfo, &"Run late commands provided through command line"
    for command in self.appOptions.lateCommands:
      let res = self.commands.executeCommand(command, record=false)
      log lvlInfo, &"'{command}' -> {res}"

  proc getEventHandler(self: App, context: string): EventHandler =
    if context notin self.eventHandlers:
      var eventHandler: EventHandler
      assignEventHandler(eventHandler, self.events.getEventHandlerConfig(context)):
        onAction:
          if self.commands.executeCommand(action & " " & arg, record=true).isSome:
            Handled
          else:
            Ignored
        onInput:
          Ignored

      self.eventHandlers[context] = eventHandler
      return eventHandler

    return self.eventHandlers[context]

  proc loadAppAndUserSettings(self: App) {.async: (raises: []).} =
    try:
      log lvlInfo, &"Load app and user settings"
      self.config.groups.add(appConfigDir)
      await self.loadConfigFrom(appConfigDir, "app")
      self.config.groups.add(homeConfigDir)
      await self.loadConfigFrom(homeConfigDir, "home")

      self.config.groups.add("extra-settings")
      let extraSettings = self.config.runtime.get("extra-settings", newSeq[string]())
      await self.loadSettings("extra-settings", extraSettings, @[], "extra-settings", loadConfigFileFrom)

      log lvlInfo, &"Finished loading app and user settings"
    except CatchableError as e:
      log lvlError, &"Failed to load app and user settings: {e.msg}"

  proc setupSessionAndWorkspace*(self: App) {.async.}

  proc setupConfigChangeHandlers(self: App) =
    discard self.config.runtime.onConfigChanged.subscribe proc(key: string) =
      if key == "" or key == "ui" or key == "ui.theme":
        let configuredTheme = self.config.runtime.getUiTheme()
        if configuredTheme != self.configuredTheme:
          self.configuredTheme = configuredTheme
          self.reloadThemeFromConfig = true
      if key == "" or key == "ui" or key.startsWith("ui.font-family") or
          key.startsWith("ui.ui-font-family") or key == "ui.font-size":
        self.applyFontSettings()
      if key == "" or key == "ui" or key == "ui.vsync":
        self.platform.setVsync(self.config.runtime.getUiVsync())
      if key == "" or key == "ui" or key == "ui.font-hinting":
        self.platform.setFontHinting(self.config.runtime.getUiFontHinting())

      if key == "" or key == "finder" or key == "finder.scoring":
        finderFuzzyMatchConfig.stateScores[StartMatch] =
           self.config.runtime.get("finder.scoring.start-match", finderFuzzyMatchConfig.stateScores[StartMatch])
        finderFuzzyMatchConfig.stateScores[LeadingCharDiff] =
           self.config.runtime.get("finder.scoring.leading-char-diff", finderFuzzyMatchConfig.stateScores[LeadingCharDiff])
        finderFuzzyMatchConfig.stateScores[CharDiff] =
           self.config.runtime.get("finder.scoring.char-diff", finderFuzzyMatchConfig.stateScores[CharDiff])
        finderFuzzyMatchConfig.stateScores[CharMatch] =
           self.config.runtime.get("finder.scoring.char-match", finderFuzzyMatchConfig.stateScores[CharMatch])
        finderFuzzyMatchConfig.stateScores[ConsecutiveMatch] =
           self.config.runtime.get("finder.scoring.consecutive-match", finderFuzzyMatchConfig.stateScores[ConsecutiveMatch])
        finderFuzzyMatchConfig.stateScores[LeadingCharMatch] =
           self.config.runtime.get("finder.scoring.leading-char-match", finderFuzzyMatchConfig.stateScores[LeadingCharMatch])
        finderFuzzyMatchConfig.stateScores[WordBoundryMatch] =
           self.config.runtime.get("finder.scoring.word-boundry-match", finderFuzzyMatchConfig.stateScores[WordBoundryMatch])
        finderFuzzyMatchConfig.stateScores[PatternOversize] =
           self.config.runtime.get("finder.scoring.pattern-oversize", finderFuzzyMatchConfig.stateScores[PatternOversize])
        finderFuzzyMatchConfig.stateScores[MatchPercentage] =
           self.config.runtime.get("finder.scoring.match-percentage", finderFuzzyMatchConfig.stateScores[MatchPercentage])
        finderFuzzyMatchConfig.stateScores[CaseMismatch] =
           self.config.runtime.get("finder.scoring.case-mismatch", finderFuzzyMatchConfig.stateScores[CaseMismatch])
        finderFuzzyMatchConfig.stateScores[UpperCaseMatch] =
           self.config.runtime.get("finder.scoring.upper-case-match", finderFuzzyMatchConfig.stateScores[UpperCaseMatch])
        finderFuzzyMatchConfig.matchPercentagePower =
           self.config.runtime.get("finder.scoring.match-percentage-power", finderFuzzyMatchConfig.matchPercentagePower)
        # finderFuzzyMatchConfig.ignoredChars =
        #    self.config.runtime.get("finder.scoring.ignored-chars", finderFuzzyMatchConfig.ignoredChars)
        finderFuzzyMatchConfig.maxRecursionLevel =
           self.config.runtime.get("finder.scoring.max-recursion-level", finderFuzzyMatchConfig.maxRecursionLevel)
        finderFuzzyMatchConfig.timeoutMs =
           self.config.runtime.get("finder.scoring.timeout-ms", finderFuzzyMatchConfig.timeoutMs)
        finderFuzzyMatchConfig.useDiff =
           self.config.runtime.get("finder.scoring.use-diff", finderFuzzyMatchConfig.useDiff)

  proc newApp*(backend: Backend, platform: Platform, services: Services, options = AppOptions()): Future[AppBase] {.async: (raises: []).} =
    let self = App()
    {.gcsafe.}:
      gApp = self
      self.platform = platform

      logger().addLogger AppLogger(app: self, fmtStr: "")

    log lvlInfo, fmt"Creating App with backend {backend} and options {options}"

    self.backend = backend
    self.statusBarOnTop = false
    self.appOptions = options
    self.services = services

    discard platform.onKeyPress.subscribe proc(event: auto): void {.gcsafe, raises: [].} = self.handleKeyPress(event.input, event.modifiers)
    discard platform.onKeyRelease.subscribe proc(event: auto): void {.gcsafe, raises: [].} = self.handleKeyRelease(event.input, event.modifiers)
    discard platform.onModifiersChanged.subscribe proc(event: auto): void {.gcsafe, raises: [].} = self.handleModsChanged(event.old, event.new)
    discard platform.onRune.subscribe proc(event: auto): void {.gcsafe, raises: [].} = self.handleRune(event.input, event.modifiers)
    discard platform.onDropFile.subscribe proc(event: auto): void {.gcsafe, raises: [].} = self.handleDropFile(event.path, event.content)
    discard platform.onCloseRequested.subscribe proc() {.gcsafe, raises: [].} = self.closeRequested = true

    self.timer = startTimer()
    self.frameTimer = startTimer()

    self.config = services.getServiceChecked(ConfigService)

    self.layout = services.getServiceChecked(LayoutService)
    self.editors = services.getServiceChecked(DocumentEditorService)
    self.session = services.getServiceChecked(SessionService)
    self.events = services.getServiceChecked(EventHandlerService)
    self.plugins = services.getServiceChecked(PluginService)
    self.registers = services.getServiceChecked(Registers)
    self.vfsService = services.getServiceChecked(VFSService)
    self.workspace = services.getServiceChecked(Workspace)
    self.commands = services.getServiceChecked(CommandService)
    self.commandLine = services.getServiceChecked(CommandLineService)
    self.toast = services.getServiceChecked(ToastService)
    self.themes = services.getServiceChecked(ThemeService)
    self.vfs = self.vfsService.vfs

    self.platform.lineDistance = 4

    self.fallbackFonts.add "app://fonts/Noto_Sans_Symbols_2/NotoSansSymbols2-Regular.ttf"
    self.fallbackFonts.add "app://fonts/NotoEmoji/NotoEmoji.otf"

    self.setupDefaultKeybindings()
    self.applyFontSizeSetting()
    self.applySettingsFromAppOptions()
    self.runEarlyCommandsFromAppOptions()

    # Load settings files
    await self.loadAppAndUserSettings()

    self.applySettingsFromAppOptions()
    self.applyFontSettings()
    self.runConfigCommands("startup-commands")

    self.platform.setVsync(self.config.runtime.getUiVsync())
    self.platform.setFontHinting(self.config.runtime.getUiFontHinting())
    self.configuredTheme = self.config.runtime.getUiTheme()
    await self.setTheme(self.configuredTheme)

    self.commands.defaultCommandHandler = proc(command: Option[string]): Option[string] =
      if command.isSome:
        self.defaultHandleCommand(command.get)
      else:
        string.none

    let closeUnusedDocumentsTimerS = self.config.runtime.getEditorCloseUnusedDocumentsTimer()
    self.closeUnusedDocumentsTask = startDelayed(closeUnusedDocumentsTimerS * 1000, repeat=true):
      self.closeUnusedDocuments()

    let showNextPossibleInputsDelay = self.config.runtime.getUiWhichKeyDelay()
    self.showNextPossibleInputsTask = startDelayedPaused(showNextPossibleInputsDelay, repeat=false):
      self.showNextPossibleInputs = self.nextPossibleInputs.len > 0
      if self.config.runtime.getUiWhichKeyShowWhenMod() and self.platform.currentModifiers != {}:
        self.showNextPossibleInputs = true
      self.platform.requestRender()

    if self.config.runtime.getEditorWatchTheme():
      discard self.vfs.watch("app://themes", proc(events: seq[PathEvent]) =
        for e in events:
          case e.action
          of Modify:
            if "app://themes" // e.name == self.themes.theme.path:
              asyncSpawn self.setTheme(self.themes.theme.path, force = true)

          else:
            discard
      )

    if self.config.runtime.getEditorWatchAppConfig():
      log lvlInfo, &"Watch app config files: {appConfigDir}"
      discard self.vfs.watch(appConfigDir, proc(events: seq[PathEvent]) =
        let changedFiles = events.mapIt(it.name)
        asyncSpawn self.loadConfigFrom(appConfigDir, "app", changedFiles)
      )

    if not self.appOptions.skipUserSettings and self.config.runtime.getEditorWatchUserConfig():
      log lvlInfo, &"Watch user config files: {homeConfigDir}"
      discard self.vfs.watch(homeConfigDir, proc(events: seq[PathEvent]) =
        let changedFiles = events.mapIt(it.name)
        asyncSpawn self.loadConfigFrom(homeConfigDir, "home", changedFiles)
      )

    self.setupConfigChangeHandlers()
    self.runLateCommandsFromAppOptions()

    try:
      await self.setupSessionAndWorkspace()
    except CatchableError as e:
      log lvlError, "Failed to set up session and workspace: ", e.msg

    let eventBus = getServices().getServiceChecked(EventService)
    eventBus.emit(&"app/initialized", "")
    return self

  proc setupSessionAndWorkspace*(self: App) {.async.} =
    log lvlInfo, &"Setup session and workspace"
    if self.appOptions.fileToOpen.getSome(file):
      self.appOptions.fileToOpen = os.absolutePath(file).normalizePathUnix.some

    if not self.appOptions.dontRestoreConfig:
      if self.appOptions.sessionOverride.getSome(session):
        self.sessionFile = os.absolutePath(session).normalizePathUnix
      elif self.appOptions.fileToOpen.getSome(path):
        let kind = self.vfs.getFileKind(path).await
        if kind.isSome:
          case kind.get
          of FileKind.File:
            # Don't restore a session when opening a specific file.
            discard
          of FileKind.Directory:
            log lvlInfo, &"Set current dir: '{path}'"
            setCurrentDir(path)
            if fileExists(path // defaultSessionName):
              self.sessionFile = path // defaultSessionName

      elif self.appOptions.restoreLastSession:
        let lastSessions = await self.session.getRecentSessions()
        if lastSessions.len == 0:
          log lvlError, &"Failed to restore last session: No last session found."
        else:
          self.sessionFile = lastSessions.last

      elif fileExists(defaultSessionName):
        self.sessionFile = os.absolutePath(defaultSessionName).normalizePathUnix

      if self.sessionFile != "":
        await self.loadSession()
      else:
        log lvlInfo, &"Don't restore session file."

        # Open current working dir as local workspace if no workspace exists yet
        if self.workspace.path == "":
          log lvlInfo, "No workspace open yet, opening current working directory as local workspace"
          self.workspace.addWorkspaceFolder(getCurrentDir().normalizePathUnix)
          self.config.groups.add(workspaceConfigDir)
          await self.loadConfigFrom(workspaceConfigDir, "workspace")

        if self.config.runtime.getEditorWatchWorkspaceConfig():
          log lvlInfo, &"Watch workspace config files: {workspaceConfigDir}"
          discard self.vfs.watch(workspaceConfigDir, proc(events: seq[PathEvent]) =
            let changedFiles = events.mapIt(it.name)
            asyncSpawn self.loadConfigFrom(workspaceConfigDir, "workspace", changedFiles)
          )

        if self.appOptions.fileToOpen.getSome(path):
          try:
            let kind = self.vfs.getFileKind(path).await
            if kind.isNone or kind.get == FileKind.File:
              let editor = self.layout.openFile(path)
              if editor.getSome(editor) and self.appOptions.locationLine.getSome(ln) and self.appOptions.locationColumn.getSome(col):
                if editor.getTextEditorComponent().getSome(te):
                  te.targetSelection = point(ln - 1, col - 1).toRange
                  te.centerCursor(point(ln - 1, col - 1))
            elif kind.isSome and kind.get == FileKind.Directory:
              self.exploreFiles(path)
          except CatchableError as e:
            log lvlError, &"Failed to open file '{path}': {e.msg}"

    else:
      # Open current working dir as local workspace if no workspace exists yet
      if self.workspace.path == "":
        log lvlInfo, "No workspace open yet, opening current working directory as local workspace"
        self.workspace.addWorkspaceFolder(getCurrentDir().normalizePathUnix)
        self.config.groups.add(workspaceConfigDir)
        await self.loadConfigFrom(workspaceConfigDir, "workspace")

        if self.config.runtime.getEditorWatchWorkspaceConfig():
          log lvlInfo, &"Watch workspace config files: {workspaceConfigDir}"
          discard self.vfs.watch(workspaceConfigDir, proc(events: seq[PathEvent]) =
            let changedFiles = events.mapIt(it.name)
            asyncSpawn self.loadConfigFrom(workspaceConfigDir, "workspace", changedFiles)
          )

      if self.appOptions.fileToOpen.getSome(path):
        try:
          let kind = self.vfs.getFileKind(path).await
          if kind.isNone or kind.get == FileKind.File:
            let editor = self.layout.openFile(path)
            if editor.getSome(editor) and self.appOptions.locationLine.getSome(ln) and self.appOptions.locationColumn.getSome(col):
              if editor.getTextEditorComponent().getSome(te):
                te.targetSelection = point(ln - 1, col - 1).toRange
                te.centerCursor(point(ln - 1, col - 1))
          elif kind.isSome and kind.get == FileKind.Directory:
            self.exploreFiles(path)
        except CatchableError as e:
          log lvlError, &"Failed to open file '{path}': {e.msg}"

  proc appLoadPlugins(self: AppBase) =
    let self = self.App
    if not self.appOptions.disableWasmPlugins:
      self.plugins.loadPlugins()

  proc saveAppState*(self: App)
  proc printStatistics*(self: App)

  proc finishAppShutdown(self: AppBase) =
    let self = self.App
    for popup in self.layout.popups:
      popup.close()

    let editors = collect(for e in self.editors.allEditors: e)
    for editor in editors:
      editor.deinit()

    for document in self.editors.documents:
      document.deinit()

    self[] = default(typeof(self[]))

  proc appShutdown(self: AppBase): Future[void] {.async: (raises: []).} =
    let app = self.App
    for task in [app.closeUnusedDocumentsTask, app.showNextPossibleInputsTask,
                 app.clearInputHistoryTask, app.insertInputTask]:
      if task != nil:
        task.deinit()

    if app.config.runtime.getEditorPrintStatisticsOnShutdown():
      app.printStatistics()
    app.saveAppState()
    if app.pendingStateSave != nil:
      await app.pendingStateSave
    self.finishAppShutdown()

  proc handleLog(self: App, level: Level, args: openArray[string]) =
    if level == lvlError:
      let str = substituteLog("", level, args)
      self.toast.showToast("Error", str, "error")

  proc reapplyConfigKeybindingsAsync(self: App, app: bool = false, home: bool = false, workspace: bool = false)
      {.async.} =
    log lvlInfo, &"reapplyConfigKeybindingsAsync app={app}, home={home}, workspace={workspace}"
    if app:
      await self.loadKeybindings(appConfigDir, loadConfigFileFrom)
    if not self.appOptions.skipUserSettings and home:
      await self.loadKeybindings(homeConfigDir, loadConfigFileFrom)
    if workspace and self.workspace.path != "":
      await self.loadKeybindings(workspaceConfigDir, loadConfigFileFrom)

  proc reapplyConfigKeybindings*(self: App, app: bool = false, home: bool = false, workspace: bool = false, wait: bool = false) =
    if wait:
      try:
        waitFor self.reapplyConfigKeybindingsAsync(app, home, workspace)
      except:
        discard
    else:
      asyncSpawn self.reapplyConfigKeybindingsAsync(app, home, workspace)

  proc loadSession*(self: App, path: string) =
    self.sessionFile = path
    asyncSpawn self.loadSession()

  proc runExternalCommand*(self: App, command: string, args: seq[string] = @[], workingDir: string = "") =
    proc handleOutput(line: string) {.gcsafe.} =
      {.gcsafe.}:
        log lvlInfo, &"[{command}] {line}"
    proc handleError(line: string) {.gcsafe.} =
      {.gcsafe.}:
        log lvlError, &"[{command}] {line}"
    asyncSpawn runProcessAsyncCallback(command, args, workingDir, handleOutput, handleError)

  proc disableLogFrameTime*(self: App, disable: bool) =
    self.disableLogFrameTime = disable

  proc enableDebugPrintAsyncAwaitStackTrace*(self: App, enable: bool) =
    when defined(debugAsyncAwaitMacro):
      debugPrintAsyncAwaitStackTrace = enable

  # proc setLocationListFromCurrentPopup*(self: App) =
  #   if self.layout.popups.len == 0:
  #     return

  #   let popup = self.layout.popups[self.layout.popups.high]
  #   if not (popup of SelectorPopup):
  #     log lvlError, &"Not a selector popup"
  #     return

  #   let selector = popup.SelectorPopup
  #   if selector.textEditor.isNil or selector.finder.isNil or selector.finder.filteredItems.isNone:
  #     return

  #   let list = selector.finder.filteredItems.get
  #   var items = newSeqOfCap[FinderItem](list.len)
  #   for i in 0..<list.len:
  #     items.add list[i]

  #   self.setLocationList(items, selector.previewer.clone())

  proc toggleShowDrawnNodes*(self: App) =
    self.platform.showDrawnNodes = not self.platform.showDrawnNodes

  proc captureAppState(self: App): EditorState =
    var state = EditorState()
    state.fontSize = self.loadedFontSize.float32
    state.settingsFontSize = self.configuredFontSize.float32
    if self.themes.theme != nil:
      state.theme = self.themes.theme.path

    if self.backend == Backend.Terminal:
      state.lineDistance = self.loadedLineDistance
    else:
      state.lineDistance = self.platform.lineDistance

    state.fontRegular = self.fontRegular
    state.fontBold = self.fontBold
    state.fontItalic = self.fontItalic
    state.fontBoldItalic = self.fontBoldItalic
    state.fallbackFonts = self.fallbackFonts

    state.sessionData = self.session.saveSession()

    # Save open workspace folders
    state.workspaceFolder = OpenWorkspace(
      name: self.workspace.name,
      settings: self.workspace.settings
    )

    return state

  proc saveAppStateAsync(self: App, previous: Future[void].Raising([]), path: string, addRecent: bool): Future[void] {.async: (raises: []).} =
    if previous != nil:
      await previous
    let eventBus = getServices().getServiceChecked(EventService)
    eventBus.emit("app/shutdown", "")
    await saveUnsavedForShutdown()
    let state = self.captureAppState()
    if path != "":
      try:
        await self.vfs.write(path, state.toJson.pretty)
      except IOError as e:
        log lvlError, &"Failed to save app state: {e.msg}\n{e.getStackTrace()}"
    if addRecent:
      await self.addSessionToRecentSessions(path)

  proc queueAppStateSave(self: App, addRecent = false) =
    self.pendingStateSave = self.saveAppStateAsync(self.pendingStateSave, self.sessionFile, addRecent)

  proc saveAppState*(self: App) =
    self.queueAppStateSave()

  proc requestRender*(self: App, redrawEverything: bool = false) =
    self.platform.requestRender(redrawEverything)

  proc prompt(self: App, choices: seq[string], title: string = ""): Future[Option[string]] =
    defer:
      self.platform.requestRender()

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      var items = newSeq[FinderItem]()
      for choice in choices:
        items.add FinderItem(
          displayName: choice,
        )

      return items

    let source = newSyncDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    var popup = newSelectorPopup("prompt".some, finder.some, Previewer.none)
    popup.title = title
    popup.scale.x = 0.5
    popup.scale.y = 0.5

    var fut = newFuture[Option[string]]("App.prompt")

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      fut.complete(item.displayName.some)
      return true

    popup.handleCanceled = proc() =
      fut.complete(string.none)

    self.layout.pushPopup popup

    return fut

  proc quit*(self: App) =
    let unsavedChanges = self.editors.anyUnsavedChanges()
    if self.config.runtime.getEditorPromptBeforeQuit() or unsavedChanges:
      var title = "Quit?"
      if unsavedChanges:
        title.add " (unsaved changes)"
      self.prompt(@["Quit", "Cancel"], title).thenIt:
        if it == "Quit".some:
          self.closeRequested = true
    else:
      self.closeRequested = true

  proc quitImmediately*(self: App, exitCode: int = 0) =
    let unsavedChanges = self.editors.anyUnsavedChanges()
    if self.config.runtime.getEditorPromptBeforeQuit() or unsavedChanges:
      var title = "Quit?"
      if unsavedChanges:
        title.add " (unsaved changes)"
      self.prompt(@["Quit", "Cancel"], title).thenIt:
        if it == "Quit".some:
          quit(exitCode)
    else:
      quit(exitCode)

  proc help*(self: App, about: string = "") =
    let textDocument = self.editors.openDocument("app://docs/getting_started.md").getOr:
      log lvlError, &"[help] File not found"
      return
    discard self.layout.createAndAddView(textDocument)

  proc changeFontSize*(self: App, amount: float32) =
    self.loadedFontSize = max(1.0, self.loadedFontSize + amount.float)
    if self.backend != Backend.Terminal:
      self.platform.fontSize = self.loadedFontSize
    log lvlInfo, fmt"current font size: {self.loadedFontSize}"
    self.toast.showToast("Info", &"Font Size: {self.loadedFontSize}", "info")
    self.platform.requestRender(true)

  proc changeFontScale*(self: App, amount: float32) =
    self.platform.nui.fontScale = max(0.1'f32, self.platform.nui.fontScale + amount)
    self.toast.showToast("Info", &"Font Scale: {self.platform.nui.fontScale}", "info")
    self.platform.requestRender(true)

  proc changeLineDistance*(self: App, amount: float32) =
    self.platform.lineDistance = self.platform.lineDistance + amount.float
    self.toast.showToast("Info", &"Line Distance: {self.platform.lineDistance}", "info")
    self.platform.requestRender(true)

  proc toggleStatusBarLocation*(self: App) =
    self.statusBarOnTop = not self.statusBarOnTop
    self.platform.requestRender(true)

  proc logs*(self: App, slot: string = "") =
    let textDocument = self.editors.openDocument("app://logs/messages.log").getOr:
      log lvlError, &"[help] File not found"
      return
    discard self.layout.createAndAddView(textDocument, slot)

  proc toggleConsoleLogger*(self: App) =
    {.gcsafe.}:
      logger().toggleConsoleLogger()

  proc closeUnusedDocuments*(self: App) =
    for document in self.editors.documents:
      if document.usage != "":
        continue

      let editors = self.editors.getEditorsForDocument(document)
      if editors.len > 0:
        continue

      discard self.layout.tryCloseDocument(document, true)

      # Only close one document on each iteration so we don't create spikes
      break

  proc writeFile*(self: App, path: string = "") =
    defer:
      self.platform.requestRender()

    if self.getActiveEditor().getSome(editor) and editor.currentDocument.isNotNil:
      try:
        discard editor.currentDocument.save(path)
      except CatchableError:
        log(lvlError, fmt"Failed to write file '{path}': {getCurrentExceptionMsg()}")
        log(lvlError, getCurrentException().getStackTrace())

  proc loadFile*(self: App, path: string = "") =
    defer:
      self.platform.requestRender()

    if self.getActiveEditor().getSome(editor) and editor.currentDocument.isNotNil:
      try:
        editor.currentDocument.load(path)
      except CatchableError:
        log(lvlError, fmt"Failed to load file '{path}': {getCurrentExceptionMsg()}")
        log(lvlError, getCurrentException().getStackTrace())

  proc loadTheme*(self: App, name: string, force: bool = false) =
    asyncSpawn self.setTheme(fmt"app://themes/{name}.json", force)

  proc loadSessionAsync(self: App, session: string, close: bool) {.async.} =
    try:
      let path = self.vfs.localize(session)
      let exe = paramStr(0)
      log lvlInfo, &"loadSessionAsync '{path}', close = {close}, exe = '{exe}'"
      var (args, workingDir) = if path.endsWith(sessionExtension):
        (@["--session=" & path], path.splitPath.head)
      else:
        (@[path], path)

      var customCommand = ""
      var customArgsRaw = newSeq[JsonNodeEx]()
      if self.backend == Terminal and self.config.runtime.getEditorOpenSessionUseMultiplexer():
        let multiplexers = self.config.runtime.get("editor.open-session", newJexObject())
        if multiplexers != nil and multiplexers.kind == JObject:
          try:
            for key, value in multiplexers.fields.pairs:
              if value.kind == JObject and value.hasKey("env"):
                let envName = value["env"]
                if envName.kind == JString and existsEnv(envName.getStr):
                  customCommand = self.config.runtime.get(&"editor.open-session.{key}.command", "")
                  customArgsRaw = self.config.runtime.get(&"editor.open-session.{key}.args", newSeq[JsonNodeEx]())
                  break
          except:
            log lvlError, &"Invalid config 'editor.open-session': {getCurrentExceptionMsg()}"

      if customCommand.len == 0:
        customCommand = self.config.runtime.getEditorOpenSessionCommand().get("")
        customArgsRaw = self.config.runtime.getEditorOpenSessionArgs().get(@[])

      if customCommand.len > 0:
        var customArgs = newSeq[string]()
        for arg in customArgsRaw:
          if arg.kind == JString:
            customArgs.add arg.getStr
          elif arg.kind == JArray and arg.elems.len == 1 and arg.elems[0].kind == JString:
            case arg[0].getStr
            of "exe":
              customArgs.add exe
            of "args":
              customArgs.add args

        log lvlInfo, &"Open session using '{customCommand} {customArgs}'"
        discard startProcess(customCommand, args = customArgs, workingDir = workingDir, options = {poDontInheritHandles, poUsePath})

      else:
        log lvlInfo, &"Open session using '{exe} {args}'"
        discard startProcess(exe, args = args, workingDir = workingDir, options = {poDontInheritHandles, poUsePath})
      if close:
        self.quit()
    except:
      log lvlError, &"Failed to load session '{session}': {getCurrentExceptionMsg()}"

  proc openSession*(self: App, newWindow: bool = false, root: string = "home://", preview: bool = true, scaleX: float = 0.9, scaleY: float = 0.8, previewScale: float = 0.4) =
    proc getItems(): Future[ItemList] {.gcsafe, async: (raises: []).} =
      let sessions = await self.vfs.findFiles(root, r".nev-session$", options = FindFilesOptions(maxDepth: 2))
      var items = newSeq[FinderItem]()

      for file in sessions:
        items.add FinderItem(
          displayName: file,
          data: root // file,
        )

      return newItemList(items)

    let source = newAsyncCallbackDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    let previewer = if preview:
      newFilePreviewer(self.vfsService.vfs, self.services, reuseExistingDocuments = false).some
    else:
      Previewer.none

    var popup = newSelectorPopup("sessions".some, finder.some, previewer)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      asyncSpawn self.loadSessionAsync(item.data, not newWindow)
      return true

    self.layout.pushPopup popup

  proc openRecentSession*(self: App, preview: bool = true, scaleX: float = 0.9, scaleY: float = 0.8, previewScale: float = 0.4) =
    proc getItems(): Future[ItemList] {.gcsafe, async: (raises: []).} =
      var items = newSeq[FinderItem]()

      try:
        let lastSessions = await self.session.getRecentSessions()
        for i in countdown(lastSessions.high, 0):
          let session = lastSessions[i]
          items.add FinderItem(
            displayName: session,
            data: session,
          )

      except:
        log lvlError, &"Failed to restore last session: {getCurrentExceptionMsg()}"

      return newItemList(items)

    let source = newAsyncCallbackDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    let previewer = if preview:
      newFilePreviewer(self.vfsService.vfs, self.services, reuseExistingDocuments = false).some
    else:
      Previewer.none

    var popup = newSelectorPopup("recent-sessions".some, finder.some, previewer)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      asyncSpawn self.loadSessionAsync(item.data, true)
      return true

    popup.addCustomCommand "open-session-new-window", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        asyncSpawn self.loadSessionAsync(item.data, false)
        self.layout.popPopup(popup)
      return true

    self.layout.pushPopup popup

  proc chooseTheme*(self: App) =
    defer:
      self.platform.requestRender()

    let originalTheme = self.themes.theme.path

    proc getItems(): Future[ItemList] {.gcsafe, async: (raises: []).} =
      var items = newSeq[FinderItem]()
      let themesDir = "app://themes"
      try:
        let files = self.vfs.getDirectoryListingRec(Globs(), themesDir).await
        for file in files:
          if file.endsWith(".json"):
            let (relativeDirectory, name, _) = file.splitFile
            items.add FinderItem(
              displayName: name,
              data: file,
              details: @[relativeDirectory],
            )
      except:
        discard

      return newItemList(items)

    let source = newAsyncCallbackDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    var popup = newSelectorPopup("theme".some, finder.some)
    popup.scale.x = 0.35

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      if theme.loadFromFile(self.vfs, item.data).waitFor.getSome(theme):
        self.themes.setTheme(theme)
        self.platform.requestRender(true)

        return true

    popup.handleItemSelected = proc(item: FinderItem) =
      if theme.loadFromFile(self.vfs, item.data).waitFor.getSome(theme):
        self.themes.setTheme(theme)
        self.platform.requestRender(true)

    popup.handleCanceled = proc() =
      if theme.loadFromFile(self.vfs, originalTheme).waitFor.getSome(theme):
        self.themes.setTheme(theme)
        self.platform.requestRender(true)

    self.layout.pushPopup popup

  proc crash*(self: App, message: string = "") =
    ## This command will cause the editor to crash by failing an assertion.
    assert false, message

  proc crash2*(self: App) =
    ## This command will cause the editor to crash by accessing a nil reference.
    var app: App = nil
    echo app.commands.executeCommand("crash")

  proc createFile*(self: App, path: string) =
    let fullPath = if path.isVfsPath:
      path
    elif path.isAbsolute:
      path.normalizeNativePath
    else:
      path.absolutePath.catch().valueOr(path).normalizePathUnix

    log lvlInfo, fmt"createFile: '{fullPath}'"

    let document = self.editors.openDocument(fullPath, load=false).getOr:
      log(lvlError, fmt"Failed to create file {path}")
      return

    discard self.layout.createAndAddView(document)

  type
    WorkspaceFilesDataSource* = ref object of DataSource
      workspace: Workspace
      onWorkspaceFileCacheUpdatedHandle: Option[Id]

  proc handleCachedFilesUpdated(self: WorkspaceFilesDataSource) =
    if self.workspace.cachedFiles.isSome:
      self.onItemsChanged.invoke(self.workspace.cachedFiles.get)

  proc workspaceFilesDataSourceClose(self: DataSource) =
    let self = self.WorkspaceFilesDataSource
    if self.onWorkspaceFileCacheUpdatedHandle.getSome(handle):
      self.workspace.onCachedFilesUpdated.unsubscribe(handle)
    self.onWorkspaceFileCacheUpdatedHandle = Id.none

  proc workspaceFilesDataSourceSetQuery(self: DataSource, query: string) =
    let self = self.WorkspaceFilesDataSource
    if self.onWorkspaceFileCacheUpdatedHandle.isSome:
      return

    self.handleCachedFilesUpdated()
    self.workspace.recomputeFileCache()

    self.onWorkspaceFileCacheUpdatedHandle = some(self.workspace.onCachedFilesUpdated.subscribe () => self.handleCachedFilesUpdated())

  proc newWorkspaceFilesDataSource(workspace: Workspace): WorkspaceFilesDataSource =
    new result
    result.workspace = workspace
    result.closeImpl = workspaceFilesDataSourceClose
    result.setQueryImpl = workspaceFilesDataSourceSetQuery

  proc recomputeWorkspaceCache*(self: App) =
    self.workspace.recomputeFileCache()

  proc reloadWorkspaceIgnore*(self: App) =
    self.workspace.loadDefaultIgnoreFile()
    self.workspace.recomputeFileCache()

  proc browseKeybinds*(self: App, preview: bool = true, scaleX: float = 0.9, scaleY: float = 0.8, previewScale: float = 0.4, slot: string = "") =
    defer:
      self.platform.requestRender()

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      var items = newSeq[FinderItem]()
      for (context, c) in self.events.eventHandlerConfigs.pairs:
        if not c.commands.contains(""):
          continue
        for (keys, commandInfo) in c.commands[""].pairs:
          var name = commandInfo.command

          let key = context & keys
          self.events.commandDescriptions.withValue(key, val):
            name = val[]

          items.add(FinderItem(
            displayName: name,
            filterText: name & " |" & keys & "|" & commandInfo.command,
            details: @[keys, context, commandInfo.command, commandInfo.source.filename],
            data: $ %*{
              "path": commandInfo.source.filename,
              "line": commandInfo.source.line - 1,
              "column": commandInfo.source.column - 1,
            },
          ))

      return items

    let previewer = if preview:
      newFilePreviewer(self.vfsService.vfs, self.services, reuseExistingDocuments = false).some
    else:
      Previewer.none

    let source = newSyncDataSource(getItems)
    let finder = newFinder(source, filterAndSort=true)
    var popup = newSelectorPopup("file".some, finder.some, previewer)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
        log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
          fmt"Expected path or json object with path property {item}"
        return

      var targetSelection = location.mapIt(it.toSelection)
      if popup.getPreviewSelection().getSome(selection):
        targetSelection = selection.some

      let editor = self.layout.openFile(path)
      if editor.getSome(editor) and targetSelection.isSome and editor.getTextEditorComponent().getSome(te):
        te.targetSelection = targetSelection.get.toRange
        te.centerCursor(targetSelection.get.last.toPoint)
      return true

    self.layout.pushPopup popup, slot

  proc browseSettings*(self: App, includeActiveEditor: bool = false, scaleX: float = 0.8, scaleY: float = 0.8, previewScale: float = 0.5, slot: string = "") =
    defer:
      self.platform.requestRender()

    let dataPreviewer = newDataPreviewer(language="javascript".some)

    var state: ref tuple[
      index: int,
      stores: seq[ConfigStore],
      merged: bool,
      targetEditor: DocumentEditor,
      changedEventSource: ConfigStore,
      changedHandle: Id]
    new(state)
    state.merged = true

    if includeActiveEditor and self.getActiveEditor().getSome(editor):
      state.targetEditor = editor
      for s in editor.config.parentStores:
        state.stores.add(s)
    else:
      for s in self.config.runtime.parentStores:
        state.stores.add(s)

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      proc printUserData(node: JsonNodeEx): string =
        let sourceStore = self.config.getStoreForId(node.userData)
        if sourceStore != nil:
          return sourceStore.name

      let store = state.stores[state.index]
      let settings = if state.merged:
        store.mergedSettings
      else:
        store.settings

      let data = if state.merged or store.originalText.len == 0:
        settings.pretty(printUserData = printUserData)
      else:
        store.originalText

      let details = if state.merged:
        @[store.name & " merged", store.filename]
      else:
        @[store.name & " raw", store.filename]

      var items = newSeq[FinderItem]()
      items.add FinderItem(
        displayName: "",
        data: data,
        details: details,
      )

      for (key, value) in settings.getAllKeys():
        let sourceStore = self.config.getStoreForId(value.userData)
        let desc = self.config.getSettingDescription(key)
        var data = ""
        if desc.getSome(desc):
          data.add desc.docs.split("\n").mapIt("// " & it).join("\n")
          data.add "\n"
          if desc.typeName != "":
            data.add "// Type: "
            data.add desc.typeName
            data.add "\n"
        data.add value.pretty(printUserData = printUserData)

        let details = if sourceStore != nil:
          @[sourceStore.filename, sourceStore.detail]
        else:
          @[store.filename, store.detail]
        items.add FinderItem(
          displayName: key,
          data: data,
          details: details,
        )

      return items

    let source = newSyncDataSource(getItems)
    let finder = newFinder(source, filterAndSort=true)
    var popup = newSelectorPopup("settings".some, finder.some, dataPreviewer.Previewer.some)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale
    popup.previewEditor.config.set("editor.text.context-lines", false)

    # todo: remove the listener when closed
    proc updateListener() =
      if state.changedEventSource != nil:
        state.changedEventSource.onConfigChanged.unsubscribe(state.changedHandle)
        state.changedEventSource = nil

      state.changedEventSource = state.stores[state.index]
      state.changedHandle = state.changedEventSource.onConfigChanged.subscribe proc(key: string) =
        if popup.previewEditor == nil:
          return
        if popup.focusPreview:
          return
        source.retrigger()

    updateListener()

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      return true

    var prefixOverlayId: Option[int]

    popup.handleItemSelected = proc(item: FinderItem) =
      let store = state.stores[state.index]
      let path = if item.displayName.len == 0 and not state.merged and store.originalText.len > 0:
        store.filename
      elif item.displayName.len > 0:
        "settings://" // store.name // item.displayName.replace('.', '/')
      else:
        "settings://" // store.name
      dataPreviewer.setPath(path)

      var prefix = ""
      if store.detail != "":
        prefix.add "(" & store.detail & ") "
      prefix.add if state.merged: "(merged) " else: "(raw) "
      prefix.add store.filename
      prefix.add "."
      let decos = popup.textEditor.getDecorationComponent().get
      if prefixOverlayId.isNone:
        prefixOverlayId = decos.allocateOverlayId()
      if prefixOverlayId.isSome:
        let overlays = @[
          (point(0, 0).toRange, prefix, "comment", Bias.Left, 0'i64, OverlayRenderLocation.Inline).OverlayDef]
        decos.addOverlays(prefixOverlayId.get, replace = true, overlays)

    popup.addCustomCommand "reload-store", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let store = state.stores[state.index]
      self.vfs.read(store.filename).thenItOrElse:
        if popup.textEditor.isNil:
          return

        try:
          let content = it
          let jsonex = content.parseJsonex()
          store.setSettings(jsonex)
        except Exception as e:
          log lvlError, &"Failed to reload settings store '{store.name}': {e.msg}"
      do:
        let e = err
        log lvlError, &"Failed to reload settings store '{store.name}': {e.msg}"

      return true

    popup.addCustomCommand "show-preview-editor-settings", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.previewEditor.isNil:
        return false
      state.targetEditor = popup.previewEditor
      state.stores.setLen(0)
      for s in popup.previewEditor.config.parentStores:
        state.stores.add(s)
      state.index = 0
      updateListener()
      source.retrigger()
      return true

    popup.addCustomCommand "toggle-merged", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false
      state.merged = not state.merged
      source.retrigger()
      return true

    popup.addCustomCommand "prev-store", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false
      dec state.index
      if state.index < 0:
        state.index = state.stores.high
      updateListener()
      source.retrigger()
      return true

    popup.addCustomCommand "next-store", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false
      inc state.index
      if state.index >= state.stores.len:
        state.index = 0
      updateListener()
      source.retrigger()
      return true

    popup.addCustomCommand "toggle-flag", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let store = state.stores[state.index]
      let key = item.displayName
      let value = store.get(key, JsonNodeEx)
      if value != nil and value.kind == JBool:
        store.set(key, not value.getBool())

        if state.targetEditor != nil:
          state.targetEditor.markDirty()
        for editor in self.editors.allEditors:
          editor.markDirty()
      else:
        log lvlError, &"Failed to toggle setting '{key}', not a bool"

      return true

    popup.addCustomCommand "update-setting", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let store = state.stores[state.index]
      let key = item.displayName
      let value = $popup.previewEditor.currentDocument.getTextComponent().get.content
      try:
        let valueJson = value.parseJsonEx
        store.set(key, valueJson)

        if state.targetEditor != nil:
          state.targetEditor.markDirty()
        for editor in self.editors.allEditors:
          editor.markDirty()
        return true
      except Exception as e:
        log lvlError, &"Failed to update setting '{key}' to '{value}': {e.msg}"
        return true

    popup.addCustomCommand "delete-setting", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let store = state.stores[state.index]
      let key = item.displayName
      store.clear(key)

      if state.targetEditor != nil:
        state.targetEditor.markDirty()
      for editor in self.editors.allEditors:
        editor.markDirty()
      return true

    self.layout.pushPopup popup, slot

  proc chooseFile*(self: App, preview: bool = true, scaleX: float = 0.8, scaleY: float = 0.8, previewScale: float = 0.5, slot: string = "") =
    ## Opens a file dialog which shows all files in the currently open workspaces
    ## Press <ENTER> to select a file
    ## Press <ESCAPE> to close the dialogue

    defer:
      self.platform.requestRender()

    let previewer = if preview:
      newFilePreviewer(self.vfsService.vfs, self.services).some
    else:
      Previewer.none

    let finder = newFinder(newWorkspaceFilesDataSource(self.workspace), filterAndSort=true)
    var popup = newSelectorPopup("file".some, finder.some, previewer)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      discard self.layout.openFile(item.data)
      return true

    popup.addCustomCommand "open-in-slot", proc(popup: SelectorPopup, args: JsonNode): bool =
      let item = popup.getSelectedItem().getOr:
        return true

      self.commandLine.openCommandLine "", "slot: ", proc(path: Option[string]): Option[string] =
        if path.getSome(path):
          discard self.layout.openFile(item.data, path)
      return true

    self.layout.pushPopup popup, slot

  proc chooseOpenDocument*(self: App, slot: string = "") =
    defer:
      self.platform.requestRender()

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      var items = newSeq[FinderItem]()
      for document in self.editors.documents:
        if document == self.commandLine.commandLineEditor.currentDocument:
          continue

        let path = document.filename
        let isDirty = not document.requiresLoad and document.lastSavedRevision != document.revision
        let dirtyMarker = if isDirty: "*" else: " "
        let (directory, name) = path.splitPath
        let relativeDirectory = self.workspace.getRelativePathSync(directory).get(directory)

        items.add FinderItem(
          displayName: dirtyMarker & name,
          filterText: name,
          data: path,
          details: @[document.usage, relativeDirectory],
        )

      return items

    let source = newSyncDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    var popup = newSelectorPopup("open".some, finder.some)
    popup.scale.x = 0.35

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      if self.editors.getDocumentByPath(item.data).getSome(document):
        discard self.layout.createAndAddView(document)
      else:
        log lvlError, fmt"Failed to open location {item}"

      return true

    popup.addCustomCommand "close-selected", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      if popup.getSelectedItem().getSome(item):
        if self.editors.getDocumentByPath(item.data).getSome(document):
          discard self.layout.tryCloseDocument(document, force=true)
          source.retrigger()

      return true

    self.layout.pushPopup popup, slot

  proc showPlugins*(self: App, scaleX: float = 0.9, scaleY: float = 0.9, previewScale: float = 0.6, slot: string = "") =
    defer:
      self.requestRender()

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      var items = newSeq[FinderItem]()
      for p in self.plugins.plugins:
        var name = p.manifest.name
        let data = %*{
          "manifest": p.manifest.toJson,
          "permissions": p.permissions.toJson,
        }
        items.add FinderItem(
          displayName: name,
          filterText: name,
          data: data.pretty,
          details: @[$p.state],
        )

      return items

    let source = newSyncDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    let previewer = newDataPreviewer(language="javascript".some)
    var popup = newSelectorPopup("plugins".some, finder.some, previewer.Previewer.some)
    popup.scale.x = scaleX
    popup.scale.y = scaleY
    popup.previewScale = previewScale

    proc loadPlugin(path: string) {.async.} =
      let f = self.plugins.loadPlugin(path)
      source.retrigger()
      while not f.finished:
        await sleepAsync(100.milliseconds)
        source.retrigger()

    proc unloadPlugin(path: string) {.async.} =
      let f = self.plugins.unloadPlugin(path)
      source.retrigger()
      while not f.finished:
        await sleepAsync(100.milliseconds)
        source.retrigger()

    proc reloadPlugin(path: string) {.async.} =
      let f = self.plugins.reloadPlugin(path)
      source.retrigger()
      while not f.finished:
        await sleepAsync(100.milliseconds)
        source.retrigger()

    popup.addCustomCommand "load", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let manifest = item.data.parseJson()["manifest"].jsonTo(PluginManifest, Joptions(allowExtraKeys: true, allowMissingKeys: true)).catch:
        log lvlError, fmt"Failed to parse editor id from data '{item}'"
        return true
      asyncSpawn loadPlugin(manifest.path)
      return true

    popup.addCustomCommand "unload", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let manifest = item.data.parseJson()["manifest"].jsonTo(PluginManifest, Joptions(allowExtraKeys: true, allowMissingKeys: true)).catch:
        log lvlError, fmt"Failed to parse editor id from data '{item}'"
        return true
      asyncSpawn unloadPlugin(manifest.path)
      return true

    popup.addCustomCommand "reload", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false

      let item = popup.getSelectedItem().getOr:
        return true

      let manifest = item.data.parseJson()["manifest"].jsonTo(PluginManifest, Joptions(allowExtraKeys: true, allowMissingKeys: true)).catch:
        log lvlError, fmt"Failed to parse editor id from data '{item}'"
        return true
      asyncSpawn reloadPlugin(manifest.path)
      return true

    self.layout.pushPopup popup, slot

  proc gotoNextLocation*(self: App) =
    if self.finderItems.len == 0:
      return

    self.currentLocationListIndex = (self.currentLocationListIndex + 1) mod self.finderItems.len
    let item = self.finderItems[self.currentLocationListIndex]

    let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
      log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
        fmt"Expected path or json object with path property {item}"
      return

    log lvlInfo, &"[gotoNextLocation] Found {path}:{location}"

    let editor = self.layout.openFile(path)
    if editor.getSome(editor) and location.isSome and editor.getTextEditorComponent().getSome(te):
      te.targetSelection = location.get.toPoint.toRange
      te.centerCursor(location.get.toPoint)

  proc gotoPrevLocation*(self: App) =
    if self.finderItems.len == 0:
      return

    self.currentLocationListIndex = (self.currentLocationListIndex - 1 + self.finderItems.len) mod self.finderItems.len
    let item = self.finderItems[self.currentLocationListIndex]

    let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
      log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
        fmt"Expected path or json object with path property {item}"
      return

    log lvlInfo, &"[gotoPrevLocation] Found {path}:{location}"

    let editor = self.layout.openFile(path)
    if editor.getSome(editor) and location.isSome and editor.getTextEditorComponent().getSome(te):
      te.targetSelection = location.get.toPoint.toRange
      te.centerCursor(location.get.toPoint)

  proc chooseLocation*(self: App, slot: string = "") =
    defer:
      self.platform.requestRender()

    proc getItems(): seq[FinderItem] {.gcsafe, raises: [].} =
      return self.finderItems

    let source = newSyncDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)

    var popup = newSelectorPopup("open".some, finder.some, self.previewer)

    popup.scale.x = if self.previewer.isSome: 0.8 else: 0.4

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
        log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
          fmt"Expected path or json object with path property {item}"
        return

      var targetSelection = location.mapIt(it.toSelection)
      if popup.getPreviewSelection().getSome(selection):
        targetSelection = selection.some

      let editor = self.layout.openFile(path)
      if editor.getSome(editor) and targetSelection.isSome and editor.getTextEditorComponent().getSome(te):
        te.targetSelection = targetSelection.get.toRange
        te.centerCursor(targetSelection.get.last.toPoint)

      return true

    self.layout.pushPopup popup, slot

  proc searchWorkspaceItemList(workspace: Workspace, query: string, paths: seq[string], maxResults: int, maxLen: int): Future[ItemList] {.async: (raises: []).} =
    let searchResults = if paths.len > 0:
      workspace.search(paths, query, maxResults).await
    else:
      workspace.search(query, maxResults).await
    log lvlInfo, fmt"Found {searchResults.len} results"

    var list = newItemList(searchResults.len)
    for i, info in searchResults:
      var relativePath = workspace.getRelativePathSync(info.path).get(info.path)
      if relativePath == ".":
        relativePath = ""

      list[i] = FinderItem(
        displayName: info.text[0..<min(info.text.len, maxLen)],
        data: $ %*{
          "path": info.path,
          "line": info.line - 1,
          "column": info.column,
        },
        details: @[fmt"{relativePath}:{info.line}"]
      )

    return list

  type
    WorkspaceSearchDataSource* = ref object of DataSource
      workspace: Workspace
      paths: seq[string]
      query: string
      delayedTask: DelayedTask
      minQueryLen: int = 2
      maxResults: int = 1000
      maxLen: int = 1000

  proc getWorkspaceSearchResults(self: WorkspaceSearchDataSource): Future[void] {.async.} =
    if self.query.len < self.minQueryLen:
      return

    let list = self.workspace.searchWorkspaceItemList(self.query, self.paths, self.maxResults, self.maxLen).await
    self.onItemsChanged.invoke list

  proc workspaceSearchDataSourceClose(self: DataSource) =
    let self = self.WorkspaceSearchDataSource
    self.delayedTask.deinit()
    self.delayedTask = nil

  proc workspaceSearchDataSourceSetQuery(self: DataSource, query: string) =
    let self = self.WorkspaceSearchDataSource
    if not self.delayedTask.isNil and self.query == query:
      return
    self.query = query

    if self.delayedTask.isNil:
      self.delayedTask = startDelayed(500, repeat=false):
        asyncSpawn self.getWorkspaceSearchResults()
    else:
      self.delayedTask.reschedule()

  proc newWorkspaceSearchDataSource(workspace: Workspace, maxResults: int, path: string): WorkspaceSearchDataSource =
    new result
    result.workspace = workspace
    result.maxResults = maxResults
    if path.len > 0:
      result.paths = @[path]
    result.closeImpl = workspaceSearchDataSourceClose
    result.setQueryImpl = workspaceSearchDataSourceSetQuery

  proc searchGlobalInteractive*(self: App, path: string = "", slot: string = "") =
    defer:
      self.platform.requestRender()

    let workspace = self.workspace

    let maxResults = self.config.runtime.getEditorMaxSearchResults()
    let source = newWorkspaceSearchDataSource(workspace, maxResults, self.vfs.localize(path))
    var finder = newFinder(source, filterAndSort=true, skipFirstQuery=true)

    var popup = newSelectorPopup("search".some, finder.some,
      newFilePreviewer(self.vfsService.vfs, self.services).some)
    popup.scale.x = 0.85
    popup.scale.y = 0.85

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
        log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
          fmt"Expected path or json object with path property {item}"
        return

      var targetSelection = location.mapIt(it.toSelection)
      if not popup.isInLayout and popup.getPreviewSelection().getSome(selection):
        targetSelection = selection.some

      let editor = self.layout.openFile(path)
      if editor.getSome(editor) and targetSelection.isSome and editor.getTextEditorComponent().getSome(te):
        te.targetSelection = targetSelection.get.toRange
        te.centerCursor(targetSelection.get.last.toPoint)
      return true

    self.layout.pushPopup popup, slot

  proc searchGlobal*(self: App, query: string, slot: string = "") =
    defer:
      self.platform.requestRender()

    proc getItems(): Future[ItemList] {.gcsafe, async: (raises: []).} =
      let maxResults = self.config.runtime.getEditorMaxSearchResults()
      let maxLen = self.config.runtime.getEditorMaxSearchResultDisplayLen()
      return self.workspace.searchWorkspaceItemList(query, @[], maxResults, maxLen).await

    let source = newAsyncCallbackDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)

    var popup = newSelectorPopup("search".some, finder.some,
      newFilePreviewer(self.vfsService.vfs, self.services).some)
    popup.scale.x = 0.85
    popup.scale.y = 0.85

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
        log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
          fmt"Expected path or json object with path property {item}"
        return

      var targetSelection = location.mapIt(it.toSelection)
      if popup.getPreviewSelection().getSome(selection):
        targetSelection = selection.some

      let editor = self.layout.openFile(path)
      if editor.getSome(editor) and targetSelection.isSome and editor.getTextEditorComponent().getSome(te):
        te.targetSelection = targetSelection.get.toRange
        te.centerCursor(targetSelection.get.last.toPoint)
      return true

    self.layout.pushPopup popup, slot

  proc installTreesitterParserAsync*(self: App, languageOrRepoName: string, host: string) {.async.} =
    try:
      var language = languageOrRepoName
      var repo = ""

      if (let i = languageOrRepoName.find("/"); i != -1):
        let first = i + 1
        let k = languageOrRepoName.find("/", first)
        let last = if k == -1:
          languageOrRepoName.len
        else:
          k

        language = languageOrRepoName[first..<last].replace("tree-sitter-", "").replace("-", "_")
        repo = languageOrRepoName

      let treesitterConfig = self.config.getLanguageStore(language)

      if repo == "":
        repo = treesitterConfig.getTextTreesitterRepository().getOr:
          log lvlError, &"No repository was configured for language '{language}'. You can specify a repository using 'lang.{language}.text.treesitter.repository'"
          return

      let queriesSubDir = treesitterConfig.getTextTreesitterQueries().get("")

      log lvlInfo, &"Install treesitter parser for {language} from {repo}"
      let parts = repo.split("/")
      if parts.len < 2:
        log lvlError, &"Invalid value for languages.{language}.treesitter: '{repo}'. Expected 'user/repo'"
        return

      let languagesRoot = self.vfs.localize("app://languages")
      let userName = parts[0]
      let repoName = parts[1]
      let subFolder = parts[2..^1].join("/")
      let repoPath = languagesRoot // repoName
      let grammarPath = repoPath // subFolder
      let queryDir = languagesRoot // language // "queries"
      let url = &"https://{host}/{userName}/{repoName}"

      if not dirExists(repoPath):
        log lvlInfo, &"[installTreesitterParser] clone repository {url}"
        let (output, err) = await runProcessAsyncOutput("git", @["clone", url], workingDir=languagesRoot)
        log lvlInfo, &"git clone {url}:\nstdout:{output.indent(1)}\nstderr:\n{err.indent(1)}\nend"

      else:
        log lvlInfo, &"[installTreesitterParser] Update repository {url}"
        let (output, err) = await runProcessAsyncOutput("git", @["pull"], workingDir=repoPath)
        log lvlInfo, &"git pull:\nstdout:{output.indent(1)}\nstderr:\n{err.indent(1)}\nend"

      block:
        log lvlInfo, &"Copy highlight queries"

        let queryDirs = if queriesSubDir != "":
          @[repoPath // queriesSubDir]
        else:
          let highlightQueries = await self.vfs.findFiles(repoPath, r"highlights.scm$")
          highlightQueries.mapIt(repoPath // it.splitPath.head)

        for path in queryDirs:
          let list = await self.vfs.getDirectoryListing(path)
          for f in list.files:
            if f.endsWith(".scm"):
              let fileName = f.splitPath.tail
              log lvlInfo, &"Copy '{f}' to '{queryDir}'"
              await self.vfs.copyFile(path // f, queryDir // fileName)

      block:
        let (output, err) = await runProcessAsyncOutput("tree-sitter", @["build", "--wasm", grammarPath],
          workingDir=languagesRoot)
        log lvlInfo, &"tree-sitter build --wasm {repoPath}:\nstdout:{output.indent(1)}\nstderr:\n{err.indent(1)}\nend"

    except:
      log lvlError, &"Failed to install treesitter parser for {languageOrRepoName}: {getCurrentExceptionMsg()}"

  proc installTreesitterParser*(self: App, language: string, host: string = "github.com") =

    ## Install a treesitter parser by downloading the repository and building a wasm module.
    ## `language` can either be a language id (`nim`, `cpp`, `markdown`, etc), `<username>/<repository>`
    ## or `<username>/<repository>/<some/path>`.
    ##
    ## todo: copy queries to `languages/<language>/queries`
    ##
    ## If you specify a language id then the repository name will be read from the setting
    ## `languages.<language>.treesitter`
    ##
    ## The repository will be cloned in `<installdir>/languages/<repository>`.
    ##
    ## ## Requirements:
    ## - `git`
    ## - `tree-sitter-cli` (`npm install tree-sitter-cli` or `cargo install tree-sitter-cli`)
    ## All required programs need to be in `PATH`.
    ##
    ## ## Example:
    ## - Assuming `languages.cpp.treesitter` is set to "tree-sitter/tree-sitter-cpp"
    ## - `install-treesitter-parser "cpp"` will clone/pull the repository
    ##   `https://github.com/tree-sitter/tree-sitter-cpp` and then build the parser
    ## - `install-treesitter-parser "tree-sitter/tree-sitter-ocaml/grammars/ocaml"` will clone/pull
    ##   the repository `https://github.com/tree-sitter/tree-sitter-ocaml` and then build the parser from
    ##   the directory `<installdir>/languages/tree-sitter-ocaml/grammars/ocaml`

    asyncSpawn self.installTreesitterParserAsync(language, host)

  proc installTreesitterParserPrebuiltAsync*(self: App, language: string) {.async.} =
    try:
      let urlTemplate = self.config.runtime.getEditorTreesitterWasmDownloadUrl("https://github.com/Nimaoth/tree-sitter-wasm-binaries/releases/download/v0.3/{language}.tar.gz")
      let url = urlTemplate.replace("{language}", language)
      let outputPath = self.vfs.localize(&"app://languages")
      let tarPath = self.vfs.localize(&"app://languages/{language}.tar.gz")
      var cmd: string
      when defined(windows):
        cmd = "powershell -Command \"Invoke-WebRequest -Uri '" & url.quoteShell & "' -OutFile '" & tarPath.quoteShell & "'\""
      else:
        cmd = "wget -O " & tarPath.quoteShell & " " & url.quoteShell

      self.toast.showToast("Treesitter", &"Downloading {url} to {tarPath}", "info")
      let (output, err) = await runProcessAsyncOutput(cmd, @[], eval=true)
      if output.len > 0:
        log lvlInfo, &"Download treesitter parser: {output}"
      if err.len > 0:
        self.toast.showToast "Treesitter", &"Download treesitter parser: {err}", "error"

      self.toast.showToast("Treesitter", &"Extracting {tarPath}", "info")
      let extractCmd = &"tar -xzf {tarPath.quoteShell} -C {outputPath.quoteShell}"
      let (output2, err2) = await runProcessAsyncOutput(extractCmd, @[], eval=true)
      if output2.len > 0:
        log lvlInfo, &"Extract treesitter parser: {output2}"
      if err2.len > 0:
        self.toast.showToast "Treesitter", &"Extract treesitter parser: {err}", "error"

      self.toast.showToast("Treesitter", &"Treesitter parser for {language} installed", "info")
    except CatchableError as e:
      self.toast.showToast "Treesitter", &"Failed to install prebuilt treesitter parser for {language}: {e.msg}", "error"

  proc installTreesitterParserPrebuilt*(self: App, language: string) =
    ## Install a treesitter parser by downloading a prebuilt wasm binary from `https://github.com/Nimaoth/tree-sitter-wasm-binaries/releases/tag/v0.3`

    asyncSpawn self.installTreesitterParserPrebuiltAsync(language)

  proc installTreesitterParserPrebuiltFromListAsync(self: App) {.async.} =
    let languages = @["commonlisp", "markdown", "markdown-inline",
      "query", "toml", "xml", "yaml", "agda", "bash", "c", "c-sharp", "cpp", "css", "go", "haskell",
      "html", "java", "javascript", "jsdoc", "json", "python", "ql", "regex", "ruby", "rust", "scala",
      "log", "elisp", "powershell", "nim", "odin", "angelscript", "kotlin", "gleam", "wit", "zig", "nix",
      "lua", "talon"
    ]
    let language = await self.layout.prompt(languages, "Choose a language to install")
    if language.isSome:
      await self.installTreesitterParserPrebuiltAsync(language.get)

  proc installTreesitterParserPrebuiltFromList*(self: App) =
    ## Install a treesitter parser by downloading a prebuilt wasm binary from `https://github.com/Nimaoth/tree-sitter-wasm-binaries/releases/tag/v0.3`
    asyncSpawn self.installTreesitterParserPrebuiltFromListAsync()

  proc getItemsFromDirectory(vfs: VFS, workspace: Workspace, directory: string, showVFS: bool = false, diff: bool = false): Future[ItemList] {.async: (raises: []).} =

    let listing = await vfs.getDirectoryListing(directory)

    var list = newItemList(listing.files.len + listing.folders.len)

    # todo: use unicode icons on all targets once rendering is fixed
    const fileIcon = "F "
    const folderIcon = "D "

    var i = 0
    proc addItem(name: string, isFile: bool) =
      var relativeDirectory = workspace.getRelativePathSync(directory).get(directory)

      if relativeDirectory == ".":
        relativeDirectory = ""

      var details = @[directory]
      if showVFS:
        let (vfs, _) = vfs.getVFS(directory // name, 1)
        details.add vfs.name

      let icon = if isFile: fileIcon else: folderIcon
      let data = %*{
        "path": directory // name,
        "isFile": isFile,
      }
      if diff:
        data["unstagedStatus"] = VCSFileStatus.Modified.toJson
        data["stagedStatus"] = VCSFileStatus.None.toJson

      list[i] = FinderItem(
        displayName: icon & " " & name,
        filterText: name,
        data: $data,
        details: details,
      )
      inc i

    for file in listing.files:
      addItem(file, true)

    for dir in listing.folders:
      addItem(dir, false)

    return list

  proc exploreFiles*(self: App, root: string = "", showVFS: bool = false, normalize: bool = true, diff: bool = false, previewScale: float = 0.5, slot: string = "") =
    ## Open a file explorer at `root`. If `diff` is true then files will be show as a diff if applicable
    defer:
      self.platform.requestRender()

    log lvlInfo, &"exploreFiles '{root}'"

    let currentDirectory = new string
    currentDirectory[] = root

    let vfs = self.vfsService.vfs
    var autoDiff = diff

    proc getItems(): Future[ItemList] {.gcsafe, async: (raises: []).} =
      return getItemsFromDirectory(vfs, self.workspace, currentDirectory[], showVFS, autoDiff).await

    let source = newAsyncCallbackDataSource(getItems)
    var finder = newFinder(source, filterAndSort=true)
    finder.filterThreshold = float.low

    let filePreviewer = newFilePreviewer(vfs, self.services)
    var popup = newSelectorPopup("file-explorer".some, finder.some, filePreviewer.some)
    popup.scale.x = 0.85
    popup.scale.y = 0.85
    popup.previewScale = previewScale

    popup.handleItemConfirmed = proc(item: FinderItem): bool =
      let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
        log lvlError, fmt"Failed to parse file info from item: {item}"
        return true

      var path = fileInfo.path
      if normalize:
        path = vfs.normalize(path)

      if fileInfo.isFile:
        if self.layout.openFile(path).getSome(editor):
          if editor.getTextEditorComponent().getSome(te) and popup.getPreviewSelection().getSome(selection):
            te.selection = selection.toRange
            te.centerCursor(te.selection.b)
        return true
      else:
        currentDirectory[] = fileInfo.path
        popup.setSearchString ""
        source.retrigger()
        return false

    popup.addCustomCommand "refresh", proc(popup: SelectorPopup, args: JsonNode): bool =
      source.retrigger()
      return true

    popup.addCustomCommand "enter-normalized", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        let path = vfs.normalize(fileInfo.path)

        if fileInfo.isFile:
          if self.layout.openFile(path).getSome(editor):
            if editor.getTextEditorComponent().getSome(te) and popup.getPreviewSelection().getSome(selection):
              te.selection = selection.toRange
              te.centerCursor(te.selection.b)
          return true
        else:
          currentDirectory[] = path
        popup.setSearchString ""
        source.retrigger()
      return true

    popup.addCustomCommand "go-up", proc(popup: SelectorPopup, args: JsonNode): bool =
      let parent = currentDirectory[].parentDirectory
      log lvlInfo, fmt"go up: {currentDirectory[]} -> {parent}"
      currentDirectory[] = parent

      popup.setSearchString ""
      source.retrigger()
      return true

    popup.addCustomCommand "add-workspace-folder", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        let path = vfs.localize(fileInfo.path)

        log lvlInfo, fmt"Add workspace folder: {currentDirectory[]} -> {path}"
        self.workspace.addWorkspaceFolder(path)
        source.retrigger()
      return true

    popup.addCustomCommand "remove-workspace-folder", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        let path = vfs.localize(fileInfo.path)

        log lvlInfo, fmt"Remove workspace folder: {currentDirectory[]} -> {path}"
        self.workspace.removeWorkspaceFolder(path)
        source.retrigger()

      return true

    popup.addCustomCommand "create-file", proc(popup: SelectorPopup, args: JsonNode): bool =
      let dir = currentDirectory[]
      self.commandLine.openCommandLine "", "new file: ", proc(command: Option[string]): Option[string] =
        if command.getSome(path):
          if path.isAbsolute:
            self.createFile(path)
          else:
            self.createFile(dir // path)
      return true

    popup.addCustomCommand "create-directory", proc(popup: SelectorPopup, args: JsonNode): bool =
      let dir = currentDirectory[]
      self.commandLine.openCommandLine "", "new directory: ", proc(command: Option[string]): Option[string] =
        if command.getSome(path):
          let pathAbs = if path.isAbsolute: path else: dir // path
          vfs.createDir(pathAbs).thenItOrElse:
            source.retrigger()
          do:
            let e = err
            log lvlError, &"Failed to create directory '{pathAbs}': {e.msg}"
      return true

    popup.addCustomCommand "delete-file-or-dir", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        vfs.delete(fileInfo.path).thenItOrElse:
          source.retrigger()
        do:
          let e = err
          log lvlError, &"Failed to delete '{fileInfo.path}': {e.msg}"
      return true

    popup.addCustomCommand "create-new-session", proc(popup: SelectorPopup, args: JsonNode): bool =
      let openInNewWindow = args{0}{"newWindow"}.getBool()
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        asyncSpawn self.loadSessionAsync(fileInfo.path, not openInNewWindow)
        if openInNewWindow:
          self.layout.popPopup(popup)
      return true

    popup.addCustomCommand "open-session", proc(popup: SelectorPopup, args: JsonNode): bool =
      let openInNewWindow = args{0}{"newWindow"}.getBool()
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true

        asyncSpawn self.loadSessionAsync(fileInfo.path, not openInNewWindow)
        if openInNewWindow:
          self.layout.popPopup(popup)
      return true

    popup.addCustomCommand "search-interactive", proc(popup: SelectorPopup, args: JsonNode): bool =
      let dir = currentDirectory[]
      self.searchGlobalInteractive(dir)
      self.layout.popPopup(popup)
      return true

    popup.addCustomCommand "toggle-auto-diff", proc(popup: SelectorPopup, args: JsonNode): bool =
      autoDiff = not autoDiff
      source.retrigger()
      return true

    popup.addCustomCommand "diff-file", proc(popup: SelectorPopup, args: JsonNode): bool =
      if filePreviewer.editor != nil:
        filePreviewer.editor.getCommandComponent().get.executeCommand(&"""update-diff true""")
      return true

    popup.addCustomCommand "diff-file-against-active", proc(popup: SelectorPopup, args: JsonNode): bool =
      if filePreviewer.editor != nil:
        if self.layout.getActiveEditor(includeCommandLine = false, includePopups = false).getSome(editor):
          filePreviewer.editor.getCommandComponent().get.executeCommand(&"""start-diff {editor.currentDocument.filename} true""")
      return true

    popup.addCustomCommand "diff-active-against-file", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.getSelectedItem().getSome(item):
        let fileInfo = item.data.parseJson.jsonTo(tuple[path: string, isFile: bool], Joptions(allowExtraKeys: true)).catch:
          log lvlError, fmt"Failed to parse file info from item: {item}"
          return true
        if self.layout.getActiveEditor(includeCommandLine = false, includePopups = false).getSome(editor):
          editor.getCommandComponent().get.executeCommand(&"""start-diff {fileInfo.path} true""")
          return true

      return false

    popup.addCustomCommand "prev-change", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false
      if popup.previewEditor.getTextEditorComponent().getSome(te) and popup.previewEditor.getMoveComponent().getSome(moves):
        te.selection = moves.applyMove(te.selection, "(prev-change)")
        te.centerCursor(te.selection.b)
      return true

    popup.addCustomCommand "next-change", proc(popup: SelectorPopup, args: JsonNode): bool =
      if popup.textEditor.isNil:
        return false
      if popup.previewEditor.getTextEditorComponent().getSome(te) and popup.previewEditor.getMoveComponent().getSome(moves):
        te.selection = moves.applyMove(te.selection, "(next-change)")
        te.centerCursor(te.selection.b)
      return true

    self.layout.pushPopup popup, slot

  proc exploreWorkspacePrimary*(self: App) =
    self.exploreFiles(self.workspace.getWorkspacePath())

  proc exploreCurrentFileDirectory*(self: App) =
    if self.layout.getActiveEditor().getSome(editor) and editor.currentDocument.isNotNil:
      self.exploreFiles(editor.currentDocument.filename.splitPath.head)

  proc reloadConfigAsync*(self: App) {.async.} =
    await self.loadConfigFrom(appConfigDir, "app")
    if not self.appOptions.skipUserSettings:
      await self.loadConfigFrom(homeConfigDir, "home")
    await self.loadConfigFrom(workspaceConfigDir, "workspace")

  proc reloadConfig*(self: App, clearOptions: bool = false) =
    ## Reloads settings.json and keybindings.json from the app directory, home directory and workspace
    log lvlInfo, &"Reload config"
    if clearOptions:
      self.config.runtime.setSettings(newJexObject())
    asyncSpawn self.reloadConfigAsync()

  proc reloadTheme*(self: App) =
    log lvlInfo, &"Reload theme"
    asyncSpawn self.setTheme(self.themes.theme.path, force = true)

  proc currentFilePath*(self: App): string =
    if self.layout.getActiveEditor().getSome(editor) and editor.currentDocument.isNotNil:
      return editor.currentDocument.filename

  proc currentLocalFilePath*(self: App): string =
    if self.layout.getActiveEditor().getSome(editor) and editor.currentDocument.isNotNil:
      return editor.currentDocument.localizedPath()

  proc saveSession*(self: App, sessionFile: string = "") =
    ## Reloads some of the state stored in the session file (default: config/config.json)
    let sessionFile = if sessionFile == "": defaultSessionName else: sessionFile
    try:
      self.sessionFile = os.absolutePath(sessionFile).normalizePathUnix
      self.queueAppStateSave(self.config.runtime.getEditorKeepSessionHistory())
      self.requestRender()
    except Exception as e:
      log lvlError, &"Failed to save session: {e.msg}\n{e.getStackTrace()}"

  proc dumpKeymapGraphViz*(self: App, context: string = "") =
    for handler in self.currentEventHandlers():
      if context == "" or handler.config.context == context:
        try:
          waitFor self.vfs.write("app://input_dots" // handler.config.context & ".dot", handler.dfa.dumpGraphViz)
        except IOError as e:
          log lvlError, &"Failed to dump keymap graph: {e.msg}\n{e.getStackTrace()}"

  proc getModeConfig(self: App, mode: string): EventHandlerConfig =
    return self.events.getEventHandlerConfig("editor." & mode)

  proc setMode*(self: App, mode: string) =
    defer:
      self.platform.requestRender()
    if mode.len == 0:
      self.modeEventHandler = nil
    else:
      let config = self.getModeConfig(mode)
      assignEventHandler(self.modeEventHandler, config):
        onAction:
          if self.commands.executeCommand(action & " " & arg, record=true).isSome:
            Handled
          else:
            Ignored
        onInput:
          Ignored

    self.currentMode = mode

  proc mode*(self: App): string =
    return self.currentMode

  proc getContextWithMode(self: App, context: string): string =
    return context & "." & $self.currentMode

  proc baseEventHandlers(self: App): seq[EventHandler] =
    let baseModes = self.config.runtime.getEditorBaseModes()

    var rebuild = false
    if baseModes.len != self.mEventHandlers.len:
      rebuild = true
    else:
      for i, mode in baseModes:
        if self.mEventHandlers[i].config.context != mode:
          rebuild = true
          break

    if rebuild:
      self.mEventHandlers.setLen(0)
      for i, mode in baseModes:
        var eventHandler: EventHandler
        assignEventHandler(eventHandler, self.events.getEventHandlerConfig(mode)):
          onAction:
            if self.commands.executeCommand(action & " " & arg, record=true).isSome:
              Handled
            else:
              Ignored
          onInput:
            Ignored
        self.mEventHandlers.add eventHandler

    return self.mEventHandlers

  proc currentEventHandlers*(self: App): seq[EventHandler] =
    var res = self.baseEventHandlers

    let modeOnTop = self.config.runtime.get(self.getContextWithMode("editor.custom-mode-on-top"), true)
    if not self.modeEventHandler.isNil and not modeOnTop:
      res.add self.modeEventHandler

    if self.commandLine.commandLineInputMode:
      let commandLineEventHandlerLow = self.getEventHandler(self.config.runtime.getEditorCommandLineModeLow())
      res.add self.commandLine.commandLineEditor.getEventHandlers({"above-mode": commandLineEventHandlerLow}.toTable)
      res.add self.getEventHandler(self.config.runtime.getEditorCommandLineModeHigh())
    elif self.commandLine.commandLineResultMode:
      let commandLineResultEventHandlerLow = self.getEventHandler(self.config.runtime.getEditorCommandLineResultModeLow())
      res.add self.commandLine.commandLineEditor.getEventHandlers({"above-mode": commandLineResultEventHandlerLow}.toTable)
      res.add self.getEventHandler(self.config.runtime.getEditorCommandLineResultModeHigh())
    elif self.layout.popups.len > 0:
      res.add self.layout.popups[self.layout.popups.high].getEventHandlers(initTable[string, EventHandler](0))
    elif self.layout.tryGetCurrentView().getSome(view):
      res.add view.getEventHandlers(initTable[string, EventHandler](0))

    if not self.modeEventHandler.isNil and modeOnTop:
      res.add self.modeEventHandler

    self.events.handlers = res
    return res

  proc clearInputHistoryDelayed*(self: App) =
    let clearInputHistoryDelay = self.config.runtime.getEditorClearInputHistoryDelay()
    if self.clearInputHistoryTask.isNil:
      self.clearInputHistoryTask = startDelayed(clearInputHistoryDelay, repeat=false):
        self.inputHistory.setLen 0
        self.platform.requestRender()
    else:
      self.clearInputHistoryTask.interval = clearInputHistoryDelay
      self.clearInputHistoryTask.reschedule()

  proc recordInputToHistory*(self: App, input: string) =
    let recordInput = self.config.runtime.getEditorRecordInputHistory()
    if not recordInput:
      return

    self.inputHistory.add input
    const maxLen = 50
    if self.inputHistory.len > maxLen:
      self.inputHistory = self.inputHistory[(self.inputHistory.len - maxLen)..^1]

  proc updateNextPossibleInputs*(self: App) =
    var whichKeyInProgressOnly = not self.config.runtime.getUiWhichKeyNoProgress()
    if self.config.runtime.getUiWhichKeyShowWhenMod() and self.platform.currentModifiers != {}:
      whichKeyInProgressOnly = false
    self.nextPossibleInputs = self.events.getNextPossibleInputs(whichKeyInProgressOnly)

    if self.nextPossibleInputs.len > 0 and not self.showNextPossibleInputs:
      self.showNextPossibleInputsTask.interval = self.config.runtime.getUiWhichKeyDelay()
      self.showNextPossibleInputsTask.reschedule()

    elif self.nextPossibleInputs.len == 0:
      self.showNextPossibleInputs = false

    if self.showNextPossibleInputs:
      self.platform.requestRender()

  proc handleDelayedInputs*(self: App) =
    for (handler, input, modifiers) in self.delayedInputs:
      discard handler.handleInput(inputToString(input, {}))
    self.delayedInputs.setLen(0)
    self.currentEventHandlers.resetHandlers()
    self.updateNextPossibleInputs()

  proc scheduleHandleDelayedInput*(self: App) =
    let insertInputDelay = self.config.runtime.getEditorInsertInputDelay()
    if self.insertInputTask.isNil:
      self.insertInputTask = startDelayed(insertInputDelay, repeat=false):
        self.handleDelayedInputs()

    else:
      self.insertInputTask.interval = insertInputDelay
      self.insertInputTask.reschedule()

  proc handleKeyPress*(self: App, input: int64, modifiers: Modifiers) =
    let debugInput = self.config.runtime.get("debug.input", false)
    if debugInput:
      debugf"handleKeyPress {inputToString(input, modifiers)}"
    self.logNextFrameTime = true

    for register in self.registers.recordingKeys:
      if not self.registers.registers.contains(register) or self.registers.registers[register].kind != RegisterKind.Text:
        self.registers.registers[register] = Register(kind: RegisterKind.Text, text: "")
      self.registers.registers[register].text.add inputToString(input, modifiers)

    try:
      while true:
        case self.currentEventHandlers.handleEvent(input, modifiers, self.delayedInputs, debugInput)
        of Progress:
          if self.delayedInputs.len > 0:
            self.scheduleHandleDelayedInput()

          self.recordInputToHistory(inputToString(input, modifiers))
          self.platform.preventDefault()
          self.platform.requestRender()

        of Handled:
          self.delayedInputs.setLen(0)
          self.recordInputToHistory(inputToString(input, modifiers) & " ")
          self.clearInputHistoryDelayed()
          self.platform.preventDefault()
          self.platform.requestRender()

        of Failed, Canceled:
          if self.delayedInputs.len > 0:
            self.handleDelayedInputs()
            continue

          self.handleDelayedInputs()
          self.recordInputToHistory(inputToString(input, modifiers) & " ")
          self.clearInputHistoryDelayed()
          self.platform.preventDefault()
          self.platform.requestRender()

        of Ignored:
          discard

        break
    except:
      discard

    self.updateNextPossibleInputs()

  proc handleModsChanged*(self: App, old: Modifiers, new: Modifiers) =
    self.updateNextPossibleInputs()

  proc handleKeyRelease*(self: App, input: int64, modifiers: Modifiers) =
    if input != 0:
      var mods = modifiers
      mods.incl Modifier.Release
      self.handleKeyPress(input, mods)

  proc handleRune*(self: App, input: int64, modifiers: Modifiers) =
    let debugInput = self.config.runtime.get("debug.input", false)
    if debugInput:
      debugf"handleRune {inputToString(input, modifiers)}"
    self.logNextFrameTime = true

    try:
      let modifiers = if input.isAscii and input.char.isAlphaNumeric: modifiers else: {}
      while true:
        case self.currentEventHandlers.handleEvent(input, modifiers, self.delayedInputs, debugInput):
        of Progress:
          if self.delayedInputs.len > 0:
            self.scheduleHandleDelayedInput()

          self.recordInputToHistory(inputToString(input, modifiers))
          self.platform.preventDefault()
          self.platform.requestRender()

        of Handled:
          self.delayedInputs.setLen(0)
          self.recordInputToHistory(inputToString(input, modifiers) & " ")
          self.clearInputHistoryDelayed()
          self.platform.preventDefault()
          self.platform.requestRender()

        of Failed, Canceled:
          if self.delayedInputs.len > 0:
            self.handleDelayedInputs()
            continue

          self.recordInputToHistory(inputToString(input, modifiers) & " ")
          self.clearInputHistoryDelayed()
          self.platform.preventDefault()
          self.platform.requestRender()

        of Ignored:
          self.platform.preventDefault()

        break
    except:
      discard

    self.updateNextPossibleInputs()

  proc handleDropFile*(self: App, path, content: string) =
    let path = self.vfs.normalize(path)
    # Use the factory-selected open path so image files get an image document/editor
    # (the image factory outranks the catch-all text factory) instead of always text.
    let document = self.editors.getOrOpenDocument(path, load = content.len == 0).getOr:
      log lvlError, &"[handleDropFile] Failed to open dropped file '{path}'"
      return
    if content.len > 0 and document.getTextComponent().getSome(text):
      text.content = content
    elif document.requiresLoad:
      document.load()
    discard self.layout.createAndAddView(document)

  proc changeAnimationSpeed*(self: App, factor: float) =
    discard

  proc addCommandScript*(self: App, context: string, keys: string, action: string, arg: string = "", description: string = "", source: tuple[filename: string, line: int, column: int] = ("", 0, 0)) =
    let command = if arg.len == 0: action else: action & " " & arg

    let context = if context.endsWith("."):
      context[0..^2]
    else:
      context

    # log(lvlInfo, fmt"Adding command to '{context}': ('{keys}', '{command}')")

    let (baseContext, subContext) = if (let i = context.find('#'); i != -1):
      (context[0..<i], context[i+1..^1])
    else:
      (context, "")

    if description.len > 0:
      self.events.commandDescriptions[baseContext & subContext & keys] = description
      self.events.addCommandDescription(baseContext, keys, description)

    var source = source
    if self.plugins.currentPluginSystem.getSome(pluginSystem):
      source.filename = pluginSystem.getCurrentContext() & source.filename

    self.events.getEventHandlerConfig(baseContext).addCommand(subContext, keys, command, source)
    self.events.invalidateCommandToKeysMap()

  proc removeCommandScript*(self: App, context: string, keys: string) =
    let context = if context.endsWith("."):
      context[0..^2]
    else:
      context

    let (baseContext, subContext) = if (let i = context.find('#'); i != -1):
      (context[0..<i], context[i+1..^1])
    else:
      (context, "")

    let config = self.events.getEventHandlerConfig(baseContext)
    self.events.commandDescriptions.del(baseContext & subContext & keys)
    config.removeCommandDescription(keys)
    config.removeCommand(subContext, keys)
    self.events.invalidateCommandToKeysMap()

  # todo: move to layout
  proc getActiveEditor*(self: App): Option[DocumentEditor] =
    if self.commandLine.commandLineMode:
      return self.commandLine.commandLineEditor.some

    if self.layout.popups.len > 0 and self.layout.popups[self.layout.popups.high].getActiveEditor().getSome(editor):
      return editor.some

    if self.layout.tryGetCurrentView().getSome(view):
      return view.getActiveEditor()

    return DocumentEditor.none

  proc replayKeys*(self: App, register: string) =
    if not self.registers.registers.contains(register) or self.registers.registers[register].kind != RegisterKind.Text:
      log lvlError, fmt"No commands recorded in register '{register}'"
      return

    if self.registers.bIsReplayingKeys:
      log lvlError, fmt"replayKeys '{register}': Already replaying keys"
      return

    log lvlInfo, &"replayKeys '{register}': {self.registers.registers[register].text}"
    self.registers.bIsReplayingKeys = true
    defer:
      self.registers.bIsReplayingKeys = false

    for (inputCode, mods, _) in parseInputs(self.registers.registers[register].text):
      self.handleKeyPress(inputCode.a, mods)

  proc inputKeys*(self: App, input: string) =
    for (inputCode, mods, _) in parseInputs(input):
      self.handleKeyPress(inputCode.a, mods)

  proc collectGarbage*(self: App) =
    log lvlInfo, "collectGarbage"
    try:
      GC_FullCollect()
    except:
      log lvlError, &"Failed to collect garbage: {getCurrentExceptionMsg()}"

  proc echoArgs*(self: App, args: JsonNode) =
    log lvlInfo, &"echoArgs: {args}"

  proc all*(self: App, args: JsonNode) =
    log lvlInfo, &"run all commands: {args}"
    if args.kind == JArray:
      try:
        for command in args.elems:
          let (command, args, _) = command.toJsonEx.parseCommand()
          if command.len > 0:
            discard self.commands.executeCommand(command & " " & args)
      except CatchableError:
        log lvlError, &"Failed to run all commands {args}: {getCurrentExceptionMsg()}"

  proc printStatistics*(self: App) =
    {.gcsafe.}:
      try:
        var result = "\n"
        result.add &"Backend: {self.backend}\n"

        result.add &"Registers:\n"
        for (key, value) in self.registers.registers.mpairs:
          case value.kind
          of RegisterKind.Text:
            result.add &"    {key}: {value.text[0..<min(value.text.len, 150)]}\n"
          of RegisterKind.Rope:
            result.add &"    {key}: {value.rope[0...min(value.rope.len, 150)]}\n"

        result.add &"RecordingKeys:\n"
        for key in self.registers.recordingKeys:
          result.add &"    {key}"

        result.add &"RecordingCommands:\n"
        for key in self.registers.recordingKeys:
          result.add &"    {key}"

        result.add &"Event Handlers: {self.events.eventHandlerConfigs.len}\n"
          # events.eventHandlerConfigs: Table[string, EventHandlerConfig]

        result.add &"Input History: {self.inputHistory}\n"
        # result.add &"Editor History: {self.layout.editorHistory}\n"

        result.add &"Text editors: {self.editors.allEditors.len}\n"
        for editor in self.editors.allEditors:
          result.add editor.getMemoryStats().pretty.indent(4)
          result.add "\n\n"

        result.add &"Text documents: {self.editors.documents.len}\n"
        for document in self.editors.documents:
          result.add document.getMemoryStats().pretty.indent(4)
          result.add "\n\n"


        result.add &"Platform:\n{self.platform.getStatisticsString().indent(4)}\n"

        log lvlInfo, result
      except:
        discard

  proc toStringResult(res: Option[JsonNode]): Option[string] =
    return res.flatmapIt(if it == nil: string.none elif it.kind == JNull: "".some else: some($it))

  proc defaultHandleCommand*(self: App, command: string): Option[string] =
    var (action, arg) = command.parseAction

    if arg.startsWith("\\"):
      arg = $newJString(arg[1..^1])

    try:
      var args = newJArray()
      try:
        for a in newStringStream(arg).parseJsonFragments():
          args.add a
      except CatchableError:
        log(lvlError, fmt"Failed to parse arguments '{arg}': {getCurrentExceptionMsg()}")
        log(lvlError, getCurrentException().getStackTrace())

      if action.startsWith("."): # active action
        if self.getActiveEditor().getSome(editor):
          # debugf"[defaultHandleCommand] '{command}' handled by active editor"
          return editor.handleAction(action[1..^1], arg, record=false).toStringResult()

        log lvlError, fmt"Failed to handle command '{action}': No active editor"
        return string.none

      if action.startsWith("^"): # active popup action
        if self.layout.popups.len > 0:
          # debugf"[defaultHandleCommand] '{command}' handled by active popup"
          return self.layout.popups[^1].handleAction(action[1..^1], arg).toStringResult()

        log lvlError, fmt"Failed to handle command '{action}': No popup"
        return string.none
    except:
      discard

    log lvlError, fmt"Unknown command '{action}'"
    return string.none

  import app_render

  include generated/app_commands

  proc appRenderImpl(self: AppBase, frameIndex: int) =
    self.App.updateWidgetTree(frameIndex)

  proc init_module_app*() {.cdecl, exportc, dynlib.} =
    registerCommands(getServiceChecked(CommandService))
