#use command_component layout input_handler command_service status_line language_server_lsp language_server_component language_server_list language_component
import std/[options, json, tables]
import service
import view

const currentSourcePath2 = currentSourcePath()
include module_base

# Implementation
when implModule:
  import std/[strutils, strformat, math, sets, sequtils]
  from std/times import epochTime
  import misc/[custom_logger, util, id, myjsonutils, item_tree, item_tree_filter, custom_async]
  import nuigi
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import nuigi/layout/flex
  import custom_widgets
  import tree_view
  import document, document_editor, layout/layout, command_service, language_server
  import language_server_lsp/language_server_lsp, language_server_component, language_server_list, language_component
  import config_provider, platform, view_panel, status_line
  import misc/delayed_task
  import input_handler/input_handler
  import theme

  logCategory "language-server-view"

  const
    RefreshIntervalMs = 500
    StatusRefreshSeconds = 0.5
    StatusIcon = smallIconSvg("M4 4 H20 V10 H4 Z M4 14 H20 V20 H4 Z M8 7 H8.01 M8 17 H8.01")
    ActionIconSize = 12.0'f32
    ActionButtonWidth = 18.0'f32
    RestartIcon = smallIconSvg("M3 12 A9 9 0 0 1 12 3 A9.75 9.75 0 0 1 18.74 5.74 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 12 21 A9.75 9.75 0 0 1 5.26 18.26 L3 16 M8 16 H3 V21")
    LogsIcon = smallIconSvg("M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 13 H16 M9 17 H16")
    VerboseIcon = smallIconSvg("M4 6 H20 M4 12 H20 M4 18 H14")

  type
    LsItemKind = enum
      lkGroup, lkServer, lkNotice, lkOption

    LsOption = enum
      loStderr, loMessages, loDebugLog, loTrace

    LsItem = object
      kind: LsItemKind
      key: string
      label: string
      name: string
      status: LspServerStatus
      detail: string
      logPath: string
      count: int
      option: LsOption
      enabled: bool
      choice: string

    LanguageServerView* = ref object of View
      platform*: Platform
      tree: TreeView[LsItem]
      refreshTask: DelayedTask
      signature: string
      lastDocument: Document
      verbose: bool
      autoExpanded: HashSet[string]
      expandRequested: bool

  const TraceChoices = @["off", "messages", "verbose"]

  var languageServerViewInstance: LanguageServerView

  proc requestRender(self: LanguageServerView) =
    self.markDirty()
    let platformService = getServiceChecked(PlatformService)
    platformService.platform.requestedRender = true

  proc lsItemKey(item: LsItem): string = item.key

  proc statusText(status: LspServerStatus): string =
    case status
    of lssNotStarted: "Not started"
    of lssStarting: "Starting"
    of lssRunning: "Running"
    of lssFailed: "Failed"
    of lssDisabled: "Disabled"

  proc statusStyle(status: LspServerStatus): int =
    case status
    of lssRunning: int(UiStyleIndexTerminalAnsiGreenText)
    of lssStarting: int(UiStyleIndexTerminalAnsiYellowText)
    of lssFailed: int(UiStyleIndexTerminalAnsiRedText)
    of lssNotStarted, lssDisabled: int(UiStyleIndexMutedText)

  proc serverDetail(info: LspServerInfo): string =
    result = info.languages.join(", ")
    if info.logOptions.len > 0:
      result.add " [" & info.logOptions.join(", ") & "]"

  proc updateLastDocument(self: LanguageServerView) =
    ## Tracks the most recently active document which supports language servers.
    let layout = getServiceChecked(LayoutService)
    let editor = layout.getActiveEditor(includeCommandLine = false, includePopups = false).getOr:
      return
    let doc = editor.getEditorDocument()
    if doc != nil and doc.getLanguageServerComponent().isSome:
      self.lastDocument = doc

  proc addServer(builder: var TreeBuilder[LsItem], prefix: string, info: LspServerInfo) =
    ## Adds a server row with its logging options as children.
    let key = prefix & info.name
    let index = builder.add LsItem(kind: lkServer, key: key, label: info.name, name: info.name,
      status: info.status, detail: info.serverDetail, logPath: info.logPath)
    var options = TreeBuilder[LsItem]()
    options.add LsItem(kind: lkOption, key: key & "/stderr", label: "Log stderr", name: info.name,
      option: loStderr, enabled: info.logStderr)
    options.add LsItem(kind: lkOption, key: key & "/messages", label: "Log messages", name: info.name,
      option: loMessages, enabled: info.logMessages)
    options.add LsItem(kind: lkOption, key: key & "/debug", label: "Debug log (raw requests)", name: info.name,
      option: loDebugLog, enabled: info.debugLog)
    options.add LsItem(kind: lkOption, key: key & "/trace", label: "Trace", name: info.name,
      option: loTrace, choice: info.trace)
    builder.addChild(index, options.build())

  proc buildTree(self: LanguageServerView, infos: seq[LspServerInfo]): ItemTree[LsItem] =
    var infoByName = initTable[string, LspServerInfo]()
    for info in infos:
      infoByName[info.name] = info

    var root = TreeBuilder[LsItem]()

    var active = TreeBuilder[LsItem]()
    var activeCount = 0
    var activeLabel = "Active"
    if self.lastDocument != nil:
      activeLabel = "Active for " & self.lastDocument.filename.splitFile.name & self.lastDocument.filename.splitFile.ext
      let lsComp = self.lastDocument.getLanguageServerComponent()
      if lsComp.isSome and lsComp.get.languageServer of LanguageServerList:
        for ls in LanguageServerList(lsComp.get.languageServer).languageServers:
          inc activeCount
          if infoByName.contains(ls.name):
            active.addServer("active/", infoByName[ls.name])
          else:
            active.add LsItem(kind: lkServer, key: "active/" & ls.name, label: ls.name, name: ls.name,
              status: lssRunning, detail: "built-in")
      if activeCount == 0:
        active.add LsItem(kind: lkNotice, key: "active/none", label: "No language servers for this file")
    else:
      active.add LsItem(kind: lkNotice, key: "active/none", label: "No text file active")
    let activeIndex = root.add LsItem(kind: lkGroup, key: "active", label: activeLabel, count: activeCount)
    root.addChild(activeIndex, active.build())

    var configured = TreeBuilder[LsItem]()
    for info in infos:
      configured.addServer("configured/", info)
    if infos.len == 0:
      configured.add LsItem(kind: lkNotice, key: "configured/none", label: "No language servers configured")
    let configuredIndex = root.add LsItem(kind: lkGroup, key: "configured", label: "Configured", count: infos.len)
    root.addChild(configuredIndex, configured.build())

    root.build()

  proc refresh(self: LanguageServerView) =
    self.updateLastDocument()
    let infos = lspGetServerInfos()
    let verbose = lspIsVerboseLogging()

    var signature = $verbose & "|" & (if self.lastDocument != nil: self.lastDocument.filename else: "")
    for info in infos:
      signature.add &"|{info.name}:{info.status}:{info.errors.len}:{info.logStderr}{info.logMessages}{info.debugLog}{info.trace}"
    if self.lastDocument != nil:
      let lsComp = self.lastDocument.getLanguageServerComponent()
      if lsComp.isSome and lsComp.get.languageServer of LanguageServerList:
        for ls in LanguageServerList(lsComp.get.languageServer).languageServers:
          signature.add "|a:" & ls.name

    if signature == self.signature:
      return
    self.signature = signature
    self.verbose = verbose
    self.tree.setTree(self.buildTree(infos), autoExpand = false)
    self.requestRender()

  proc restartLanguageServer(self: LanguageServerView, name: string) =
    lspRestartServer(name)
    self.refresh()

  proc openLanguageServerLogs(self: LanguageServerView, path: string) =
    if path.len > 0:
      discard getServiceChecked(LayoutService).openFile(path)

  proc toggleVerboseLogging(self: LanguageServerView) =
    lspSetVerboseLogging(not lspIsVerboseLogging())
    self.refresh()
    self.requestRender()

  proc rowMetrics(b: var UiBuilder): float32 =
    if b.backendType == UiBackendType.Terminal:
      return 1.0'f32
    let textStyle = b.themeTextStyle(UiStyleIndexDefaultText)[]
    let metrics = b.getTextArrangement("M", textStyle.fontId, textStyle.fontSize, -1.0'f32, {})
    max(14.0'f32, ceil(metrics.ascent - metrics.descent))

  proc renderRow(view: LanguageServerView, b: var UiBuilder, item: LsItem, row: TreeViewRow) =
    let hovered = b.wasHovered(includeChildren = true)
    let clicked = b.wasClicked(includeChildren = true)
    var actionClicked = false
    b.node("language-server-view-row"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      let rowHeight = b.rowMetrics()
      case item.kind
      of lkGroup:
        if item.key notin view.autoExpanded and not view.expandRequested:
          # The tree table keeps a single pending expansion, so request one group per frame.
          view.expandRequested = true
          view.autoExpanded.incl item.key
          discard b.requestTreeTableExpand(row.cursor)
          view.requestRender()
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.label)
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($item.count)
      of lkOption:
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.label)
        if item.option == loTrace:
          var selected = TraceChoices.find(item.choice)
          if b.dropdown(TraceChoices, selected, "Trace") and selected in 0 ..< TraceChoices.len:
            actionClicked = true
            lspSetServerTrace(item.name, TraceChoices[selected])
            view.refresh()
        else:
          var checked = item.enabled
          if b.checkbox("", checked):
            actionClicked = true
            let setting = case item.option
              of loStderr: "log-stderr"
              of loMessages: "log-messages"
              else: "debug-log"
            lspSetServerLogOption(item.name, setting, checked)
            view.refresh()
      of lkNotice:
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexSmallText))
            .textColor(b.themeTextStyle(UiStyleIndexMutedText)[].textColor).text(item.label)
      of lkServer:
        b.node:
          discard b.fit().flex(0, 1).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.label)
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText))
            .textColor(b.themeTextStyle(statusStyle(item.status))[].textColor).text(statusText(item.status))
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexSmallText))
          if item.detail.len > 0:
            discard b.textColor(b.themeTextStyle(UiStyleIndexMutedText)[].textColor).text(item.detail)
        if hovered:
          b.layoutHorizontal("language-server-view-actions"):
            discard b.fit().flex(0, 0).backendGap(1)
            if b.smallIconButton("Restart", RestartIcon, "⟳", ActionIconSize, ActionButtonWidth, rowHeight):
              actionClicked = true
              view.restartLanguageServer(item.name)
            if item.logPath.len > 0 and b.smallIconButton("Open logs", LogsIcon, "≡", ActionIconSize, ActionButtonWidth, rowHeight):
              actionClicked = true
              view.openLanguageServerLogs(item.logPath)
    if clicked and not actionClicked and item.kind in {lkGroup, lkServer} and row.hasChildren:
      discard b.requestTreeTableToggle(row.cursor)

  proc renderLanguageServerViewNui(self: LanguageServerView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      let dirty = self.dirty
      self.resetDirty()
      self.expandRequested = false

      nui.viewPanel("language-server-view", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4, cacheSubtree: true, cacheDirty: dirty)
            .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText)).text("Language Servers")
      do:
        if nui.smallIconButton("Verbose logging", VerboseIcon, "V", 12.0'f32, active = self.verbose):
          self.toggleVerboseLogging()
      do:
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)
        nui.layoutVertical("language-server-view-body"):
          discard nui.fillX().fillY().backendGap(4)
          nui.build(self.tree)

  type
    DocServer = object
      name: string
      status: LspServerStatus
      detail: string
      logPath: string

    StatusLevel = enum
      slNone, slOk, slStarting, slProblem

    LanguageServerStatusLine = ref object
      popupOpen: bool
      document: Document
      servers: seq[DocServer]
      updatedAt: float

  proc docServers(doc: Document, infos: seq[LspServerInfo]): seq[DocServer] =
    ## Servers attached to `doc`, plus configured servers for its language which are not attached (failed, not started).
    if doc == nil:
      return
    var seen = initHashSet[string]()
    let lsComp = doc.getLanguageServerComponent()
    if lsComp.isSome and lsComp.get.languageServer of LanguageServerList:
      for ls in LanguageServerList(lsComp.get.languageServer).languageServers:
        seen.incl ls.name
        var server = DocServer(name: ls.name, status: lssRunning, detail: "built-in")
        for info in infos:
          if info.name == ls.name:
            server.status = info.status
            server.detail = info.serverDetail
            server.logPath = info.logPath
        result.add server
    let language = doc.getLanguageComponent().getOr:
      return
    for info in infos:
      if info.name in seen or info.status == lssDisabled:
        continue
      if language.languageId in info.languages or "*" in info.languages:
        result.add DocServer(name: info.name, status: info.status, detail: info.serverDetail,
          logPath: info.logPath)

  proc statusLevel(servers: seq[DocServer]): StatusLevel =
    if servers.len == 0:
      return slNone
    result = slOk
    for server in servers:
      case server.status
      of lssFailed: return slProblem
      of lssStarting, lssNotStarted: result = slStarting
      else: discard

  proc levelStyle(level: StatusLevel): int =
    case level
    of slNone: int(UiStyleIndexMutedText)
    of slOk: int(UiStyleIndexTerminalAnsiGreenText)
    of slStarting: int(UiStyleIndexTerminalAnsiYellowText)
    of slProblem: int(UiStyleIndexTerminalAnsiRedText)

  proc refresh(self: LanguageServerStatusLine) =
    ## Follows the most recently active document which supports language servers.
    let editor = getServiceChecked(LayoutService).getActiveEditor(includeCommandLine = false,
      includePopups = false)
    var changed = false
    if editor.isSome:
      let doc = editor.get.getEditorDocument()
      if doc != nil and doc.getLanguageServerComponent().isSome and doc != self.document:
        self.document = doc
        changed = true
    if not changed and epochTime() - self.updatedAt < StatusRefreshSeconds:
      return
    self.updatedAt = epochTime()
    self.servers = docServers(self.document, lspGetServerInfos())

  proc renderLanguageServerStatusLine(state: LanguageServerStatusLine, nui: var UiBuilder) =
    state.refresh()
    let terminal = nui.backendType == UiBackendType.Terminal
    let popupWidth = if terminal: 40.0'f32 else: 280.0'f32
    let level = statusLevel(state.servers)
    let styleIndex = levelStyle(level)
    var anchorId: UiNodeId
    var anchorHovered = false
    nui.node:
      nui.debugName("language-servers-anchor")
      discard nui.fit()
      anchorId = nui.currentNode.id
      anchorHovered = nui.wasHovered(includeChildren = true)
      let width = if terminal: 2.0'f32 else: 22.0'f32
      let height = if terminal: 1.0'f32 else: 18.0'f32
      let iconSize = 14.0'f32
      nui.node:
        nui.debugName("language-servers-button")
        discard nui.size(width, height).flex(0, 0).semanticLabel("Language servers")
          .noChildHover().cornerRadius(3)
        if nui.wasHovered() or state.popupOpen:
          discard nui.fillBackground().backgroundColor(nui.themeStyle(UiStyleIndexButtonHover)[].fillColor)
        nui.node:
          discard nui.textStyleIndex(styleIndex)
          if terminal:
            discard nui.fit().text("LS")
            discard nui.position(0.0'f32, 0.0'f32)
          elif nui.svg(StatusIcon, iconSize, iconSize, nui.themeTextStyle(styleIndex)[].textColor,
              pixelSnap = true):
            discard nui.position(floor((width - iconSize) * 0.5'f32), floor((height - iconSize) * 0.5'f32))
          else:
            discard nui.fit().text("LS")
        if nui.wasClicked():
          state.popupOpen = not state.popupOpen

    if state.popupOpen:
      let anchorPos = nui.absoluteNodePosPrev(anchorId)
      var popupHovered = false
      nui.withParent(nui.overlays):
        nui.layoutVertical("language-servers-popup"):
          popupHovered = nui.wasHovered(includeChildren = true)
          discard nui.width(popupWidth).fitY().fillBackground().styleIndex(UiStyleIndexTooltip)
            .backendBorderWidth(1, 0).backendPaddingX(12, 1).backendPaddingY(10, 0)
            .backendGap(if terminal: 0.0'f32 else: 6.0'f32)
          nui.node:
            nui.debugName("language-servers-title")
            discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText)).text(
              if state.document != nil: "Language servers for " & state.document.filename.extractFilename
              else: "Language servers")
          if state.servers.len == 0:
            nui.node:
              nui.debugName("language-servers-none")
              discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text("No language servers")
          for server in state.servers:
            nui.node:
              nui.debugName("language-servers-entry")
              discard nui.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
                .backendGap(6)
              let hovered = nui.wasHovered(includeChildren = true)
              let rowHeight = nui.rowMetrics()
              nui.node:
                discard nui.fit().flex(0, 1).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(server.name)
              nui.node:
                discard nui.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText))
                  .textColor(nui.themeTextStyle(statusStyle(server.status))[].textColor)
                  .text(statusText(server.status))
              nui.node:
                discard nui.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexSmallText))
                if server.detail.len > 0:
                  discard nui.textColor(nui.themeTextStyle(UiStyleIndexMutedText)[].textColor).text(server.detail)
              if hovered:
                nui.layoutHorizontal:
                  nui.debugName("language-servers-actions")
                  discard nui.fit().flex(0, 0).backendGap(1)
                  if nui.smallIconButton("Restart", RestartIcon, "⟳", ActionIconSize, ActionButtonWidth, rowHeight):
                    lspRestartServer(server.name)
                  if server.logPath.len > 0 and
                      nui.smallIconButton("Open logs", LogsIcon, "≡", ActionIconSize, ActionButtonWidth, rowHeight):
                    discard getServiceChecked(LayoutService).openFile(server.logPath)
                    state.popupOpen = false
          discard nui.offsets(anchorPos.x + 11.0'f32, anchorPos.y - 4.0'f32, 0, 0)
            .pivot(0.5, 1)
          discard nui.finishAnchors()

      if nui.frameCtx.input.mousePressed != {} and not anchorHovered and not popupHovered:
        state.popupOpen = false

  proc kind(self: LanguageServerView): string = "language-server-view"
  proc desc(self: LanguageServerView): string = "Language Servers"
  proc display(self: LanguageServerView): string = "Language Servers"
  proc copy(self: LanguageServerView): View = self
  proc saveLayout(self: LanguageServerView): JsonNode =
    result = newJObject()
    result["kind"] = "language-server-view".toJson

  proc saveState(self: LanguageServerView): JsonNode =
    result = newJObject()
    result["kind"] = "language-server-view".toJson

  proc newLanguageServerView(): LanguageServerView =
    let view = LanguageServerView()
    view.tree = newTreeView[LsItem]("language-server-view-tree",
      proc(b: var UiBuilder, item: LsItem, row: TreeViewRow) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          try:
            view.renderRow(b, item, row)
          except:
            discard,
      lsItemKey)
    view.tree.showSearch = false
    view.tree.options.showIndentationLines = true
    view.tree.options.highlightHoveredRow = true
    view.tree.expandAllOnTree = false
    view.tree.setFilterOptions(FilterOptions(scope: AllNodes, display: MatchesOnly, sort: NoSort))
    view.tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()
    view.refreshTask = newDelayedTask(RefreshIntervalMs, true, false,
      proc() {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          if getServiceChecked(LayoutService).isViewVisible(view):
            view.refresh()
    )
    view.renderNuiImpl = proc(v: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderLanguageServerViewNui(v.LanguageServerView, nui)

    view.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      @[]

    view.getActiveEditorImpl = proc(self: View): Option[DocumentEditor] =
      DocumentEditor.none

    view.kindImpl = proc(self: View): string = kind(self.LanguageServerView)
    view.descImpl = proc(self: View): string = desc(self.LanguageServerView)
    view.displayImpl = proc(self: View): string = display(self.LanguageServerView)
    view.copyImpl = proc(self: View): View = copy(self.LanguageServerView)
    view.saveLayoutImpl = proc(self: View, discardedViews: HashSet[Id]): JsonNode = saveLayout(self.LanguageServerView)
    view.saveStateImpl = proc(self: View): JsonNode = saveState(self.LanguageServerView)
    view

  proc getLanguageServerView(): LanguageServerView =
    {.gcsafe.}:
      if languageServerViewInstance.isNil:
        raise newException(ValueError, "Language server view not initialized")
      languageServerViewInstance

  proc languageServerViewToggle(view: LanguageServerView) =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      # Remember the file which was active before the view takes focus.
      view.updateLastDocument()
      view.signature = ""
      view.refresh()
      layout.addView(view, slot = "#small-left", focus = true)
      view.requestRender()

  proc languageServerViewToggleVerbose(view: LanguageServerView) =
    view.toggleVerboseLogging()

  include generated/language_server_view_commands

  proc init_module_language_server_view*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize init_module_language_server_view: no services found"
      return

    let layout = services.getServiceChecked(LayoutService)
    languageServerViewInstance = newLanguageServerView()
    languageServerViewInstance.platform = services.getServiceChecked(PlatformService).platform
    languageServerViewInstance.refreshTask.schedule()

    let view = languageServerViewInstance
    layout.addViewFactory "language-server-view", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(getServiceChecked(CommandService))

    if services.getService(StatusLineService).getSome(statusLine):
      let state = LanguageServerStatusLine()
      statusLine.addRendererNui "language-servers", proc(nui: var UiBuilder) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          try:
            renderLanguageServerStatusLine(state, nui)
          except Exception as e:
            log lvlError, &"Failed to render language server status: {e.msg}"
