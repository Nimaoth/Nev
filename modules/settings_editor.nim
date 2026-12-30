#use layout command_service vfs_service session toast setting_renderers event_service input_handler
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
  import misc/[custom_async, custom_logger, jsonex, jsonex_edit, item_tree, item_tree_filter, event, myjsonutils, id, rope_utils]
  import results
  import nimsumtree/[arc, rope]
  import layout/layout, command_service, vfs, vfs_service, platform, view_panel, config_provider, custom_widgets,
    document, document_editor, text_editor_component, toast, session, setting_renderers, event_service
  import nuigi
  from nuigi/widgets import tableColumnFill, tableColumnFixed, checkbox, dropdown, button, TableColumn
  import nuigi/debug/profiler
  import nuigi/widgets/[tree_table, textfield]
  import tree_view, setting_layers, settings_edit
  import input_handler/input_handler

  logCategory "settings-editor"

  const
    ResetIcon = smallIconSvg("M3 7 V13 H9 M3 13 A9 9 0 1 0 6 6")
    ExtendIcon = smallIconSvg("M12 5 V19 M5 12 H19")
    OverrideIcon = smallIconSvg("M5 9 H19 M5 15 H19")
    OpenIcon = smallIconSvg("M9 5 H5 V19 H19 V15 M12 12 L20 4 M14 4 H20 V10")
    DeleteIcon = smallIconSvg("M5 7 H19 M9 7 V4 H15 V7 M7 7 L8 20 H16 L17 7")
    HomeConfigFile = "config://" & "/settings.json"
    AppConfigFile = "app://config" & "/settings.json"
    WorkspaceConfigFile = "ws0://.nev" & "/settings.json"
    FieldName = 0
    FieldKey = 1
    FieldDocs = 2
    FieldExtra = 3
    NameColumnWidth = 380.0'f32

  type
    SettingItemKind = enum Group, Setting, LayerValue

    SettingData = object
      ## Shared by copies of an item, which are made for every rendered row and every frame.
      matchKey: string ## Full key of a setting, searched. Empty for other items.
      key: string ## Key of the setting (also for its layers).
      desc: SettingDescription
      rendererId: SettingRendererHandle ## Setting: the renderer of the value. Looked up by handle, not stored, since removed renderers must not be kept alive from other threads.
      extraText: string ## Setting: text from the renderer which is searched in addition to the name, key and docs.
      displayValue: string ## Setting: text of the effective value (of the default if no store sets it).
      source: string ## Setting: store the value comes from.
      inScope: bool ## Setting: the selected scope sets it. Layer: the store is the selected scope.
      layerText: string ## Layer: value as JSON.
      ownText: string ## Setting: value as JSON in the selected scope, empty if it doesn't set it.
      ownExtend: bool ## Setting: the value in the selected scope extends the lower layers.
      ownCollection: bool ## Setting: the value in the selected scope is an array or object, so extend/override matters.
      sourceFile: string ## Setting: file of the store the effective value comes from, empty if it isn't a file.
      deletable: bool ## Setting: an entry shown by a subtree renderer (e.g. one provider), removed with the delete button.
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
      renderers: SettingRenderers
      actions: SettingActions
      editState: SettingEditState
      inputHandler: EventHandler
      exactSubtrees: HashSet[string]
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
      layerItems: var seq[SettingItem], rendererId = -1, deletable = false): SettingItem =
    let layers = view.config.runtime.settingLayers(desc.key)
    let rendererId = if rendererId >= 0: rendererId else: view.renderers.resolveSettingRenderer(desc.key, desc.kind)
    var data = SettingData(matchKey: desc.key, key: desc.key, desc: desc, source: "default", rendererId: rendererId,
      extraText: view.renderers.settingSearchText(rendererId, desc), deletable: deletable)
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
        data.sourceFile = filename
      if filename == scope.filename:
        data.inScope = true
        data.ownText = $layer.value
        data.ownExtend = layer.extend
        data.ownCollection = layer.value.kind in {JsonexNodeKind.JObject, JsonexNodeKind.JArray}
    return SettingItem(kind: Setting, name: desc.name, data: Arc.new(data))

  proc insertDescription(root: TrieNode, desc: SettingDescription) =
    var node = root
    for part in desc.key.split('.'):
      if part notin node.children:
        node.children[part] = TrieNode(name: part)
      node = node.children[part]
    node.desc = desc.some

  proc hasDescription(root: TrieNode, key: string): bool =
    var node = root
    for part in key.split('.'):
      if part notin node.children:
        return false
      node = node.children[part]
    return node.desc.isSome

  proc buildNode(view: SettingsView, node: TrieNode, path: string, scope: SettingScope, count: var int): ItemTree[SettingItem] =
    var builder = TreeBuilder[SettingItem]()
    for child in node.children.values:
      let key = if path.len > 0: path & "." & child.name else: child.name
      var subtreeRenderer = view.renderers.findSettingSubtreeRenderer(key)
      # A wildcard subtree (`prefix.*`) must not take over registered settings, which have their own value.
      if child.desc.isSome and key notin view.exactSubtrees:
        subtreeRenderer = FallbackSettingRenderer
      if child.desc.isSome or subtreeRenderer != FallbackSettingRenderer:
        # A renderer which takes over a subtree edits the whole value, the settings below it aren't listed.
        let desc = if child.desc.isSome: child.desc.get
          else: SettingDescription(key: key, group: path, name: child.name, kind: SettingKind.Json,
            typeName: "any", default: "null")
        var layerItems: seq[SettingItem]
        let index = builder.add view.buildSettingItem(desc, scope, layerItems,
          if subtreeRenderer != FallbackSettingRenderer: subtreeRenderer else: -1,
          deletable = subtreeRenderer != FallbackSettingRenderer)
        if layerItems.len > 0:
          builder.addChild(index, newTree(layerItems))
        inc count
      if child.children.len > 0 and subtreeRenderer == FallbackSettingRenderer:
        var below = 0
        let sub = view.buildNode(child, key, scope, below)
        var groupData = SettingData(count: below)
        let groupRenderer = view.renderers.findSettingGroupRenderer(key)
        if groupRenderer != FallbackSettingRenderer:
          # The group row shows a renderer for the object it represents, e.g. to add entries.
          var ignored: seq[SettingItem]
          groupData = view.buildSettingItem(SettingDescription(key: key, group: path, name: child.name,
            kind: SettingKind.Json, typeName: "any", default: "null"), scope, ignored, groupRenderer).data.get
          groupData.count = below
        let index = builder.add SettingItem(kind: Group, name: child.name, data: Arc.new(groupData))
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
    view.editState.inputNodes.setLen(0)
    view.exactSubtrees.clear()
    view.computeScopes()

    let root = TrieNode()
    for desc in view.collectDescriptions():
      root.insertDescription(desc)
    for key in view.renderers.settingSubtreeKeys():
      view.exactSubtrees.incl key
      if not root.hasDescription(key):
        root.insertDescription(SettingDescription(key: key, group: key.rsplit('.', 1)[0], name: key.rsplit('.', 1)[^1],
          kind: SettingKind.Json, typeName: "any", default: "null"))
    var count = 0
    let scope = view.currentScope()
    view.tree.setTree(view.buildNode(root, "", scope, count), autoExpand = not view.hasBuilt)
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

  proc setKeyMode(view: SettingsView, key: string, extend: bool) {.async: (raises: []).} =
    ## Switches the setting in the selected scope between extending and overriding the lower layers.
    let filename = view.currentScope().filename
    if not filename.isFileStore:
      showError("The extend mode can only be changed in config files")
      return
    if filename.hasUnsavedChanges():
      showError(&"'{filename}' has unsaved changes, save or close it first")
      return
    let store = view.config.stores.getOrDefault(filename)
    let r = await setKeyModeInFile(view.vfs, filename, store, key, if extend: KeyMode.Extend else: KeyMode.Override)
    if r.isErr:
      showError(&"Failed to change '{key}': {r.error}")
    view.requestRebuild()

  proc openAtKey(view: SettingsView, filename: string, key: string) {.async: (raises: []).} =
    ## Opens the config file and moves the cursor to the key of the setting.
    var position = point(0, 0)
    try:
      let text = await view.vfs.read(filename)
      let located = locateSetting(text, key.split('.'))
      if located.isOk and located.get.isSome:
        let at = located.get.get.keySpan.a
        var line = 0
        var lineStart = 0
        for i in 0 ..< min(at, text.len):
          if text[i] == '\n':
            inc line
            lineStart = i + 1
        position = point(line, at - lineStart)
    except CatchableError as e:
      log lvlWarn, &"Failed to find '{key}' in '{filename}': {e.msg}"
    let editor = getServiceChecked(LayoutService).openFile(filename)
    if editor.isSome:
      let te = editor.get.getTextEditorComponent()
      if te.isSome:
        te.get.targetSelection = position.toRange
        te.get.centerCursor(position)

  proc currentText(view: SettingsView, item: SettingItem): string =
    if item.data.get.key in view.optimistic:
      return view.optimistic[item.data.get.key].displayText
    return item.data.get.displayValue

  proc renderSettingValue(b: var UiBuilder, view: SettingsView, item: SettingItem) {.gcsafe, raises: [].} =
    prof("renderSettingValue")
    let renderer = view.renderers.getSettingRenderer(item.data.get.rendererId)
    renderer(b, SettingRenderContext(
      key: item.data.get.key,
      name: item.name,
      desc: cast[ptr SettingDescription](unsafeAddr item.data.get.desc),
      text: view.currentText(item),
      ownText: item.data.get.ownText,
      isSet: item.data.get.inScope,
      actions: view.actions,
      state: view.editState,
    ))

  proc renderRowLabelLine(b: var UiBuilder, name: string, row: TreeViewRow, suffix: string, style: UiTextStyleIndex, suffixClickable: bool): bool {.gcsafe, raises: [].}

  proc renderRowLabel(b: var UiBuilder, name: string, row: TreeViewRow, suffix = "", style = UiStyleIndexDefaultText, docs = "", suffixClickable = false): bool {.discardable.} =
    ## `suffix` is shown after the name in muted text (returns true if it was clicked and `suffixClickable`), `docs` below it in wrapping muted text.
    b.layoutVertical:
      discard b.fillX().fitY()
      if b.wasClicked():
        discard b.requestTreeTableToggle(row.cursor)
      result = b.renderRowLabelLine(name, row, suffix, style, suffixClickable)
      if docs.len > 0:
        b.node:
          discard b.width(max(120.0'f32, NameColumnWidth - 30 - 17 * row.depth.float32)).fitY().wrapText().textStyleIndex(int(UiStyleIndexMutedText))
          discard b.text(docs)

  proc renderRowLabelLine(b: var UiBuilder, name: string, row: TreeViewRow, suffix: string, style: UiTextStyleIndex, suffixClickable: bool): bool =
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
          if suffixClickable and b.wasClicked():
            result = true

  proc renderSettingRow(b: var UiBuilder, view: SettingsView, item: SettingItem, row: TreeViewRow) {.gcsafe, raises: [].} =
    ## Every top level node is a cell of the table: name | source | value | reset.
    try:
      prof("renderSettingRow")
      discard b.pushId(item.itemKey & ":" & item.data.get.key)
      if b.wasClicked():
        discard b.requestTreeTableToggle(row.cursor)
      case item.kind
      of Group:
        prof("group")
        b.renderRowLabel(item.name, row, $item.data.get.count)
        if item.data.get.rendererId != FallbackSettingRenderer:
          b.layoutHorizontal("group-value"):
            discard b.fillX().fitY().backendGap(4)
            if b.wasClicked():
              discard b.requestTreeTableToggle(row.cursor)
            b.renderSettingValue(view, item)
      of Setting:
        prof("setting")
        let source = item.data.get.source
        var scopeIdx = -1
        for i, s in view.scopes:
          if s.label == source:
            scopeIdx = i
        if b.renderRowLabel(item.name, row, source, docs = item.data.get.desc.docs,
            suffixClickable = scopeIdx >= 0 and scopeIdx != view.scopeIndex):
          view.scopeIndex = scopeIdx
          view.requestRebuild()
        b.layoutHorizontal("value-and-reset"):
          discard b.fillX().fitY().backendGap(4)
          if b.wasClicked():
            discard b.requestTreeTableToggle(row.cursor)
          b.renderSettingValue(view, item)
          if item.data.get.ownCollection and view.currentScope().filename.isFileStore:
            let extends = item.data.get.ownExtend
            if b.smallIconButton(if extends: "Extends the lower layers, click to override" else: "Overrides the lower layers, click to extend",
                if extends: ExtendIcon else: OverrideIcon, if extends: "+" else: "=", active = extends):
              asyncSpawn view.setKeyMode(item.data.get.key, not extends)
          if item.data.get.sourceFile.isFileStore:
            if b.smallIconButton("Open " & item.data.get.sourceFile, OpenIcon, ">"):
              asyncSpawn view.openAtKey(item.data.get.sourceFile, item.data.get.key)
          if item.data.get.inScope:
            if item.data.get.deletable:
              if b.smallIconButton("Delete from " & view.currentScope().label, DeleteIcon, "x"):
                asyncSpawn view.resetSetting(item.data.get.key, view.currentScope().filename)
            elif b.smallIconButton("Reset to the value of the lower layers", ResetIcon, "↺"):
              asyncSpawn view.resetSetting(item.data.get.key, view.currentScope().filename)
      of LayerValue:
        prof("layer-value")
        let note = if item.data.get.layerNote.len > 0: " (" & item.data.get.layerNote & ")" else: ""
        b.node:
          discard b.fillX().fitY().maskChildren().textStyleIndex(int(UiStyleIndexMutedText))
          discard b.text(item.name & note & "  " & item.data.get.layerText)
          if b.wasClicked() and item.data.get.filename.len > 0:
            for i, s in view.scopes:
              if s.filename == item.data.get.filename and i != view.scopeIndex:
                view.scopeIndex = i
                view.requestRebuild()
                break
        b.layoutHorizontal("layer-buttons"):
          discard b.fillX().fitY().backendGap(4)
          if b.wasClicked():
            discard b.requestTreeTableToggle(row.cursor)
          if item.data.get.filename.isFileStore:
            if b.smallIconButton("Open " & item.data.get.filename, OpenIcon, ">"):
              asyncSpawn view.openAtKey(item.data.get.filename, item.data.get.key)
          if item.data.get.filename.len > 0 and item.data.get.filename != AppConfigFile:
            if b.smallIconButton("Remove from " & item.name, ResetIcon, "↺"):
              asyncSpawn view.resetSetting(item.data.get.key, item.data.get.filename)
      discard b.popId()
    except CatchableError as e:
      log lvlError, "Failed to render settings row: ", e.msg

  proc settingColumns(terminal: bool): seq[TableColumn] =
    ## Fixed widths, so scrolling and editing never changes the layout. Name and scope | value and reset.
    if terminal:
      @[tableColumnFixed(48), tableColumnFill()]
    else:
      @[tableColumnFixed(NameColumnWidth), tableColumnFill()]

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
      FuzzyField[SettingItem](id: FieldExtra, text: proc(item: SettingItem): string = item.data.get.extraText, weight: 0.5),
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
            let scope = self.currentScope()
            if scope.filename.isFileStore:
              if nui.button(scope.filename):
                discard getServiceChecked(LayoutService).openFile(scope.filename)
            else:
              nui.node:
                discard nui.fillX().fitY().textStyleIndex(int(UiStyleIndexSmallText))
                discard nui.text("Not saved to a file")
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
    let view = SettingsView(config: config, vfs: vfs, rebuildRequested: true,
      renderers: getServiceChecked(SettingRenderers), editState: SettingEditState())
    result = view
    view.actions = SettingActions()
    view.actions.commit = proc(key: string, value: JsonNodeEx) {.gcsafe, raises: [].} =
      asyncSpawn view.commitSetting(key, value)
    view.actions.reset = proc(key: string) {.gcsafe, raises: [].} =
      asyncSpawn view.resetSetting(key, view.currentScope().filename)
    view.actions.fail = proc(key: string, message: string) {.gcsafe, raises: [].} =
      showError("'" & key & "': " & message)
    view.tree = view.newSettingsTree()
    view.renderNuiImpl = proc(view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderSettingsNui(view.SettingsView, nui)
    view.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      let settings = self.SettingsView
      let focused = getServiceChecked(PlatformService).platform.nui.focusedNode
      # While a text field has focus it receives all regular input instead of the keybindings.
      if focused != noneNodeId() and focused in settings.editState.inputNodes:
        if settings.inputHandler == nil:
          let store = ConfigStore.new("settings-editor-input", "", settings = %%*{
            "input.settings-editor.input.consume-all-input": true})
          let config = EventHandlerConfig(context: "settings-editor.input", settings: store)
          assignEventHandler(settings.inputHandler, config):
            discard
        return @[settings.inputHandler]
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
