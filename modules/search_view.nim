#use command_component layout text_editor_component toast workspace input_handler
import std/[options, json, tables]
import service
import view

const currentSourcePath2 = currentSourcePath()
include module_base

# Implementation
when implModule:
  import std/[strutils, strformat, math, sets]
  import misc/[custom_logger, util, id, myjsonutils, jsonex, custom_async, delayed_task, rope_utils, item_tree,
    item_tree_filter, search_replace, generational_seq]
  import nimsumtree/rope
  import nuigi
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import nuigi/layout/flex
  import custom_widgets
  import file_icons
  import tree_view
  import vfs, workspace, document, document_editor, text_editor_component, layout/layout, command_service
  import config_provider, core_settings, toast, platform, view_panel
  import input_handler/input_handler
  import theme

  logCategory "search-view"

  const
    SearchDebounceMs = 300
    SearchReplaceIcon = smallIconSvg("M3 7 H14 M3 12 H10 M3 17 H14 M17 9 L21 12 L17 15 M21 12 H14")
    SearchFilterIcon = smallIconSvg("M3 5 H21 L14 13 V19 L10 21 V13 Z")

  type
    SearchView* = ref object of View
      platform*: Platform
      query: string
      replacement: string
      includeText: string
      excludeText: string
      ignoreFiles: bool ## Respects .gitignore, .ignore and .rgignore, the include and exclude globs apply on top of them.
      showReplace: bool
      showFilters: bool
      caseSensitive: bool
      wholeWord: bool
      useRegex: bool
      status: string
      statusError: bool
      generation: int ## Incremented by every search, results of older searches are dropped.
      searchTask: DelayedTask
      replacing: bool
      tree: TreeView[SearchItem]
      inputNodes: seq[UiNodeId]
      focusQuery: bool
      inputHandler: EventHandler

  var searchViewInstance: SearchView

  proc requestRender(self: SearchView) =
    self.markDirty()
    let platformService = getServiceChecked(PlatformService)
    platformService.platform.requestedRender = true

  proc setStatus(self: SearchView, msg: string, error = false) =
    self.status = msg
    self.statusError = error
    self.requestRender()

  proc searchRoots(): seq[SearchRoot] =
    ## Workspace folders, the first one is the main workspace folder.
    let ws = getServiceChecked(Workspace)
    result.add (path: ws.path.normalizePathUnix, label: if ws.name.len > 0: ws.name else: ws.path.extractFilename)
    for path in ws.additionalPaths:
      let normalized = path.normalizePathUnix
      var known = false
      for root in result:
        known = known or root.path == normalized
      if not known:
        result.add (path: normalized, label: normalized.extractFilename)

  proc searchRequest(self: SearchView): SearchRequest =
    # The filters and the ignore toggle only apply while their row is shown.
    SearchRequest(query: self.query, caseSensitive: self.caseSensitive, wholeWord: self.wholeWord,
      useRegex: self.useRegex, roots: searchRoots(),
      includeGlobs: if self.showFilters: parseGlobList(self.includeText) else: @[],
      excludeGlobs: if self.showFilters: parseGlobList(self.excludeText) else: @[],
      noIgnoreFiles: self.showFilters and not self.ignoreFiles,
      maxMatches: getServiceChecked(ConfigService).runtime.getEditorMaxSearchResults())

  proc resultsStatus(outcome: SearchOutcome): string =
    if outcome.matchCount == 0:
      return "No results"
    let results = if outcome.matchCount == 1: "1 result" else: $outcome.matchCount & " results"
    let files = if outcome.fileCount == 1: "file" else: "files"
    result = results & " in " & $outcome.fileCount & " " & files
    if outcome.limited:
      result.add " (limited)"

  proc searchItemKey(item: SearchItem): string = item.key

  proc dirtyDocumentPaths(): seq[string] =
    ## Files with unsaved changes, which replacing must not overwrite.
    for document in getServiceChecked(DocumentEditorService).documents:
      if document.isBackedByFile and not document.requiresLoad and document.lastSavedRevision != document.revision:
        result.add document.localizedPath.normalizePathUnix

  proc runSearch(self: SearchView) {.async: (raises: []).} =
    ## The search, the parsing and the building of the result tree run on a background thread.
    inc self.generation
    let generation = self.generation
    if self.query.len == 0:
      self.tree.setTree(newTree[SearchItem](@[]))
      self.setStatus("")
      return

    self.setStatus("Searching...")
    var outcome: SearchOutcome
    try:
      outcome = await spawnAsync(searchFiles, self.searchRequest())
    except CancelledError:
      return
    if generation != self.generation:
      return

    if outcome.error.len > 0:
      self.tree.setTree(newTree[SearchItem](@[]))
      self.setStatus(outcome.error, error = true)
      return
    # Moved to the UI thread as is, the tree view only shows it.
    self.tree.setTree(outcome.tree)
    self.setStatus(resultsStatus(outcome))

  proc scheduleSearch(self: SearchView) =
    if self.searchTask != nil:
      self.searchTask.reschedule()

  proc runReplace(self: SearchView, paths: seq[string], line: int) {.async: (raises: []).} =
    ## Replaces the matches in `paths` (all workspace folders if empty), or only in `line` of them.
    ## Files are rewritten on a background thread, only reloading the open documents happens here.
    var request = ReplaceRequest(search: self.searchRequest(), replacement: self.replacement,
      skipFiles: dirtyDocumentPaths())
    request.search.paths = paths
    request.search.line = line
    request.search.maxMatches = 0

    var outcome: ReplaceOutcome
    try:
      outcome = await spawnAsync(replaceInFiles, request)
    except CancelledError:
      self.replacing = false
      return
    self.replacing = false
    if outcome.error.len > 0:
      self.setStatus(outcome.error, error = true)
      return

    let docs = getServiceChecked(DocumentEditorService)
    for path in outcome.changedFiles:
      let document = docs.getDocumentByPath(path)
      if document.isSome and not document.get.requiresLoad and document.get.lastSavedRevision == document.get.revision:
        document.get.load()
    getServiceChecked(ToastService).showToast("Search",
      &"Replaced {outcome.replacedLines} lines in {outcome.changedFiles.len} files", "info")
    await self.runSearch()

  proc replaceAction(self: SearchView, paths: seq[string], line: int) =
    if self.replacing or self.query.len == 0:
      return
    self.replacing = true
    asyncSpawn self.runReplace(paths, line)

  proc openSearchLocation(self: SearchView, path: string, line: int, column: int) =
    let position = point(line - 1, column)
    let editor = getServiceChecked(LayoutService).openFile(path)
    if editor.isSome:
      let te = editor.get.getTextEditorComponent()
      if te.isSome:
        te.get.targetSelection = position.toRange
        te.get.centerCursor(position)
    self.requestRender()

  proc searchRowHeight(b: var UiBuilder): float32 =
    if b.backendType == UiBackendType.Terminal:
      return 1.0'f32
    let textStyle = b.themeTextStyle(UiStyleIndexDefaultText)[]
    let metrics = b.getTextArrangement("M", textStyle.fontId, textStyle.fontSize, -1.0'f32, {})
    max(14.0'f32, ceil(metrics.ascent - metrics.descent))

  proc searchIcon(b: var UiBuilder, svgSource, fallback: string, tint: UiColor, rowHeight: float32, iconSize = 14.0'f32) =
    b.node:
      discard b.flex(0, 0)
      if b.backendType == UiBackendType.Terminal:
        discard b.size(1, 1).alignCenter().textStyleIndex(int(UiStyleIndexMutedText))
        discard b.text(fallback)
      else:
        discard b.size(iconSize, rowHeight)
        b.node:
          discard b.position(0, floor((rowHeight - iconSize) * 0.5'f32))
          if not b.svg(svgSource, iconSize, iconSize, tint, pixelSnap = true):
            discard b.text(fallback)

  proc searchOptionButton(b: var UiBuilder, label: string, active: bool): bool =
    ## Toggle button for match case, whole word and regex. Styled like `smallIconButton`: highlighted while
    ## hovered or active, and sized to its text so it lines up with the fields of its row.
    var clicked = false
    b.node("search-view-option-" & label):
      discard b.fit().backendPadding(3).cornerRadius(3).noChildHover()
      let hovered = b.wasHovered()
      if hovered or active:
        discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexButtonHover)[].fillColor)
      let textStyle = if hovered or active: UiStyleIndexButtonHoverText else: UiStyleIndexDefaultText
      discard b.textStyleIndex(int(textStyle)).text(label)
      clicked = b.wasClicked()
    clicked

  proc searchTextButton(b: var UiBuilder, label: string): bool =
    var clicked = false
    b.node("search-view-button"):
      let hovered = b.wasHovered()
      discard b.fit().alignCenter().backendPadding(3).cornerRadius(3).fillBackground()
        .backgroundColor(b.themeStyle(if hovered: UiStyleIndexButtonHover else: UiStyleIndexButton)[].fillColor)
        .textStyleIndex(int(UiStyleIndexButtonText)).text(label)
      clicked = b.wasClicked()
    clicked

  proc renderSearchRow(view: SearchView, b: var UiBuilder, item: SearchItem, row: TreeViewRow) =
    let hovered = b.wasHovered(includeChildren = true)
    let clicked = b.wasClicked(includeChildren = true)
    var actionClicked = false
    b.node("search-view-row"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      let rowHeight = b.searchRowHeight()
      case item.kind
      of SearchWorkspace:
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.name)
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($item.count)
      of SearchFile:
        let icon = fileIcon(item.name, false)
        b.searchIcon(icon, "📄", fileIconColor(icon, b.themeTextStyle(UiStyleIndexMutedText)[].textColor), rowHeight)
        b.node:
          discard b.fit().flex(0, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.name)
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexSmallText))
          if item.detail.len > 0:
            discard b.textColor(b.themeTextStyle(UiStyleIndexMutedText)[].textColor).text(item.detail)
        b.layoutHorizontal("search-view-file-right"):
          discard b.fit().flex(0, 0).backendGap(1)
          if hovered:
            if b.smallIconButton("Replace in file", SearchReplaceIcon, "⇄", 12.0'f32, 18.0'f32, rowHeight):
              actionClicked = true
              view.replaceAction(@[item.path], 0)
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($item.count)
      of SearchLine:
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText))
            .textColor(b.themeTextStyle(UiStyleIndexMutedText)[].textColor).text($item.lineNumber)
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText)).text(item.name)
          var positions: seq[int]
          for range in item.ranges:
            for i in range:
              positions.add i
          let runs = matchRuns(item.name, positions, b.themeStyle(UiStyleIndexAccent)[].fillColor)
          if runs.len > 0 and b.measureStyledText != nil:
            discard b.textRuns(runs)
        if hovered:
          if b.smallIconButton("Replace", SearchReplaceIcon, "⇄", 12.0'f32, 18.0'f32, rowHeight):
            actionClicked = true
            view.replaceAction(@[item.path], item.lineNumber)
    if clicked and not actionClicked:
      if item.kind == SearchLine:
        view.openSearchLocation(item.path, item.lineNumber, item.column)
      else:
        discard b.requestTreeTableToggle(row.cursor)

  proc toggleOption(self: SearchView, option: var bool) =
    option = not option
    if self.query.len > 0:
      self.scheduleSearch()
    self.requestRender()

  proc searchOptionRow(self: SearchView, nui: var UiBuilder): bool =
    ## Renders the Aa / ab / .* toggles; returns true when a search-affecting option changed.
    var changed = false
    nui.node("search-view-options"):
      discard nui.fit().flex(0, 0).flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
        .backendGap(2)
      if nui.searchOptionButton("Aa", self.caseSensitive):
        self.caseSensitive = not self.caseSensitive
        changed = true
      if nui.searchOptionButton("ab", self.wholeWord):
        self.wholeWord = not self.wholeWord
        changed = true
      if nui.searchOptionButton(".*", self.useRegex):
        self.useRegex = not self.useRegex
        changed = true
    changed

  proc renderSearchViewNui(self: SearchView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      let input = nui.frameCtx.input
      let inputFocused = nui.focusedNode != noneNodeId() and nui.focusedNode in self.inputNodes
      let dirty = self.dirty or (inputFocused and
        (input.textInput.len > 0 or input.keysPressed != {} or
          input.keysRepeated != {} or input.keysReleased != {}))
      self.resetDirty()

      nui.viewPanel("search-view", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4, cacheSubtree: true, cacheDirty: dirty)
            .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText)).text("Search")
      do:
        if nui.smallIconButton("Replace", SearchReplaceIcon, "⇄", 12.0'f32, active = self.showReplace):
          self.showReplace = not self.showReplace
        if nui.smallIconButton("Filters", SearchFilterIcon, "F", 12.0'f32, active = self.showFilters):
          self.showFilters = not self.showFilters
          self.scheduleSearch()
      do:
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)

        # Rebuilt by the body below. A cached panel keeps the nodes of the previous frame, so they stay registered.
        self.inputNodes.setLen(0)
        nui.layoutVertical("search-view-body"):
          discard nui.fillX().fillY().backendGap(4)

          let queryOld = self.query
          var submitted = false
          nui.node("search-view-query"):
            discard nui.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
              .backendGap(2)
            let queryIndex = nui.nodes.len
            submitted = nui.textField(self.query, "Search")
            nui.withParent(queryIndex):
              discard nui.fitX(false).flex(1, 1, 0).minWidth(0).maskChildren()
            self.inputNodes.add nui.nodes[queryIndex].id
            if self.focusQuery:
              self.focusQuery = false
              discard nui.requestFocus(nui.nodes[queryIndex].id)
            if self.searchOptionRow(nui):
              self.scheduleSearch()
          if submitted:
            asyncSpawn self.runSearch()
          elif self.query != queryOld:
            self.scheduleSearch()

          if self.showReplace:
            nui.node("search-view-replace"):
              discard nui.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
                .backendGap(2)
              let replaceIndex = nui.nodes.len
              discard nui.textField(self.replacement, "Replace")
              nui.withParent(replaceIndex):
                discard nui.fitX(false).flex(1, 1, 0).minWidth(0).maskChildren()
              self.inputNodes.add nui.nodes[replaceIndex].id
              if nui.searchTextButton("Replace All") and self.query.len > 0:
                self.replaceAction(@[], 0)

          nui.node("search-view-status"):
            discard nui.fillX().fitY()
            if self.status.len > 0:
              discard nui.fit().textStyleIndex(int(if self.statusError: UiStyleIndexErrorText else: UiStyleIndexMutedText))
                .text(self.status)

          if self.showFilters:
            nui.node("search-view-include-label"):
              discard nui.fit().textStyleIndex(int(UiStyleIndexSmallText))
                .textColor(nui.themeTextStyle(UiStyleIndexMutedText)[].textColor).text("files to include")
            nui.node("search-view-include"):
              discard nui.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
                .backendGap(2)
              let includeIndex = nui.nodes.len
              let includeOld = self.includeText
              let includeSubmitted = nui.textField(self.includeText, "e.g. *.ts, src/**/include")
              nui.withParent(includeIndex):
                discard nui.fitX(false).flex(1, 1, 0).minWidth(0).maskChildren()
              self.inputNodes.add nui.nodes[includeIndex].id
              if includeSubmitted:
                asyncSpawn self.runSearch()
              elif self.includeText != includeOld:
                self.scheduleSearch()

            nui.node("search-view-exclude-label"):
              discard nui.fit().textStyleIndex(int(UiStyleIndexSmallText))
                .textColor(nui.themeTextStyle(UiStyleIndexMutedText)[].textColor).text("files to exclude")
            nui.node("search-view-exclude"):
              discard nui.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
                .backendGap(2)
              let excludeIndex = nui.nodes.len
              let excludeOld = self.excludeText
              let excludeSubmitted = nui.textField(self.excludeText, "e.g. *.log, dist/**")
              nui.withParent(excludeIndex):
                discard nui.fitX(false).flex(1, 1, 0).minWidth(0).maskChildren()
              self.inputNodes.add nui.nodes[excludeIndex].id
              if nui.searchOptionButton("Ignore", self.ignoreFiles):
                self.ignoreFiles = not self.ignoreFiles
                self.scheduleSearch()
              if excludeSubmitted:
                asyncSpawn self.runSearch()
              elif self.excludeText != excludeOld:
                self.scheduleSearch()

          nui.build(self.tree)

  proc getSearchViewEventHandlers(self: SearchView): seq[EventHandler] =
    # While a search or replace field has focus it receives all regular input instead of keybindings.
    if self.platform.nui.focusedNode != noneNodeId() and self.platform.nui.focusedNode in self.inputNodes:
      if self.inputHandler == nil:
        let settings = ConfigStore.new("search-view-input", "", settings = %%*{
          "input.search-view.input.consume-all-input": true})
        let config = EventHandlerConfig(context: "search-view.input", settings: settings)
        assignEventHandler(self.inputHandler, config):
          discard
      return @[self.inputHandler]
    return @[]

  proc kind(self: SearchView): string = "search-view"
  proc desc(self: SearchView): string = "Search"
  proc display(self: SearchView): string = "Search"
  proc copy(self: SearchView): View = self
  proc saveLayout(self: SearchView): JsonNode =
    result = newJObject()
    result["kind"] = "search-view".toJson

  proc saveState(self: SearchView): JsonNode =
    result = newJObject()
    result["kind"] = "search-view".toJson

  proc newSearchView(): SearchView =
    let view = SearchView()
    view.ignoreFiles = true
    view.tree = newTreeView[SearchItem]("search-view-tree",
      proc(b: var UiBuilder, item: SearchItem, row: TreeViewRow) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          try:
            view.renderSearchRow(b, item, row)
          except:
            discard,
      searchItemKey)
    view.tree.showSearch = false
    view.tree.options.showIndentationLines = true
    view.tree.options.highlightHoveredRow = true
    view.tree.expandAllOnTree = true
    # Every item matches, the tree keeps its order: the result is the tree as it was built on the worker thread.
    view.tree.setFilterOptions(FilterOptions(scope: AllNodes, display: MatchesOnly, sort: NoSort))
    view.tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()
    view.searchTask = newDelayedTask(SearchDebounceMs, false, false,
      proc(): Future[void] {.async: (raises: []).} =
        await view.runSearch()
    )
    view.renderNuiImpl = proc(v: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderSearchViewNui(v.SearchView, nui)

    view.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      getSearchViewEventHandlers(self.SearchView)

    view.getActiveEditorImpl = proc(self: View): Option[DocumentEditor] =
      DocumentEditor.none

    view.kindImpl = proc(self: View): string = kind(self.SearchView)
    view.descImpl = proc(self: View): string = desc(self.SearchView)
    view.displayImpl = proc(self: View): string = display(self.SearchView)
    view.copyImpl = proc(self: View): View = copy(self.SearchView)
    view.saveLayoutImpl = proc(self: View, discardedViews: HashSet[Id]): JsonNode = saveLayout(self.SearchView)
    view.saveStateImpl = proc(self: View): JsonNode = saveState(self.SearchView)
    view

  proc getSearchView(): SearchView =
    {.gcsafe.}:
      if searchViewInstance.isNil:
        raise newException(ValueError, "Search view not initialized")
      searchViewInstance

  proc searchViewToggle(view: SearchView) =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      layout.addView(view, slot = "#small-left", focus = true)
      view.focusQuery = true
      view.requestRender()

  proc searchViewFocus(view: SearchView) =
    view.focusQuery = true
    view.requestRender()

  proc searchViewSearch(view: SearchView, query: string) =
    ## Shows the search view, sets the query and runs the search.
    let layout = getServiceChecked(LayoutService)
    if not layout.isViewVisible(view):
      layout.addView(view, slot = "#small-left", focus = true)
    view.query = query
    view.focusQuery = true
    asyncSpawn view.runSearch()
    view.requestRender()

  proc searchViewToggleCaseSensitive(view: SearchView) =
    view.toggleOption(view.caseSensitive)

  proc searchViewToggleWholeWord(view: SearchView) =
    view.toggleOption(view.wholeWord)

  proc searchViewToggleRegex(view: SearchView) =
    view.toggleOption(view.useRegex)

  proc searchViewReplaceAll(view: SearchView, replacement: string) =
    view.replacement = replacement
    view.replaceAction(@[], 0)

  include generated/search_view_commands

  proc init_module_search_view*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize init_module_search_view: no services found"
      return

    let layout = services.getServiceChecked(LayoutService)
    searchViewInstance = newSearchView()
    searchViewInstance.platform = services.getServiceChecked(PlatformService).platform

    let view = searchViewInstance
    layout.addViewFactory "search-view", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(getServiceChecked(CommandService))
