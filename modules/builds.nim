#use terminal layout command_service selector_popup finder theme session build_runner vfs_service text_editor_component
import std/[options, json, tables]
import service, view

const currentSourcePath2 = currentSourcePath()
include module_base

when implModule:
  import std/[sets, strutils, strformat, sequtils, math]
  import misc/[custom_logger, util, id, myjsonutils, jsonex, custom_async, timer]
  import layout/layout, platform, view_panel, config_provider, command_service
  import terminal/terminal
  import selector_popup/builder, finder
  import theme, chroma, session, build_runner, vfs, vfs_service, document, text_component
  from scripting_api import CreateTerminalOptions
  import nuigi
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import tree_table_session, tree_view
  import misc/[item_tree, item_tree_filter]
  import input_handler/input_handler
  import custom_widgets
  import nuigi/layout/flex

  {.push gcsafe.}
  {.push raises: [].}

  logCategory "builds"

  type
    BuildStatus = enum
      Idle
      Running
      Stopping
      Succeeded
      Failed
      Cancelled

    BuildConfig = object
      name: string
      description: string
      kind: string
      shell: string
      command: string
      runner: string ## Name of a registered build runner. If set the build doesn't run in a terminal.
      setup: string
      group: string
      slot: string
      mode: Option[string]
      focus: bool
      category: string ## Dot separated path (e.g. `Nev.Release`) which defines the tree structure.

    BuildNodeKind = enum
      bnkCategory, bnkBuild, bnkDetails

    # Item of the tree shown by the tree view. The key is unique among siblings.
    BuildItem = object
      kind: BuildNodeKind
      key: string
      label: string
      icon: string ## Icon spec, see `iconSources`.
      config: BuildConfig
      buildCount: int

    # Temporary structure used to assemble the `ItemTree`.
    BuildNode = ref object
      item: BuildItem
      parent {.cursor.}: BuildNode
      children: seq[BuildNode]

    BuildState = ref object
      name: string
      group: string
      status: BuildStatus
      exitCode: Option[int]
      terminal: View
      control: BuildRunControl ## Set while a build of a custom runner is active.
      outputPath: string
      outputDocument: Document
      output: string
      timer: Timer
      duration: float64
      runId: int

    BuildsView* = ref object of View
      states: Table[string, BuildState]
      lastBuild: string
      ticking: bool
      extraArgs: Table[string, string] ## Additional arguments per build, saved in the session only.
      pinned: seq[string]
      tree: TreeView[BuildItem]
      treeBuilt: bool
      treeConfigs: seq[BuildConfig]
      treeIcons: Table[string, string]
      treePinned: seq[string]
      treeConfigStore: ConfigStore
      treeConfigRevision: int
      autoExpanded: HashSet[string]
      expandRequested: bool
      pendingExpand: HashSet[string] ## Legacy session expansion keys.
      commandColor: UiColor
      commandWidth: float32

  var gBuildsView: BuildsView

  const defaultShell = when defined(windows): "powershell" else: "bash"
  const defaultSlot = "#build-run-terminal"

  proc getBuildsView(): BuildsView {.raises: [ValueError].} =
    {.gcsafe.}:
      if gBuildsView.isNil:
        raise newException(ValueError, "Builds view not initialized")
      gBuildsView

  proc getCommandString(node: JsonNodeEx): string =
    ## Commands can be a string or an array of strings, which are joined with `; `.
    if node != nil and node.kind == JsonexNodeKind.JArray:
      var parts: seq[string] = @[]
      for part in node:
        let part = part.getStr("")
        if part.len > 0:
          parts.add part
      return parts.join("; ")
    return node.getStr("")

  proc parseBuildConfig(name: string, value: JsonNodeEx): Option[BuildConfig] =
    if value == nil or value.kind != JsonexNodeKind.JObject:
      return BuildConfig.none
    var config = BuildConfig(name: name)
    config.description = value{"description"}.getStr("")
    config.kind = value{"kind"}.getStr("build")
    config.shell = value{"shell"}.getStr(defaultShell)
    config.command = value{"command"}.getCommandString()
    config.runner = value{"runner"}.getStr("")
    config.setup = value{"setup"}.getCommandString()
    config.group = value{"group"}.getStr("builds")
    config.slot = value{"slot"}.getStr(defaultSlot)
    config.focus = value{"focus"}.getBool(false)
    config.category = value{"category"}.getStr("")
    let mode = value{"mode"}
    if mode != nil and mode.kind == JsonexNodeKind.JString:
      config.mode = mode.getStr().some
    if config.command.len == 0:
      return BuildConfig.none
    return config.some

  proc getBuildConfigs(store = getServiceChecked(ConfigService).runtime): seq[BuildConfig] =
    let builds = store.get("builds", newJexObject())
    if builds == nil or builds.kind != JsonexNodeKind.JObject:
      return
    for name, value in builds.fields.pairs:
      if parseBuildConfig(name, value).getSome(build):
        result.add build

  proc getBuildConfig(name: string): Option[BuildConfig] =
    for config in getBuildConfigs():
      if config.name == name:
        return config.some
    return BuildConfig.none

  proc isActive(state: BuildState): bool = state.status in {Running, Stopping}

  proc fullCommand(self: BuildsView, config: BuildConfig): string =
    ## The command as it is passed to the shell, including the extra arguments of this session.
    result = config.command
    let extra = self.extraArgs.getOrDefault(config.name, "").strip()
    if extra.len > 0:
      result.add " " & extra
    if config.setup.len > 0:
      result = config.setup & "; " & result

  proc anyActive(self: BuildsView): bool =
    for state in self.states.values:
      if state.isActive:
        return true
    return false

  proc finishBuild(self: BuildsView, state: BuildState, exitCode: Option[int]) =
    if not state.isActive:
      return
    state.duration = state.timer.elapsed.float64
    state.exitCode = exitCode
    state.status = if state.status == Stopping:
      Cancelled
    elif exitCode == 0.some:
      Succeeded
    else:
      Failed
    log lvlInfo, &"Build '{state.name}' finished: {state.status}, exit code {exitCode}"
    self.markDirty()

  proc updateTerminalStates(self: BuildsView) =
    ## Detects terminals which were closed by the user.
    let terminals = getServiceChecked(TerminalService)
    for state in self.states.values:
      if state.terminal != nil and not terminals.isOpen(state.terminal):
        state.terminal = nil
        if state.isActive:
          state.status = Stopping
          self.finishBuild(state, int.none)

  proc closeTerminal(state: BuildState, restoreHidden: bool = false) =
    if state.terminal == nil:
      return
    let terminal = state.terminal
    state.terminal = nil
    if getServiceChecked(TerminalService).isOpen(terminal):
      getServiceChecked(LayoutService).closeView(terminal, keepHidden = false, restoreHidden = restoreHidden)

  proc tickWhileActive(self: BuildsView) {.async: (raises: []).} =
    ## Redraws the view every second while builds are running so the elapsed time updates.
    defer:
      self.ticking = false
    while true:
      try:
        await sleepAsync(1000.milliseconds)
      except CatchableError:
        discard
      self.updateTerminalStates()
      self.markDirty()
      if not self.anyActive():
        break

  proc isFileDocument(document: Document): bool =
    ## Documents of real files. Virtual documents like build output (d://) are skipped.
    document != nil and document.filename.len > 0 and not document.filename.startsWith("ed://")

  proc findCurrentDocument(): Option[Document] =
    ## The document of the active editor, otherwise the most recently active editor with a file.
    let layout = getServiceChecked(LayoutService)
    let active = layout.getActiveEditor(includeCommandLine = false, includePopups = false)
    if active.isSome and active.get.currentDocument.isFileDocument:
      return active.get.currentDocument.some
    let views = layout.allViews # The active view is moved to the end of the list.
    for i in countdown(views.high, 0):
      if views[i] of EditorView and views[i].EditorView.document.isFileDocument:
        return views[i].EditorView.document.some

  proc expandVariables(command: string, document: Option[Document], local: bool): Option[string] =
    ## Replaces `${file}` with the current file. Returns none if there is no such file.
    if "${file}" notin command:
      return command.some
    if document.isNone:
      return string.none
    let path = if local: document.get.localizedPath() else: document.get.filename
    return command.replace("${file}", path).some

  proc writeOutput(state: BuildState) =
    if state.outputPath.len == 0:
      return
    if state.outputDocument != nil and state.outputDocument.getTextComponent().getSome(text):
      text.content = state.output
      return
    let path = state.outputPath
    let output = state.output
    asyncSpawn getServiceChecked(VFSService).vfs.write(path, output)

  proc runCustomBuild(self: BuildsView, config: BuildConfig, runner: BuildRunner) =
    let layout = getServiceChecked(LayoutService)

    let document = findCurrentDocument()
    let command = expandVariables(self.fullCommand(config), document, local = false).getOr:
      log lvlError, &"Failed to run build '{config.name}': it needs a file, but no file is open"
      return
    let file = if document.isSome and "${file}" in config.command: document.get.filename else: ""

    var state = self.states.getOrDefault(config.name, nil)
    if state == nil:
      state = BuildState(name: config.name)
      self.states[config.name] = state
    if state.isActive:
      state.control.cancelled = true
      state.status = Stopping
      self.finishBuild(state, int.none)

    inc state.runId
    let runId = state.runId
    state.group = config.group
    state.exitCode = int.none
    state.duration = 0
    state.output = ""
    state.outputPath = "ed://.build-" & config.name.toLowerAscii.multiReplace((" ", "-"), ("/", "-"), ("\\", "-"))
    state.status = Running
    state.timer = startTimer()
    let control = BuildRunControl()
    state.control = control
    self.lastBuild = config.name

    control.output = proc(text: string) {.gcsafe, raises: [].} =
      if state.runId == runId:
        state.output.add text
        state.writeOutput()

    log lvlInfo, &"Run build '{config.name}' with runner '{config.runner}': {command}"
    state.writeOutput()
    state.outputDocument = nil
    let editor = layout.openFile(state.outputPath, slot = config.slot, focus = config.focus)
    if editor.isSome:
      state.outputDocument = editor.get.currentDocument

    let self = self
    proc run() {.async: (raises: []).} =
      var exitCode = int.none
      try:
        exitCode = await runner(BuildRunRequest(name: config.name, command: command, file: file), control)
      except CatchableError as e:
        control.output("\n" & e.msg & "\n")
      if state.runId == runId:
        self.finishBuild(state, exitCode)
        if state.status == Failed and exitCode.isNone:
          control.output("\nThe build could not be run.\n")
    asyncSpawn run()
    self.markDirty()

    if not self.ticking:
      self.ticking = true
      asyncSpawn self.tickWhileActive()
  proc runBuild(self: BuildsView, config: BuildConfig) =
    if config.runner.len > 0:
      if getBuildRunner(config.runner).getSome(runner):
        self.runCustomBuild(config, runner)
      else:
        log lvlError, &"Failed to run build '{config.name}': unknown runner '{config.runner}'"
      return
    let terminals = getServiceChecked(TerminalService)
    let layout = getServiceChecked(LayoutService)
    let configs = getServiceChecked(ConfigService)

    let shellCommand = configs.runtime.get("editor.shells." & config.shell & ".command", "")
    if shellCommand == "":
      log lvlError, &"Failed to run build '{config.name}': Unknown shell '{config.shell}', configure it in 'editor.shells.{config.shell}'"
      return

    var args: seq[string] = @[]
    let shellArgs = configs.runtime.get("editor.shells." & config.shell & ".args", newJexArray())
    if shellArgs != nil and shellArgs.kind == JsonexNodeKind.JArray:
      for arg in shellArgs:
        args.add arg.getStr("")
    let command = expandVariables(self.fullCommand(config), findCurrentDocument(), local = true).getOr:
      log lvlError, &"Failed to run build '{config.name}': it needs a file, but no file is open"
      return
    args.add command

    self.updateTerminalStates()

    var state = self.states.getOrDefault(config.name, nil)
    if state == nil:
      state = BuildState(name: config.name)
      self.states[config.name] = state

    # Close the previous terminal of this build and all finished terminals in the same group.
    if state.isActive:
      state.status = Stopping
      self.finishBuild(state, int.none)
    state.closeTerminal(restoreHidden = true)
    for other in self.states.values:
      if other != state and other.group == config.group and not other.isActive:
        other.closeTerminal(restoreHidden = true)

    inc state.runId
    let runId = state.runId
    state.control = nil
    state.outputPath = ""
    state.outputDocument = nil
    state.group = config.group
    state.exitCode = int.none
    state.duration = 0

    log lvlInfo, &"Run build '{config.name}': {shellCommand} {args}"
    let view = terminals.createTerminalView(shellCommand, CreateTerminalOptions(
      args: args,
      group: config.group,
      mode: config.mode,
      closeOnTerminate: false,
      slot: config.slot,
      focus: config.focus,
      createPty: true,
    ))
    if view == nil:
      log lvlError, &"Failed to create terminal for build '{config.name}'"
      state.status = Failed
      self.markDirty()
      return

    # Restoring the terminal from a session would run the build again.
    view.saveStateImpl = proc(self: View): JsonNode = nil

    state.terminal = view
    state.status = Running
    state.timer = startTimer()
    self.lastBuild = config.name

    let self = self
    discard terminals.onTerminated(view, proc(exitCode: Option[int]) {.gcsafe, raises: [].} =
      if state.runId == runId:
        self.finishBuild(state, exitCode)
    )

    layout.addView(view, slot = config.slot, focus = config.focus)
    self.markDirty()

    if not self.ticking:
      self.ticking = true
      asyncSpawn self.tickWhileActive()

  proc stopBuild(self: BuildsView, state: BuildState) =
    if not state.isActive:
      return
    if state.control != nil:
      log lvlInfo, &"Cancel build '{state.name}'"
      state.control.cancelled = true
      state.status = Stopping
      self.finishBuild(state, int.none)
    elif state.status == Running and state.terminal != nil:
      log lvlInfo, &"Interrupt build '{state.name}'"
      state.status = Stopping
      getServiceChecked(TerminalService).interrupt(state.terminal)
    else:
      log lvlInfo, &"Kill build '{state.name}'"
      state.status = Stopping
      self.finishBuild(state, int.none)
      state.closeTerminal()
    self.markDirty()

  proc showTerminal(self: BuildsView, state: BuildState) =
    let slot = if getBuildConfig(state.name).getSome(config): config.slot else: defaultSlot
    if state.control != nil and state.outputPath.len > 0:
      discard getServiceChecked(LayoutService).openFile(state.outputPath, slot = slot, focus = true)
      return
    if state.terminal == nil:
      return
    getServiceChecked(LayoutService).showView(state.terminal, slot = slot, focus = true)

  proc buildsToggle(view: BuildsView) =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      layout.addView(view, slot = "#small-left", focus = false)

  proc buildsRun(view: BuildsView, name: string = "") =
    if getBuildConfig(name).getSome(config):
      view.runBuild(config)
    else:
      log lvlError, &"Unknown build '{name}', configure it in 'builds.{name}'"

  proc buildsStop(view: BuildsView, name: string = "") =
    if name == "":
      for state in view.states.values:
        view.stopBuild(state)
    elif view.states.contains(name):
      view.stopBuild(view.states.getOrDefault(name, nil))

  proc buildsRerunLast(view: BuildsView) =
    if view.lastBuild == "":
      log lvlWarn, "No build was run yet"
      return
    view.buildsRun(view.lastBuild)

  proc buildsShowTerminal(view: BuildsView, name: string = "") =
    let name = if name == "": view.lastBuild else: name
    view.updateTerminalStates()
    if view.states.contains(name):
      view.showTerminal(view.states.getOrDefault(name, nil))

  proc buildsChoose(view: BuildsView) =
    var builder = SelectorPopupBuilder()
    builder.scope = "choose-build".some
    builder.scaleX = 0.5
    builder.scaleY = 0.5

    var items = newSeq[FinderItem]()
    for config in getBuildConfigs():
      items.add FinderItem(
        displayName: config.name,
        details: @[config.kind, config.description, config.command],
        filterText: config.name & " " & config.description,
      )

    builder.finder = newFinder(newStaticDataSource(items), filterAndSort = true).some
    builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
      view.buildsRun(item.displayName)
      true

    discard getServiceChecked(LayoutService).pushSelectorPopup(builder)

  proc formatDuration(seconds: float64): string =
    let total = max(0, seconds.int)
    if total < 60:
      return &"{total}s"
    return &"{total div 60}m {total mod 60:02}s"

  proc statusText(state: BuildState): string =
    case state.status
    of Idle: ""
    of Running, Stopping: formatDuration(state.timer.elapsed.float64)
    of Succeeded, Failed, Cancelled: formatDuration(state.duration)

  proc statusTextStyle(status: BuildStatus): int =
    case status
    of Idle: int(UiStyleIndexMutedText)
    of Running, Stopping: int(UiStyleIndexInfoText)
    of Succeeded: int(UiStyleIndexHintText)
    of Failed: int(UiStyleIndexErrorText)
    of Cancelled: int(UiStyleIndexWarningText)

  proc sectionTitle(kind: string): string =
    case kind
    of "build": "Build"
    of "run": "Run"
    of "debug": "Debug"
    else: kind.capitalizeAscii

  proc toUiColor(c: chroma.Color): UiColor =
    rgba(c.r.float32, c.g.float32, c.b.float32, c.a.float32)

  proc toChromaColor(c: UiColor): chroma.Color =
    color(c.r, c.g, c.b, c.a)

  const BuildIconSize = 14.0'f32
  const
    FieldName = 0 ## Match field of the label
    FieldCommand = 1 ## Match field of the command shown in the details row
  const PinPath = "M12 17 V22 M5 17 H19 V14 L15 10 L16 3 H8 L9 10 L5 14 Z"
  const PinSvg = smallIconSvg(PinPath)

  proc filledSvg(path: string): string =
    ## Like `smallIconSvg`, but filled.
    SmallIconSvgOpen.replace("fill=\"none\"", "fill=\"white\"") & path & SmallIconSvgClose
  const PinFilledSvg = filledSvg(PinPath)
  const RunSvg = filledSvg("M7 4 L20 12 L7 20 Z")
  const StopSvg = filledSvg("M6 6 H18 V18 H6 Z")
  const KillSvg = smallIconSvg("M6 6 L18 18 M18 6 L6 18")
  const RerunSvg = smallIconSvg("M3 12 A9 9 0 0 1 12 3 A9.75 9.75 0 0 1 18.74 5.74 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 12 21 A9.75 9.75 0 0 1 5.26 18.26 L3 16 M8 16 H3 V21")
  const TerminalSvg = smallIconSvg("M3 5 H21 V19 H3 Z M7 10 L10 13 L7 16 M12 16 H17")

  proc defaultIcon(name: string): string =
    case name.toLowerAscii
    of "build": "build"
    of "run": "run"
    of "debug": "debug"
    of "test": "test"
    of "tools": "tools"
    of "pinned": "pin"
    else: ""

  proc iconSources(spec: string): tuple[svg, glyph: string] =
    ## Icons are a builtin name (build, run, debug, test, tools, pin, folder), svg path data (24x24, stroke only),
    ## a complete `<svg>` source, or any other text which is drawn as a glyph.
    case spec.toLowerAscii
    of "build": (smallIconSvg("M4 20 L14 10 M12 4 L16 2 L22 8 L18 12 Z M3 3 L21 21 M3 3 L4 8 L8 4 Z"), "⚒")
    of "run": (smallIconSvg("M7 4 L20 12 L7 20 Z"), "▶")
    of "debug": (smallIconSvg("M8 8 H16 V15 A4 4 0 0 1 8 15 Z M12 8 V19 M8 12 H4 M16 12 H20 M8 16 H5 M16 16 H19 M9 8 L7 5 M15 8 L17 5"), "✱")
    of "test": (smallIconSvg("M9 3 H15 M10 3 V9 L4 19 Q3 21 5 21 H19 Q21 21 20 19 L14 9 V3 M7 15 H17"), "✓")
    of "tools": (smallIconSvg("M14.7 6.3 A1 1 0 0 0 14.7 7.7 L16.3 9.3 A1 1 0 0 0 17.7 9.3 L21.47 5.53 A6 6 0 0 1 13.53 13.47 L6.62 20.38 A2.12 2.12 0 0 1 3.62 17.38 L10.53 10.47 A6 6 0 0 1 18.47 2.53 L14.71 6.29 Z"), "⚙")
    of "pin": (PinSvg, "★")
    of "folder": (smallIconSvg("M3 6 H10 L12 8 H21 V19 H3 Z"), "▪")
    else:
      if spec.startsWith("<svg"):
        (spec, "•")
      elif spec.len > 1 and spec[0] in {'M', 'm'} and spec[1] in {' ', '0'..'9'}:
        (smallIconSvg(spec), "•")
      else:
        ("", spec)

  proc normalizeCategory(category: string): string =
    category.split('.').mapIt(it.strip()).filterIt(it.len > 0).join(".")

  proc getCategoryIcons(store = getServiceChecked(ConfigService).runtime): Table[string, string] =
    ## Reads the `build-categories` setting, a list like `[{"category": "Nim.Release", "icon": "run"}]`.
    ## (Dotted keys can't be used in an object because settings expand them into nested objects.)
    let categories = store.get("build-categories", newJexArray())
    if categories == nil or categories.kind != JsonexNodeKind.JArray:
      return
    for entry in categories:
      if entry.kind != JsonexNodeKind.JObject:
        continue
      let category = entry{"category"}.getStr("").normalizeCategory
      let icon = entry{"icon"}.getStr("")
      if category.len > 0 and icon.len > 0:
        result[category.toLowerAscii] = icon

  proc categoryIcon(icons: Table[string, string], category: string, inherit: bool): string =
    ## Icon of the category itself, or of its closest parent with an icon if `inherit` is set.
    var parts = category.normalizeCategory.split('.')
    while parts.len > 0 and parts[0].len > 0:
      let key = parts.join(".").toLowerAscii
      if key in icons:
        return icons[key]
      let icon = defaultIcon(parts[^1])
      if icon.len > 0 or not inherit:
        return icon
      parts.setLen(parts.len - 1)

  proc renderIcon(b: var UiBuilder, spec: string, tint: UiColor) =
    let (source, glyph) = iconSources(spec)
    b.node:
      discard b.flex(0, 0)
      if b.backendType == UiBackendType.Terminal or source.len == 0 or
          not b.svg(source, BuildIconSize, BuildIconSize, tint, pixelSnap = true):
        discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text(glyph)

  proc isPinned(self: BuildsView, name: string): bool = name in self.pinned

  proc togglePinned(self: BuildsView, name: string) =
    let index = self.pinned.find(name)
    if index >= 0:
      self.pinned.delete(index)
    else:
      self.pinned.add name
    self.markDirty()

  proc add(parent, node: BuildNode) =
    node.parent = parent
    parent.children.add node

  proc categoryPath(config: BuildConfig): string =
    if config.category.strip().len > 0: config.category else: config.kind.sectionTitle

  proc findOrAddCategory(root: BuildNode, category: string, icons: Table[string, string]): BuildNode =
    ## Creates the nested category nodes for a path like `A.B.C`.
    result = root
    var path = ""
    for part in category.split('.'):
      let part = part.strip()
      if part.len == 0:
        continue
      path = if path.len == 0: part else: path & "." & part
      let key = "category:" & part
      var found: BuildNode = nil
      for child in result.children:
        if child.item.kind == bnkCategory and child.item.key == key:
          found = child
          break
      if found == nil:
        found = BuildNode(item: BuildItem(kind: bnkCategory, key: key, label: part,
          icon: icons.categoryIcon(path, inherit = false)))
        result.add found
      result = found

  proc addBuildNode(parent: BuildNode, config: BuildConfig, icon = "") =
    let node = BuildNode(item: BuildItem(kind: bnkBuild, key: "build:" & config.name, icon: icon,
      label: if config.description.len > 0: config.description else: config.name, config: config))
    parent.add node
    node.add BuildNode(item: BuildItem(kind: bnkDetails, key: "details", config: config))

  proc countBuilds(node: BuildNode): int =
    for child in node.children:
      result += (if child.item.kind == bnkBuild: 1 else: 0) + child.countBuilds()
    if node.item.kind == bnkCategory:
      node.item.buildCount = result

  proc toItemTree(node: BuildNode): ItemTree[BuildItem] =
    var builder = TreeBuilder[BuildItem]()
    for child in node.children:
      let index = builder.add child.item
      if child.children.len > 0:
        builder.addChild(index, child.toItemTree())
    return builder.build()

  proc buildItemKey(item: BuildItem): string = item.key

  proc buildItemCanExpand(item: BuildItem): bool = item.kind != bnkDetails

  proc rebuildTree(self: BuildsView, configs: seq[BuildConfig], icons = getCategoryIcons()) =
    let root = BuildNode(item: BuildItem(kind: bnkCategory, key: "builds"))
    var pinnedConfigs: seq[BuildConfig] = @[]
    for name in self.pinned:
      for config in configs:
        if config.name == name:
          pinnedConfigs.add config
    if pinnedConfigs.len > 0:
      let pinnedNode = BuildNode(item: BuildItem(kind: bnkCategory, key: "pinned", label: "Pinned",
        icon: icons.categoryIcon("Pinned", inherit = false)))
      root.add pinnedNode
      for config in pinnedConfigs:
        pinnedNode.addBuildNode(config, icons.categoryIcon(config.categoryPath, inherit = true))
    for config in configs:
      root.findOrAddCategory(config.categoryPath, icons).addBuildNode(config,
        icons.categoryIcon(config.categoryPath, inherit = true))
    discard root.countBuilds()
    self.tree.setTree(root.toItemTree())

  proc updateBuildTree(self: BuildsView, store: ConfigStore) =
    ## Only rebuilds the tree if the settings (or the pinned builds) changed.
    let configChanged = self.treeConfigStore != store or self.treeConfigRevision != store.revision
    if self.treeBuilt and not configChanged and self.treePinned == self.pinned:
      return
    let configs = if configChanged or not self.treeBuilt: getBuildConfigs(store) else: self.treeConfigs
    let icons = if configChanged or not self.treeBuilt: getCategoryIcons(store) else: self.treeIcons
    if not self.treeBuilt or configs != self.treeConfigs or icons != self.treeIcons or
        self.treePinned != self.pinned:
      if configs.len > 0:
        self.rebuildTree(configs, icons)
      self.treeBuilt = true
      self.treeConfigs = configs
      self.treeIcons = icons
      self.treePinned = self.pinned
    self.treeConfigStore = store
    self.treeConfigRevision = store.revision

  proc autoExpand(self: BuildsView, b: var UiBuilder, row: TreeViewRow, item: BuildItem) =
    # The tree table keeps a single pending expansion, so request one node per frame.
    if row.key notin self.autoExpanded and not self.expandRequested:
      self.expandRequested = true
      self.autoExpanded.incl row.key
      discard b.requestTreeTableExpand(row.cursor)
      self.markDirty()

  proc highlightedText(b: var UiBuilder, text: string, positions: seq[int]) =
    if positions.len > 0 and b.measureStyledText != nil:
      discard b.textRuns(matchRuns(text, positions, b.themeStyle(UiStyleIndexAccent)[].fillColor))

  proc renderCategoryRow(self: BuildsView, b: var UiBuilder, item: BuildItem, row: TreeViewRow) =
    self.autoExpand(b, row, item)
    let rowClicked = b.wasClicked(includeChildren = true)
    b.node("builds-category"):
      # No fillX on the row root: the tree table sets its width.
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      if item.icon.len > 0:
        b.renderIcon(item.icon, b.themeTextStyle(UiStyleIndexLabelText)[].textColor)
      b.node:
        discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexLabelText))
          .text(item.label)
        b.highlightedText(item.label, row.matchPositions(FieldName))
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($item.buildCount)
    if rowClicked:
      discard b.requestTreeTableToggle(row.cursor)

  proc iconButton(b: var UiBuilder, name, source, fallback: string): bool =
    ## Small svg button with a text fallback for the terminal backend and failed svg rendering.
    if b.backendType == UiBackendType.Terminal:
      return b.smallIconButton(name, source, fallback)
    b.node("icon-button-" & name):
      discard b.size(22, 18).flex(0, 0).noChildHover().cornerRadius(3).semanticLabel(name)
      let hovered = b.wasHovered()
      if hovered:
        discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexButtonHover)[].fillColor)
      let textStyle = if hovered: UiStyleIndexButtonHoverText else: UiStyleIndexDefaultText
      b.node:
        if b.svg(source, BuildIconSize, BuildIconSize, b.themeTextStyle(textStyle)[].textColor, pixelSnap = true):
          discard b.position(floor((22 - BuildIconSize) * 0.5'f32), floor((18 - BuildIconSize) * 0.5'f32))
        else:
          discard b.fit().textStyleIndex(int(textStyle)).text(fallback)
      result = b.wasClicked()

  proc renderBuildRow(self: BuildsView, b: var UiBuilder, item: BuildItem, row: TreeViewRow) =
    let config = item.config
    let state = self.states.getOrDefault(config.name, nil)
    let status = if state != nil: state.status else: Idle
    let rowClicked = b.wasClicked(includeChildren = true)
    let pinned = self.isPinned(config.name)
    var buttonClicked = false

    let expanded = b.isTreeTableExpanded(row.cursor)
    if row.key in self.pendingExpand:
      if expanded:
        self.pendingExpand.excl row.key
      elif not self.expandRequested:
        self.expandRequested = true
        discard b.requestTreeTableExpand(row.cursor)
        self.markDirty()

    b.node("build-row"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(2)
      b.layoutVertical:
        discard b.fitY().flex(1.0'f32, 1.0'f32, 0.0'f32).maskChildren()
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.label)
          b.highlightedText(item.label, row.matchPositions(FieldName))
      if status != Idle:
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(status.statusTextStyle()).text(state.statusText())

      # The run/rerun buttons show the icon of the build's category.
      var runSvg = if status == Idle: RunSvg else: RerunSvg
      var runGlyph = if status == Idle: "▶" else: "↻"
      if item.icon.len > 0:
        let (source, glyph) = iconSources(item.icon)
        if source.len > 0:
          runSvg = source
        runGlyph = glyph

      if state != nil and state.terminal != nil:
        if b.iconButton("show-terminal", TerminalSvg, "❐"):
          buttonClicked = true
          b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.showTerminal(state))
      if status in {Running, Stopping}:
        # Stop sends Ctrl+C, pressing it again while stopping kills the build.
        if status == Stopping:
          if b.iconButton("kill", KillSvg, "✖"):
            buttonClicked = true
            b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.stopBuild(state))
        elif b.iconButton("stop", StopSvg, "■"):
          buttonClicked = true
          b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.stopBuild(state))
      elif status == Idle:
        if b.iconButton("run", runSvg, runGlyph):
          buttonClicked = true
          b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.runBuild(config))
      elif b.iconButton("rerun", runSvg, runGlyph):
        buttonClicked = true
        b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.runBuild(config))
      if b.iconButton(if pinned: "unpin" else: "pin", if pinned: PinFilledSvg else: PinSvg,
          if pinned: "★" else: "☆"):
        buttonClicked = true
        b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.togglePinned(config.name))

    if rowClicked and not buttonClicked:
      discard b.requestTreeTableToggle(row.cursor)

  proc wrapLines(b: var UiBuilder, text: string, maxWidth: float32): seq[tuple[text: string, offset: int]] =
    ## Greedy word wrap, long words are split in the middle. Lines are substrings of `text`, `offset` is
    ## the byte offset of the line in `text`.
    let style = b.themeTextStyle(UiStyleIndexMutedText)[]
    proc fits(b: var UiBuilder, s: string): bool =
      maxWidth <= 0 or b.measuredTextSize(s, style.fontId, style.fontSize).x <= maxWidth

    var lineStart = -1
    var lineEnd = 0
    var i = 0
    while i < text.len:
      if text[i] == ' ':
        inc i
        continue
      var j = i
      while j < text.len and text[j] != ' ':
        inc j
      if lineStart >= 0:
        if b.fits(text[lineStart ..< j]):
          lineEnd = j
          i = j
          continue
        result.add (text: text[lineStart ..< lineEnd], offset: lineStart)
      var start = i
      while j - start > 1 and not b.fits(text[start ..< j]):
        var cut = j - 1
        while cut > start + 1 and (b.fits(text[start ..< cut]).not or (text[cut].ord and 0xC0) == 0x80):
          dec cut
        result.add (text: text[start ..< cut], offset: start)
        start = cut
      lineStart = start
      lineEnd = j
      i = j
    if lineStart >= 0:
      result.add (text: text[lineStart ..< lineEnd], offset: lineStart)

  proc renderDetailsRow(self: BuildsView, b: var UiBuilder, item: BuildItem, row: TreeViewRow) =
    let config = item.config
    let positions = row.matchPositions(FieldCommand)
    b.layoutVertical("build-details"):
      discard b.fitY().backendGap(2)
      # Wrapped text is not measured correctly inside tree rows, so wrap using the width from the previous frame.
      b.layoutVertical("build-command"):
        discard b.fillX().fitY().maskChildren()
        let previousIndex = b.previousNodeIndex(b.currentNode.id)
        let width = if previousIndex >= 0: b.previousFrame.nodes[previousIndex].size.x else: 0.0'f32
        if width != self.commandWidth:
          self.commandWidth = width
          self.markDirty()
        for (line, offset) in b.wrapLines(self.fullCommand(config), width):
          b.node:
            discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).textColor(self.commandColor).text(line)
            var lineMatches: seq[int]
            for pos in positions:
              if pos >= offset and pos < offset + line.len:
                lineMatches.add pos - offset
            b.highlightedText(line, lineMatches)
      b.node:
        discard b.fillX().fitY()
        let fieldIndex = b.nodes.len
        var extra = self.extraArgs.getOrDefault(config.name, "")
        let submitted = b.textField(extra, "Additional arguments")
        b.withParent(fieldIndex):
          discard b.fitX(false).fillX().maskChildren()
        if extra != self.extraArgs.getOrDefault(config.name, ""):
          self.extraArgs[config.name] = extra
          self.markDirty()
        if submitted:
          b.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.runBuild(config))

  proc renderBuildTreeRow(b: var UiBuilder, item: BuildItem, row: TreeViewRow) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      try:
        let self = gBuildsView
        case item.kind
        of bnkCategory: self.renderCategoryRow(b, item, row)
        of bnkBuild: self.renderBuildRow(b, item, row)
        of bnkDetails: self.renderDetailsRow(b, item, row)
      except Exception:
        discard

  proc renderBuildsNui(self: BuildsView, nui: var UiBuilder) =
    {.cast(gcsafe).}:
      let dirty = self.dirty
      self.resetDirty()
      try:
        self.updateTerminalStates()
        let layout = getServiceChecked(LayoutService)
        self.expandRequested = false
        self.updateBuildTree(getServiceChecked(ConfigService).runtime)
        let mutedColor = nui.themeTextStyle(UiStyleIndexMutedText)[].textColor.toChromaColor
        self.commandColor = getServiceChecked(ThemeService).theme.tokenColor("comment", mutedColor).toUiColor

        var activeCount = 0
        for state in self.states.values:
          if state.isActive:
            inc activeCount

        nui.viewPanel("builds", self.active, true,
            getServiceChecked(ConfigService).runtime,
            ViewPanelOptions(cacheSubtree: true, cacheDirty: dirty or nui.focusedNode != noneNodeId())
              .withViewActions(layout, self)):
          nui.node:
            discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText))
              .text(if activeCount > 0: &"Builds ({activeCount} running)" else: "Builds")
        do:
          if nui.wasClicked(includeChildren = true):
            layout.tryActivateView(self)

          nui.layoutVertical("builds-content"):
            # The scrollbar is drawn over the content, so keep it from covering the buttons and text.
            let scrollbarWidth = if nui.backendType == UiBackendType.Terminal: 0.0'f32 else: 12.0'f32
            discard nui.anchorsX(0, 1).offsetsX(0, -scrollbarWidth).anchorsY(0, 1).offsetsY(0, 0).finishAnchors()
            if self.treeConfigs.len == 0:
              nui.node:
                discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText))
                  .text("No builds configured. Add them to the 'builds' setting.")
            else:
              nui.build(self.tree)
      except Exception as e:
        log lvlError, &"Failed to render builds view: {e.msg}"

  proc newBuildsView(): BuildsView =
    let view = BuildsView()
    result = view
    view.tree = newTreeView[BuildItem]("builds-tree", renderBuildTreeRow, buildItemKey, buildItemCanExpand)
    view.tree.setMatcher(fuzzyMatcher[BuildItem]([
      FuzzyField[BuildItem](id: FieldName, weight: 1.0,
        text: proc(item: BuildItem): string {.gcsafe, raises: [].} = item.label),
      FuzzyField[BuildItem](id: FieldCommand, weight: 1.0,
        text: proc(item: BuildItem): string {.gcsafe, raises: [].} =
          if item.kind == bnkDetails: view.fullCommand(item.config) else: ""),
    ]))
    view.tree.searchHint = "Search builds..."
    view.tree.options.columns = @[tableColumnFill()]
    view.tree.options.showIndentationLines = true
    view.tree.options.highlightHoveredRow = true
    view.tree.options.expandCollapseButtons = false
    view.tree.options.indentationStep = 12.0'f32
    view.tree.setFilterOptions(FilterOptions(scope: AllNodes, display: WithParents, sort: PerNodeSort, trackBest: 3))
    view.tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()
    result.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      let focused = getServiceChecked(PlatformService).platform.nui.focusedNode
      self.BuildsView.tree.getEventHandlers(focused)
    result.renderNuiImpl = proc(view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderBuildsNui(view.BuildsView, nui)
    result.kindImpl = proc(self: View): string = "builds"
    result.descImpl = proc(self: View): string = "Builds"
    result.displayImpl = proc(self: View): string = "Builds"
    result.copyImpl = proc(self: View): View = self
    result.saveLayoutImpl = proc(self: View, discardedViews: HashSet[Id]): JsonNode =
      result = newJObject()
      result["kind"] = "builds".toJson
    result.saveStateImpl = proc(self: View): JsonNode =
      result = newJObject()
      result["kind"] = "builds".toJson

  proc saveBuildsSession(view: BuildsView): JsonNode =
    result = newJObject()
    var args = newJObject()
    for name, extra in view.extraArgs.pairs:
      if extra.len > 0:
        args[name] = extra.toJson
    result["args"] = args
    result["pinned"] = view.pinned.toJson
    result["treeExpansion"] = view.tree.table.saveTreeExpansion()
    result["autoExpanded"] = view.autoExpanded.saveTreeDefaults()
    if view.pendingExpand.len > 0:
      result["expanded"] = view.pendingExpand.saveTreeDefaults()

  proc loadBuildsSession(view: BuildsView, data: JsonNode) =
    view.extraArgs.clear()
    view.pinned.setLen(0)
    view.pendingExpand.clear()
    if data == nil or data.kind != JObject:
      log lvlError, "Failed to restore builds session: expected an object"
      return
    try:
      let expansion = if data.hasKey("treeExpansion"):
        loadTreeExpansion(data["treeExpansion"]) else: @[]
      let defaults = if data.hasKey("autoExpanded"):
        loadTreeDefaults(data["autoExpanded"]) else: initHashSet[string]()
      view.tree.table.restoreExpansionState(expansion)
      view.autoExpanded = defaults
    except CatchableError as e:
      log lvlError, "Failed to restore builds tree expansion: ", e.msg
    if data.hasKey("expanded") and data["expanded"].kind == JArray:
      for key in data["expanded"]:
        if key.kind == JString:
          view.pendingExpand.incl key.getStr()
    if data.hasKey("args") and data["args"].kind == JObject:
      for name, extra in data["args"].pairs:
        if extra.kind == JString:
          view.extraArgs[name] = extra.getStr()
    if data.hasKey("pinned") and data["pinned"].kind == JArray:
      for name in data["pinned"]:
        if name.kind == JString and name.getStr() notin view.pinned:
          view.pinned.add name.getStr()
    view.markDirty()

  include generated/builds_commands

  proc init_module_builds*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize init_module_builds: no services found"
      return

    let layout = services.getServiceChecked(LayoutService)
    let configService = services.getServiceChecked(ConfigService)
    configService.registerSetting(SettingDescription(key: "builds", name: "builds", kind: SettingKind.Other,
      typeName: "object", default: "{}",
      docs: "Builds which can be run from the builds view, by name."))
    configService.registerSetting(SettingDescription(key: "build-categories", name: "build-categories",
      kind: SettingKind.Json, typeName: "seq[object]", list: true, default: "[]",
      docs: "Icons for build categories, e.g. {\"category\": \"Nim.Release\", \"icon\": \"run\"}."))

    let view = newBuildsView()
    {.gcsafe.}:
      gBuildsView = view

    services.getServiceChecked(SessionService).addSaveHandler "builds",
      proc(): JsonNode = view.saveBuildsSession(),
      proc(data: JsonNode) = view.loadBuildsSession(data)

    layout.addViewFactory "builds", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(getServiceChecked(CommandService))
