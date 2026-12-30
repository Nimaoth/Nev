#use layout command_service vfs_service session toast
import std/[json, tables, strutils, options, sequtils, algorithm, math, sets]
import service, view

const currentSourcePath2 = currentSourcePath()
include module_base

## Settings editor: a docked view which lists all settings in a searchable tree (`TreeView[SettingItem]`) and
## edits them in the config files on disk (`settings_edit`).
##
## - The tree is made of groups (the dotted key prefixes), settings and, below each setting, the value of every
##   layer (store) which sets it. Settings which aren't registered (`ConfigService.registerSetting`) but appear in
##   config files are listed with a JSON editor.
## - Changes are written to the config file of the selected scope (user, workspace, ...). The file is edited in
##   place, so comments and formatting are kept. The tree is rebuilt when the config changed.

when implModule:
  import misc/[custom_async, custom_logger, jsonex, item_tree, item_tree_filter, event, myjsonutils, id]
  import results
  import nimsumtree/arc
  import layout/layout, command_service, vfs, vfs_service, platform, view_panel, config_provider, custom_widgets,
    document, document_editor, toast, session
  import nuigi
  from nuigi/widgets import tableColumnFill, tableColumnFixed, checkbox, dropdown, TableColumn
  import nuigi/debug/profiler
  import nuigi/widgets/[tree_table, textfield]
  import tree_view, setting_layers, settings_edit
  import input_handler/input_handler

  logCategory "settings-editor"

  const
    ResetIcon = smallIconSvg("M3 7 V13 H9 M3 13 A9 9 0 1 0 6 6")
    HomeConfigFile = "config://" & "/settings.json"
    AppConfigFile = "app://config" & "/settings.json"
    WorkspaceConfigFile = "ws0://.nev" & "/settings.json"
    FieldName = 0
    FieldKey = 1
    FieldDocs = 2
    ValueFieldWidth = 250.0'f32 ## Width of the text fields, fits the fixed value column

  type
    SettingItemKind = enum Group, Setting, LayerValue

    SettingData = object
      ## Shared by copies of an item, which are made for every rendered row and every frame.
      matchKey: string ## Full key of a setting, searched. Empty for other items.
      key: string ## Key of the setting (also for its layers).
      desc: SettingDescription
      displayValue: string ## Setting: text of the effective value (of the default if no store sets it).
      source: string ## Setting: store the value comes from.
      inScope: bool ## Setting: the selected scope sets it. Layer: the store is the selected scope.
      layerText: string ## Layer: value as JSON.
      layerNote: string
      filename: string ## Layer: file of the store, empty if it isn't backed by a file.
      count: int ## Group: number of settings below it.

    SettingItem = object
      kind: SettingItemKind
      name: string
      data: Arc[SettingData]

    SettingScope = object
      label: string
      filename: string

    SettingsView* = ref object of View
      config: ConfigService
      vfs: VFS
      tree: TreeView[SettingItem]
      scopes: seq[SettingScope]
      scopeIndex: int
      lastRevision: int
      lastStoreCount: int
      rebuildRequested: bool
      hasBuilt: bool
      terminalColumns: bool
      buffers: Table[string, string] ## Text of the edit fields by setting key
      synced: Table[string, string] ## Value the buffer was initialized from
      optimistic: Table[string, JsonNodeEx] ## Values just written, shown until the config reloaded
      pendingScope: string ## Filename of the scope to select once scopes are known (from the session)

    TrieNode = ref object
      name: string
      children: OrderedTable[string, TrieNode]
      desc: Option[SettingDescription]

  var gSettingsView: SettingsView

  const RuntimeConfigFile = "settings://runtime"

  proc isFileStore(filename: string): bool = filename.len > 0 and not filename.startsWith("settings://")

  proc isScopeStore(filename: string): bool = filename.isFileStore or filename == RuntimeConfigFile

  proc itemKey(item: SettingItem): string =
    case item.kind
    of Group: "g:" & item.name
    of Setting: "s:" & item.name
    of LayerValue: "l:" & item.name

  proc fromJsonText(text: string): JsonNodeEx =
    try:
      return text.parseJsonex()
    except CatchableError:
      return newJexNull()

  proc displayText(value: JsonNodeEx): string =
    if value.isNil:
      return ""
    if value.kind == JsonexNodeKind.JString:
      return value.str
    return $value

  proc currentScope(view: SettingsView): SettingScope =
    if view.scopeIndex in 0 ..< view.scopes.len:
      return view.scopes[view.scopeIndex]

  proc computeScopes(view: SettingsView) =
    let previous = if view.pendingScope.len > 0: view.pendingScope else: view.currentScope().filename
    view.pendingScope = ""
    view.scopes = @[SettingScope(label: "Runtime", filename: RuntimeConfigFile)]
    var known = [HomeConfigFile, WorkspaceConfigFile, AppConfigFile]
    for store in view.config.runtime.parentStores:
      if store.filename.isFileStore and store.filename notin known:
        view.scopes.add SettingScope(label: store.name, filename: store.filename)
    view.scopes.add SettingScope(label: "Workspace", filename: WorkspaceConfigFile)
    view.scopes.add SettingScope(label: "User", filename: HomeConfigFile)
    view.scopes.add SettingScope(label: "App", filename: AppConfigFile)

    for i, scope in view.scopes:
      if scope.filename == HomeConfigFile:
        view.scopeIndex = i
    for i, scope in view.scopes:
      if scope.filename == previous:
        view.scopeIndex = i

  proc collectDescriptions(view: SettingsView): seq[SettingDescription] =
    ## Registered settings plus settings which only appear in config files.
    var known = initTable[string, SettingDescription]()
    for desc in view.config.getSettingDescriptions():
      known[desc.key] = desc

    proc visit(node: JsonNodeEx, path: seq[string], known: var Table[string, SettingDescription]) =
      if node.kind == JsonexNodeKind.JObject:
        for name, child in node.fields.pairs:
          if '.' in name or name.len == 0:
            continue
          visit(child, path & name, known)
      elif path.len > 0:
        let key = path.join(".")
        if key notin known:
          known[key] = SettingDescription(key: key, group: path[0 ..< path.high].join("."), name: path[^1],
            kind: SettingKind.Json, typeName: "any", default: "null")

    for store in view.config.runtime.parentStores:
      if store.filename.isScopeStore:
        visit(store.settings, @[], known)

    for desc in known.values:
      result.add desc
    result.sort(proc(a, b: SettingDescription): int = cmp(a.key, b.key))

  proc layerNote(layer: SettingLayer): string =
    if layer.hidden: "replaced by a higher layer"
    elif layer.extend and layer.value != nil and layer.value.kind in {JsonexNodeKind.JObject, JsonexNodeKind.JArray}: "extends"
    else: ""

  proc buildSettingItem(view: SettingsView, desc: SettingDescription, scope: SettingScope,
      layerItems: var seq[SettingItem]): SettingItem =
    let layers = view.config.runtime.settingLayers(desc.key)
    var data = SettingData(matchKey: desc.key, key: desc.key, desc: desc, source: "default")
    data.displayValue = if layers.effective != nil: layers.effective.displayText
      else: desc.default.fromJsonText.displayText
    for layer in layers.layers:
      if layer.value == nil:
        continue
      let filename = if layer.store.filename.isScopeStore: layer.store.filename else: ""
      let label = if layer.store.filename == "settings://base": "default"
        elif filename == HomeConfigFile: "User"
        elif filename == WorkspaceConfigFile: "Workspace"
        elif filename == AppConfigFile: "App"
        elif filename == RuntimeConfigFile: "Runtime"
        else: layer.store.name
      layerItems.add SettingItem(kind: LayerValue, name: label, data: Arc.new(SettingData(key: desc.key,
        layerText: $layer.value, layerNote: layer.layerNote, filename: filename, inScope: filename == scope.filename)))
      if layer.winning:
        data.source = label
      if filename == scope.filename:
        data.inScope = true
    return SettingItem(kind: Setting, name: desc.name, data: Arc.new(data))

  proc insertDescription(root: TrieNode, desc: SettingDescription) =
    var node = root
    for part in desc.key.split('.'):
      if part notin node.children:
        node.children[part] = TrieNode(name: part)
      node = node.children[part]
    node.desc = desc.some

  proc buildNode(view: SettingsView, node: TrieNode, scope: SettingScope, count: var int): ItemTree[SettingItem] =
    var builder = TreeBuilder[SettingItem]()
    for child in node.children.values:
      if child.desc.isSome:
        var layerItems: seq[SettingItem]
        let index = builder.add view.buildSettingItem(child.desc.get, scope, layerItems)
        if layerItems.len > 0:
          builder.addChild(index, newTree(layerItems))
        inc count
      if child.children.len > 0:
        var below = 0
        let sub = view.buildNode(child, scope, below)
        let index = builder.add SettingItem(kind: Group, name: child.name, data: Arc.new(SettingData(count: below)))
        builder.addChild(index, sub)
        count += below
    return builder.build()

  proc rebuild(view: SettingsView) =
    view.rebuildRequested = false
    view.lastRevision = view.config.runtime.revision
    var stores = 0
    for _ in view.config.runtime.parentStores:
      inc stores
    view.lastStoreCount = stores
    view.optimistic.clear()
    view.computeScopes()

    let root = TrieNode()
    for desc in view.collectDescriptions():
      root.insertDescription(desc)
    var count = 0
    let scope = view.currentScope()
    view.tree.setTree(view.buildNode(root, scope, count), autoExpand = not view.hasBuilt)
    view.hasBuilt = true

  proc requestRebuild(view: SettingsView) =
    view.rebuildRequested = true
    view.markDirty()

  proc hasUnsavedChanges(filename: string): bool =
    let docs = getServiceChecked(DocumentEditorService)
    let doc = docs.getDocumentByPath(filename)
    return doc.isSome and not doc.get.requiresLoad and doc.get.lastSavedRevision != doc.get.revision

  proc showError(message: string) =
    log lvlError, message
    getServiceChecked(ToastService).showToast("Settings", message, "error")

  proc commitSetting(view: SettingsView, key: string, value: JsonNodeEx) {.async: (raises: []).} =
    let scope = view.currentScope()
    if scope.filename.len == 0:
      return
    if scope.filename == RuntimeConfigFile:
      view.config.runtime.set(key, value)
      view.config.onConfigChanged.invoke()
      view.requestRebuild()
      return
    if scope.filename.hasUnsavedChanges():
      showError(&"'{scope.filename}' has unsaved changes, save or close it first")
      return
    view.optimistic[key] = value
    let store = view.config.stores.getOrDefault(scope.filename)
    let r = await writeSettingToFile(view.vfs, scope.filename, store, key, value)
    if r.isErr:
      view.optimistic.del(key)
      showError(&"Failed to change '{key}': {r.error}")
    elif store.isNil:
      # The file was just created. Don't wait for the file watcher (the directory may not have existed when
      # watching started), load it into the config chain now.
      discard getServiceChecked(CommandService).executeCommand("reload-config", record = false)
    view.requestRebuild()

  proc resetSetting(view: SettingsView, key: string, filename: string) {.async: (raises: []).} =
    if filename == RuntimeConfigFile:
      view.config.runtime.clear(key)
      view.config.onConfigChanged.invoke()
      view.requestRebuild()
      return
    if filename.hasUnsavedChanges():
      showError(&"'{filename}' has unsaved changes, save or close it first")
      return
    let store = view.config.stores.getOrDefault(filename)
    let r = await removeSettingFromFile(view.vfs, filename, store, key)
    if r.isErr:
      showError(&"Failed to remove '{key}' from '{filename}': {r.error}")
    view.requestRebuild()

  proc parseInput(desc: SettingDescription, text: string, outValue: var JsonNodeEx, error: var string): bool =
    case desc.kind
    of SettingKind.Int:
      try:
        outValue = newJexInt(parseBiggestInt(text.strip()))
        return true
      except ValueError:
        error = "Expected an integer"
    of SettingKind.Float:
      try:
        outValue = newJexFloat(parseFloat(text.strip()))
        return true
      except ValueError:
        error = "Expected a number"
    of SettingKind.String:
      outValue = newJexString(text)
      return true
    else:
      try:
        outValue = text.parseJsonex()
        return true
      except CatchableError as e:
        if desc.kind == SettingKind.Regex:
          outValue = newJexString(text)
          return true
        error = "Invalid JSON: " & e.msg
    return false

  proc currentText(view: SettingsView, item: SettingItem): string =
    if item.data.get.key in view.optimistic:
      return view.optimistic[item.data.get.key].displayText
    return item.data.get.displayValue

  proc renderSettingValue(b: var UiBuilder, view: SettingsView, item: SettingItem) {.gcsafe, raises: [].} =
    prof("renderSettingValue")
    let desc = item.data.get.desc
    let text = view.currentText(item)
    if desc.kind == SettingKind.Bool and not desc.list:
      var value = text == "true"
      if b.checkbox("", value):
        asyncSpawn view.commitSetting(item.data.get.key, newJexBool(value))
    elif desc.kind == SettingKind.Enum and not desc.list:
      var selected = desc.enumValues.find(text)
      if b.dropdown(desc.enumValues, selected, "Select"):
        if selected in 0 ..< desc.enumValues.len:
          asyncSpawn view.commitSetting(item.data.get.key, newJexString(desc.enumValues[selected]))
    else:
      if item.data.get.key notin view.buffers or view.synced.getOrDefault(item.data.get.key) != text:
        view.buffers[item.data.get.key] = text
        view.synced[item.data.get.key] = text
      var buffer = view.buffers[item.data.get.key]
      let terminal = b.backendType == UiBackendType.Terminal
      let submitted = b.textField(buffer, item.name, minWidth = if terminal: 0.0'f32 else: ValueFieldWidth,
        maxWidth = if terminal: 28.0'f32 else: ValueFieldWidth)
      view.buffers[item.data.get.key] = buffer
      if submitted:
        if buffer.len == 0 and desc.optional:
          asyncSpawn view.resetSetting(item.data.get.key, view.currentScope().filename)
        else:
          var parsed: JsonNodeEx
          var error = ""
          if desc.parseInput(buffer, parsed, error):
            asyncSpawn view.commitSetting(item.data.get.key, parsed)
          else:
            showError("'" & item.data.get.key & "': " & error)

  proc renderRowLabel(b: var UiBuilder, name: string, row: TreeViewRow, suffix = "", style = UiStyleIndexDefaultText) =
    ## `suffix` is shown after the name in muted text.
    b.layoutHorizontal:
      discard b.fillX().fitY().backendGap(8)
      b.node:
        discard b.fit().textStyleIndex(int(style))
        discard b.text(name)
        if b.wasClicked():
          discard b.requestTreeTableToggle(row.cursor)
        let positions = row.matchPositions(FieldName)
        if positions.len > 0 and b.measureStyledText != nil:
          discard b.textRuns(matchRuns(name, positions, b.themeStyle(UiStyleIndexAccent)[].fillColor))
      if suffix.len > 0:
        b.node:
          discard b.fit().alignCenter().textStyleIndex(int(UiStyleIndexMutedText))
          discard b.text(suffix)

  proc renderSettingRow(b: var UiBuilder, view: SettingsView, item: SettingItem, row: TreeViewRow) {.gcsafe, raises: [].} =
    ## Every top level node is a cell of the table: name | source | value | reset.
    try:
      prof("renderSettingRow")
      discard b.pushId(item.itemKey & ":" & item.data.get.key)
      case item.kind
      of Group:
        prof("group")
        b.renderRowLabel(item.name, row, $item.data.get.count)
      of Setting:
        prof("setting")
        b.renderRowLabel(item.name, row, item.data.get.source)
        b.layoutHorizontal("value-and-reset"):
          discard b.fit().backendGap(4)
          b.renderSettingValue(view, item)
          if item.data.get.inScope:
            if b.smallIconButton("Reset", ResetIcon, "↺"):
              asyncSpawn view.resetSetting(item.data.get.key, view.currentScope().filename)
      of LayerValue:
        prof("layer-value")
        let note = if item.data.get.layerNote.len > 0: " (" & item.data.get.layerNote & ")" else: ""
        b.node:
          discard b.fillX().fitY().textStyleIndex(int(UiStyleIndexMutedText))
          discard b.text(item.name & note & "  " & item.data.get.layerText)
        if item.data.get.filename.len > 0 and item.data.get.filename != AppConfigFile:
          if b.smallIconButton("Remove from " & item.name, ResetIcon, "↺"):
            asyncSpawn view.resetSetting(item.data.get.key, item.data.get.filename)
      discard b.popId()
    except CatchableError as e:
      log lvlError, "Failed to render settings row: ", e.msg

  proc settingColumns(terminal: bool): seq[TableColumn] =
    ## Fixed widths, so scrolling and editing never changes the layout. Name and scope | value and reset.
    if terminal:
      @[tableColumnFill(), tableColumnFixed(34)]
    else:
      @[tableColumnFill(), tableColumnFixed(ValueFieldWidth + 40)]

  proc newSettingsTree(view: SettingsView): TreeView[SettingItem] =
    let tree = newTreeView[SettingItem]("settings-tree",
      proc(b: var UiBuilder, item: SettingItem, row: TreeViewRow) {.gcsafe, raises: [].} =
        renderSettingRow(b, view, item, row),
      itemKey)
    result = tree
    tree.setMatcher(fuzzyMatcher[SettingItem]([
      FuzzyField[SettingItem](id: FieldName, text: proc(item: SettingItem): string = item.name, weight: 1.0),
      FuzzyField[SettingItem](id: FieldKey, text: proc(item: SettingItem): string = item.data.get.matchKey, weight: 0.8),
      FuzzyField[SettingItem](id: FieldDocs, text: proc(item: SettingItem): string = item.data.get.desc.docs, weight: 0.3),
    ]))
    tree.searchHint = "Search settings..."
    tree.options.columns = settingColumns(false)
    tree.options.showIndentationLines = true
    tree.options.highlightHoveredRow = true
    tree.options.expandCollapseButtons = true
    tree.setFilterOptions(FilterOptions(scope: AllNodes, display: WithParents, sort: PerNodeSort, trackBest: 3))
    tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()

  proc renderSettingsNui(self: SettingsView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      var stores = 0
      for _ in self.config.runtime.parentStores:
        inc stores
      if self.rebuildRequested or self.config.runtime.revision != self.lastRevision or stores != self.lastStoreCount:
        self.rebuild()
      self.resetDirty()
      let terminal = nui.backendType == UiBackendType.Terminal
      if terminal != self.terminalColumns:
        self.terminalColumns = terminal
        self.tree.options.columns = settingColumns(terminal)

      nui.viewPanel("settings", self.active, true, self.config.runtime, ViewPanelOptions(padding: 4)
          .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText)).text("Settings")
      do:
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)
        nui.layoutVertical("settings-content"):
          discard nui.fillX().fillY().backendGap(4)
          nui.layoutHorizontal("settings-scope"):
            discard nui.fillX().fitY().backendGap(6)
            nui.node:
              discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText)).text("Save changes to")
            var selected = self.scopeIndex
            let labels = self.scopes.mapIt(it.label)
            if nui.dropdown(labels, selected, "Save to"):
              self.scopeIndex = selected
              self.requestRebuild()
            nui.node:
              discard nui.fillX().fitY().textStyleIndex(int(UiStyleIndexSmallText))
              discard nui.text(self.currentScope().filename)
          nui.layoutVertical("settings-tree-container"):
            discard nui.fillX().fillY()
            nui.build(self.tree)

  proc kind(self: SettingsView): string = "settings"
  proc desc(self: SettingsView): string = "Settings"
  proc display(self: SettingsView): string = "Settings"
  proc copy(self: SettingsView): View = self

  proc saveLayout(self: SettingsView, discardedViews: HashSet[Id]): JsonNode =
    result = newJObject()
    result["kind"] = "settings".toJson

  proc saveState(self: SettingsView): JsonNode =
    result = newJObject()
    result["kind"] = "settings".toJson

  proc newSettingsView(config: ConfigService, vfs: VFS): SettingsView =
    let view = SettingsView(config: config, vfs: vfs, rebuildRequested: true)
    result = view
    view.tree = view.newSettingsTree()
    view.renderNuiImpl = proc(view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderSettingsNui(view.SettingsView, nui)
    view.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      let settings = self.SettingsView
      let focused = getServiceChecked(PlatformService).platform.nui.focusedNode
      settings.tree.getEventHandlers(focused)
    view.kindImpl = proc(self: View): string = kind(self.SettingsView)
    view.descImpl = proc(self: View): string = desc(self.SettingsView)
    view.displayImpl = proc(self: View): string = display(self.SettingsView)
    view.copyImpl = proc(self: View): View = copy(self.SettingsView)
    view.saveLayoutImpl = proc(self: View, discardedViews: HashSet[Id]): JsonNode =
      saveLayout(self.SettingsView, discardedViews)
    view.saveStateImpl = proc(self: View): JsonNode =
      saveState(self.SettingsView)

  proc getSettingsView(): SettingsView =
    {.gcsafe.}:
      if gSettingsView.isNil:
        raise newException(ValueError, "Settings view not initialized")
      gSettingsView

  proc settingsEditorToggle(view: SettingsView) {.gcsafe, raises: [].} =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      view.requestRebuild()
      layout.addView(view, focus = true)

  proc settingsEditorSetScope(view: SettingsView, scope: string = "") {.gcsafe, raises: [].} =
    view.computeScopes()
    for i, s in view.scopes:
      if cmpIgnoreCase(s.label, scope) == 0 or s.filename == scope:
        view.scopeIndex = i
        view.requestRebuild()
        return
    showError("Unknown scope '" & scope & "'")

  proc settingsEditorExpandAll(view: SettingsView) {.gcsafe, raises: [].} =
    view.tree.expandAll()
    view.markDirty()

  proc settingsEditorSetSetting(view: SettingsView, key: string, value: string) {.gcsafe, raises: [].} =
    try:
      asyncSpawn view.commitSetting(key, value.parseJsonex())
    except CatchableError as e:
      showError("Invalid value for '" & key & "': " & e.msg)

  include generated/settings_editor_commands

  proc init_module_settings_editor*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize settings editor: no services found"
      return

    gSettingsView = newSettingsView(
      services.getServiceChecked(ConfigService),
      services.getServiceChecked(VFSService).vfs)
    let view = gSettingsView
    let layout = services.getServiceChecked(LayoutService)

    services.getServiceChecked(SessionService).addSaveHandler "settings-editor",
      proc(): JsonNode = %*{"scope": view.currentScope().filename},
      proc(data: JsonNode) =
        if data != nil and data.kind == JObject and data.hasKey("scope") and data["scope"].kind == JString:
          view.pendingScope = data["scope"].getStr()
          view.requestRebuild()

    layout.addViewFactory "settings", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(services.getServiceChecked(CommandService))
