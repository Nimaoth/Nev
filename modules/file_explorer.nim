#use layout command_service workspace vfs_service
import std/[algorithm, json, os, sets, tables]
import service, view
import component
import nuigi/debug/profiler

export component

const currentSourcePath2 = currentSourcePath()
include module_base

when implModule:
  import std/[math, strutils]
  import misc/[custom_async, custom_logger, id, myjsonutils]
  import layout/layout, command_service, workspace, vfs, vfs_service, platform, view_panel, config_provider
  from nuigi import UiBuilder, UiStyleIndex, UiTextStyleIndex,
    fillX, fillY, fit, fitY, fillBackground, styleIndex, textStyleIndex,
    text, padding, gap, layoutVertical, layoutHorizontal,
    layoutHorizontalReverse, node, wasClicked, size, alignCenter,
    UiBackendType, svg, themeTextStyle,
    height, currentNode, UiColor, rgba, position, getTextArrangement,
    UiTextLayoutOptions, textLayout
  from nuigi/widgets import button, tableColumnFill,
    tableColumnFit
  import nuigi/widgets/tree_table

  logCategory "file-explorer"

  type
    FileExplorerRoot = enum
      VirtualFileSystemRoot
      WorkspaceRoot

    VirtualFileSystemEntry = object
      name: string
      kind: FileKind
      fullPath: string

    VirtualFileSystemCursorCache = ref object
      vfs: VFS
      listings: Table[string, seq[VirtualFileSystemEntry]]
      loading: HashSet[string]
      onChanged: proc() {.gcsafe, raises: [].}

    VirtualFileSystemCursorLocation = ref object
      parent: VirtualFileSystemCursorLocation
      fullPath: string
      parentPath: string
      fieldName: string
      path: seq[int]
      index: int
      kind: FileKind

    VirtualFileSystemCursor = ref object of TreeCursor
      cache: VirtualFileSystemCursorCache
      location: VirtualFileSystemCursorLocation

    FileExplorerView* = ref object of View
      workspace: Workspace
      vfs: VFS
      cursor: VirtualFileSystemCursor
      cursorVersion: int
      rootPath: string
      root: FileExplorerRoot = WorkspaceRoot
      rootFolders: seq[string]

  var gFileExplorerView: FileExplorerView

  func explorerIconSvg(path: string): string =
    "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\">" &
      "<path fill=\"none\" stroke=\"white\" stroke-width=\"1.2\" " &
      "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"" & path & "\"/></svg>"

  const
    explorerFolderIcon = explorerIconSvg("M1.5 4V2.5H6L7.5 4H14.5V13.5H1.5Z")
    explorerFileIcon = explorerIconSvg("M3 1.5H9L13 5.5V14.5H3Z M9 1.5V5.5H13")
    explorerNimIcon = explorerIconSvg("M2 5L4 7L5 3L8 6L11 3L12 7L14 5L12 12H4Z M5 14H11")
    explorerPythonIcon = explorerIconSvg("M3 5V3Q3 1.5 5 1.5H9Q11 1.5 11 3V8H5V11H2Q1 11 1 9V7Q1 5 3 5H8 M13 11V13Q13 14.5 11 14.5H7Q5 14.5 5 13V8H11V5H14Q15 5 15 7V9Q15 11 13 11H8 M6 3.5H6.1 M10 12.5H10.1")
    explorerJavaScriptIcon = explorerIconSvg("M1.5 1.5H14.5V14.5H1.5Z M8 5V10Q8 12 6 12Q4 12 4 10 M12 6Q10 4 10 7Q10 8 11 8Q13 8 12 11Q11 13 10 11")
    explorerTypeScriptIcon = explorerIconSvg("M1.5 1.5H14.5V14.5H1.5Z M4 5H9 M6.5 5V12 M12 6Q10 4 10 7Q10 8 11 8Q13 8 12 11Q11 13 10 11")
    explorerCodeIcon = explorerIconSvg("M5 4L1 8L5 12 M11 4L15 8L11 12 M9.5 2L6.5 14")
    explorerMarkupIcon = explorerIconSvg("M5 5L1.5 8L5 11 M11 5L14.5 8L11 11 M9 3L7 13 M3 14H13")
    explorerStyleIcon = explorerIconSvg("M8 1.5L14.5 8L8 14.5L1.5 8Z M5 6H11 M5 8H10 M6 10H9")
    explorerJsonIcon = explorerIconSvg("M6 2H5Q3 2 3 4V6Q3 8 1 8Q3 8 3 10V12Q3 14 5 14H6 M10 2H11Q13 2 13 4V6Q13 8 15 8Q13 8 13 10V12Q13 14 11 14H10 M8 6V6.1 M8 10V10.1")
    explorerConfigIcon = explorerIconSvg("M2 4H5 M8 4H14 M2 8H9 M12 8H14 M2 12H4 M7 12H14 M5 2V6H8V2Z M9 6V10H12V6Z M4 10V14H7V10Z")
    explorerMarkdownIcon = explorerIconSvg("M1.5 3H14.5V13H1.5Z M4 10V6L6 8L8 6V10 M11.5 6V10 M10 8.5L11.5 10L13 8.5")
    explorerTextIcon = explorerIconSvg("M3 1.5H10L13 4.5V14.5H3Z M5.5 6H10.5 M5.5 9H10.5 M5.5 12H9")
    explorerImageIcon = explorerIconSvg("M1.5 2H14.5V14H1.5Z M1.5 12L5.5 8L8 10.5L10.5 7L14.5 11 M6 5A1 1 0 1 1 4 5A1 1 0 1 1 6 5")
    explorerAudioIcon = explorerIconSvg("M6 11V3L13 1.5V9.5 M6 5L13 3.5 M6 12A2 1.5 0 1 1 2 12A2 1.5 0 1 1 6 12 M13 10.5A2 1.5 0 1 1 9 10.5A2 1.5 0 1 1 13 10.5")
    explorerVideoIcon = explorerIconSvg("M1.5 2H14.5V14H1.5Z M6 5L11 8L6 11Z")
    explorerArchiveIcon = explorerIconSvg("M3 1.5H13V14.5H3Z M7 2V4H9V6H7V8H9 M7 10H9V13H7Z")

  func fileExplorerIcon(name: string, kind: FileKind): string =
    if kind == FileKind.Directory:
      return explorerFolderIcon
    case name.splitFile.ext.toLowerAscii
    of ".nim", ".nims", ".nimble": explorerNimIcon
    of ".py", ".pyw": explorerPythonIcon
    of ".js", ".jsx", ".mjs", ".cjs": explorerJavaScriptIcon
    of ".ts", ".tsx", ".mts", ".cts": explorerTypeScriptIcon
    of ".c", ".h", ".cpp", ".hpp", ".cc", ".cxx", ".cs", ".rs", ".go",
        ".java", ".kt", ".swift", ".rb", ".lua", ".sh", ".ps1", ".sql":
      explorerCodeIcon
    of ".html", ".htm", ".xml", ".vue", ".svelte": explorerMarkupIcon
    of ".css", ".scss", ".sass", ".less": explorerStyleIcon
    of ".json", ".jsonc", ".json5": explorerJsonIcon
    of ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf": explorerConfigIcon
    of ".md", ".markdown", ".mdx": explorerMarkdownIcon
    of ".txt", ".log", ".rst": explorerTextIcon
    of ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".bmp", ".ico":
      explorerImageIcon
    of ".mp3", ".wav", ".ogg", ".flac", ".m4a": explorerAudioIcon
    of ".mp4", ".mkv", ".webm", ".avi", ".mov": explorerVideoIcon
    of ".zip", ".tar", ".gz", ".bz2", ".xz", ".7z", ".rar": explorerArchiveIcon
    else: explorerFileIcon

  func fileExplorerIconColor(icon: string, fallback: UiColor): UiColor =
    result = case icon
      of explorerFolderIcon: rgba(0.90, 0.65, 0.30)
      of explorerNimIcon: rgba(0.95, 0.80, 0.35)
      of explorerPythonIcon: rgba(0.40, 0.70, 0.90)
      of explorerJavaScriptIcon: rgba(0.90, 0.85, 0.30)
      of explorerTypeScriptIcon: rgba(0.35, 0.60, 0.95)
      of explorerCodeIcon: rgba(0.40, 0.80, 0.80)
      of explorerMarkupIcon: rgba(0.95, 0.55, 0.35)
      of explorerStyleIcon: rgba(0.70, 0.55, 0.95)
      of explorerJsonIcon: rgba(0.75, 0.80, 0.40)
      of explorerConfigIcon: rgba(0.60, 0.70, 0.80)
      of explorerMarkdownIcon: rgba(0.50, 0.75, 0.95)
      of explorerImageIcon: rgba(0.45, 0.80, 0.50)
      of explorerAudioIcon: rgba(0.80, 0.55, 0.90)
      of explorerVideoIcon: rgba(0.95, 0.50, 0.65)
      of explorerArchiveIcon: rgba(0.75, 0.60, 0.40)
      else: fallback
    result.a = fallback.a

  func fullPath(cursor: VirtualFileSystemCursor): string {.inline.} =
    cursor.location.fullPath

  func kind(cursor: VirtualFileSystemCursor): FileKind {.inline.} =
    cursor.location.kind

  proc pathWithIndex(path: seq[int], index: int): seq[int] =
    result = newSeqOfCap[int](path.len + 1)
    result.add(path)
    result.add(index)

  proc applyLocation(
      cursor: VirtualFileSystemCursor,
      location: VirtualFileSystemCursorLocation) =
    cursor.location = location
    cursor.fieldName = location.fieldName
    cursor.path = location.path
    cursor.index = location.index

  proc cursorAt(
      cursor: VirtualFileSystemCursor,
      location: VirtualFileSystemCursorLocation): VirtualFileSystemCursor =
    result = VirtualFileSystemCursor(cache: cursor.cache)
    result.applyLocation(location)

  proc copyPathPrefix(path: seq[int], count: int): seq[int] =
    result = newSeqOfCap[int](count)
    for index in 0 ..< count:
      result.add(path[index])

  proc rebaseLocation(
      location: VirtualFileSystemCursorLocation,
      path: seq[int],
      depth: int): VirtualFileSystemCursorLocation =
    var parent: VirtualFileSystemCursorLocation = nil
    if location.parent != nil:
      parent = location.parent.rebaseLocation(path, depth - 1)
    result = VirtualFileSystemCursorLocation(
      parent: parent,
      fullPath: location.fullPath,
      parentPath: location.parentPath,
      fieldName: location.fieldName,
      path: copyPathPrefix(path, depth),
      index: if depth > 0: path[depth - 1] else: 0,
      kind: location.kind)

  proc requestListing(
      cache: VirtualFileSystemCursorCache,
      directoryPath: string): ptr seq[VirtualFileSystemEntry] =
    prof("requestListing")
    if directoryPath notin cache.listings:
      prof("list")
      cache.listings[directoryPath] = @[]
      if directoryPath notin cache.loading:
        prof("load")
        cache.loading.incl(directoryPath)
        proc loadListing() {.async: (raises: []).} =
          let listing = await cache.vfs.getDirectoryListing(directoryPath)
          var folders = listing.folders
          var files = listing.files
          folders.sort(system.cmp[string])
          files.sort(system.cmp[string])
          var entries = newSeqOfCap[VirtualFileSystemEntry](
            folders.len + files.len)
          for name in folders:
            entries.add VirtualFileSystemEntry(
              name: name,
              kind: FileKind.Directory)
          for name in files:
            entries.add VirtualFileSystemEntry(
              name: name,
              kind: FileKind.File)
          cache.listings[directoryPath] = entries
          cache.loading.excl(directoryPath)
          if cache.onChanged != nil:
            cache.onChanged()
        asyncSpawn loadListing()
    return cache.listings.mgetOrPut(directoryPath, @[]).addr

  proc listedChild(
      cursor: VirtualFileSystemCursor,
      parent: VirtualFileSystemCursorLocation,
      entry: VirtualFileSystemEntry,
      index: int): VirtualFileSystemCursorLocation =
    VirtualFileSystemCursorLocation(
      parent: parent,
      fullPath: if entry.fullPath.len > 0: entry.fullPath else: parent.fullPath // entry.name,
      parentPath: parent.fullPath,
      fieldName: entry.name,
      path: pathWithIndex(parent.path, index),
      index: index,
      kind: entry.kind)

  method clone(cursor: VirtualFileSystemCursor): TreeCursor =
    cursor.cursorAt(cursor.location)

  method updatePath(cursor: VirtualFileSystemCursor, path: seq[int]) =
    cursor.applyLocation(cursor.location.rebaseLocation(path, path.len))

  method replacePathPrefix(
      cursor: VirtualFileSystemCursor,
      oldPrefixLen: int,
      newPrefix: seq[int]) =
    prof("replacePathPrefix")
    if oldPrefixLen != newPrefix.len:
      let suffixLen = max(0, cursor.path.len - oldPrefixLen)
      var replacedPath = newSeq[int](newPrefix.len + suffixLen)
      for index in 0 ..< newPrefix.len:
        replacedPath[index] = newPrefix[index]
      for index in 0 ..< suffixLen:
        replacedPath[newPrefix.len + index] = cursor.path[oldPrefixLen + index]
      cursor.applyLocation(cursor.location.rebaseLocation(
        replacedPath, replacedPath.len))
      return

    var sharedDepth = 0
    while sharedDepth < newPrefix.len and
        cursor.path[sharedDepth] == newPrefix[sharedDepth]:
      inc sharedDepth
    if sharedDepth == newPrefix.len:
      return

    var oldLocations: seq[VirtualFileSystemCursorLocation] = @[]
    var sharedLocation = cursor.location
    while sharedLocation.path.len > sharedDepth:
      oldLocations.add(sharedLocation)
      if sharedLocation.parent == nil:
        break
      sharedLocation = sharedLocation.parent

    var parentLocation = sharedLocation
    for locationIndex in countdown(oldLocations.high, 0):
      let oldLocation = oldLocations[locationIndex]
      var path = newSeq[int](oldLocation.path.len)
      for pathIndex in 0 ..< path.len:
        path[pathIndex] = if pathIndex < newPrefix.len:
          newPrefix[pathIndex]
        else:
          oldLocation.path[pathIndex]
      parentLocation = VirtualFileSystemCursorLocation(
        parent: parentLocation,
        fullPath: oldLocation.fullPath,
        parentPath: oldLocation.parentPath,
        fieldName: oldLocation.fieldName,
        path: path,
        index: path[^1],
        kind: oldLocation.kind)
    cursor.applyLocation(parentLocation)

  method cursorKey(cursor: VirtualFileSystemCursor): string =
    cursor.fullPath

  method childCount(cursor: VirtualFileSystemCursor): int =
    if cursor.kind != FileKind.Directory:
      return 0
    cursor.cache.requestListing(cursor.fullPath)[].len

  method resolveChild(
      cursor: VirtualFileSystemCursor,
      child: TreeCursor): TreeCursor =
    prof("resolveChild")
    let expected = VirtualFileSystemCursor(child)
    if expected.location.parentPath != cursor.fullPath:
      return nil
    let entries = cursor.cache.requestListing(cursor.fullPath)
    var foundIndex = -1
    if expected.index >= 0 and expected.index < entries[].len and
        cursor.listedChild(cursor.location, entries[][expected.index],
          expected.index).fullPath == expected.fullPath:
      foundIndex = expected.index
    else:
      for index, entry in entries[]:
        if cursor.listedChild(cursor.location, entry, index).fullPath ==
            expected.fullPath and entry.kind == expected.kind:
          foundIndex = index
          break
    if foundIndex < 0:
      return nil
    cursor.cursorAt(cursor.listedChild(
      cursor.location, entries[][foundIndex], foundIndex))

  method enterChild(cursor: VirtualFileSystemCursor): bool =
    prof("enterChild")
    if cursor.kind != FileKind.Directory:
      return false
    let entries = cursor.cache.requestListing(cursor.fullPath)
    if entries[].len == 0:
      return false
    cursor.applyLocation(cursor.listedChild(
      cursor.location, entries[][0], 0))
    true

  proc moveBy(cursor: VirtualFileSystemCursor, count: int): bool =
    prof("moveBy")
    if cursor.location.parent == nil:
      return false
    let entries = cursor.cache.requestListing(cursor.location.parentPath)
    let targetIndex = cursor.index + count
    if targetIndex < 0 or targetIndex >= entries[].len:
      return false
    cursor.applyLocation(cursor.listedChild(
      cursor.location.parent, entries[][targetIndex], targetIndex))
    true

  method moveNext(
      cursor: VirtualFileSystemCursor, count: int = 1): bool =
    cursor.moveBy(count)

  method movePrev(
      cursor: VirtualFileSystemCursor, count: int = 1): bool =
    cursor.moveBy(-count)

  method exitChild(cursor: VirtualFileSystemCursor): bool =
    if cursor.location.parent == nil:
      return false
    cursor.applyLocation(cursor.location.parent)
    true

  proc virtualFileSystemCursor(
      vfs: VFS,
      root: string,
      displayName: string,
      onChanged: proc() {.gcsafe, raises: [].}): VirtualFileSystemCursor =
    let cache = VirtualFileSystemCursorCache(
      vfs: vfs,
      listings: initTable[string, seq[VirtualFileSystemEntry]](),
      loading: initHashSet[string](),
      onChanged: onChanged)
    result = VirtualFileSystemCursor(cache: cache)
    result.applyLocation(VirtualFileSystemCursorLocation(
      fullPath: root,
      parentPath: parentDirectory(root),
      fieldName: displayName,
      path: @[],
      index: 0,
      kind: FileKind.Directory))

  proc selectedRootPath(view: FileExplorerView): string =
    case view.root
    of VirtualFileSystemRoot:
      result = ""
    of WorkspaceRoot:
      result = "file-explorer-workspaces://"

  proc workspaceFolderPaths(view: FileExplorerView): seq[string] =
    if view.workspace != nil:
      result.add view.workspace.path
      result.add view.workspace.additionalPaths

  proc selectedRootDisplayName(view: FileExplorerView): string =
    case view.root
    of VirtualFileSystemRoot:
      result = "Virtual File System"
    of WorkspaceRoot:
      result = "Workspaces"

  proc resetCursor(view: FileExplorerView) =
    let root = view.selectedRootPath()
    view.rootPath = root
    inc view.cursorVersion
    view.rootFolders = view.workspaceFolderPaths()
    view.cursor = virtualFileSystemCursor(
      view.vfs,
      root,
      view.selectedRootDisplayName(),
      proc() {.gcsafe, raises: [].} = view.markDirty())
    if view.root == WorkspaceRoot:
      var entries: seq[VirtualFileSystemEntry]
      for index, path in view.rootFolders:
        if path.len == 0:
          continue
        let name = path.normalizedPath.splitPath.tail
        entries.add VirtualFileSystemEntry(
          name: if name.len > 0: name else: path,
          kind: FileKind.Directory,
          fullPath: "ws" & $index & "://")
      view.cursor.cache.listings[root] = entries

  proc selectRoot(view: FileExplorerView, root: FileExplorerRoot) =
    if view.root == root:
      return
    view.root = root
    view.resetCursor()
    view.markDirty()

  proc fileExplorerRefresh(view: FileExplorerView) {.gcsafe, raises: [].} =
    try:
      view.resetCursor()
      view.markDirty()
    except:
      log lvlError, "Failed to refresh file explorer"

  proc getFileExplorerView(): FileExplorerView =
    {.gcsafe.}:
      if gFileExplorerView.isNil:
        raise newException(ValueError, "File explorer view not initialized")
      gFileExplorerView

  proc renderFileExplorerRow(
      b: var UiBuilder, cursor: TreeCursor, index: int) {.nimcall, gcsafe, raises: [].} =
    try:
      let fileCursor = VirtualFileSystemCursor(cursor)
      let clicked = b.wasClicked(includeChildren = true)

      b.layoutHorizontal:
        discard b.fillX().fitY().backendGap(4)
        var rowHeight = 14.0'f32
        var layout: UiTextLayoutOptions
        let terminal = b.backendType == UiBackendType.Terminal
        if not terminal:
          # Integer line height and baseline so the icon and the text snap to the same pixels.
          let textStyle = b.themeTextStyle(UiStyleIndexDefaultText)[]
          let metrics = b.getTextArrangement("M", textStyle.fontId, textStyle.fontSize, -1.0'f32, {})
          rowHeight = max(14.0'f32, ceil(metrics.ascent - metrics.descent))
          layout = UiTextLayoutOptions(lineHeight: rowHeight,
            baseline: round(metrics.ascent + (rowHeight - (metrics.ascent - metrics.descent)) * 0.5'f32))
        b.node:
          if terminal:
            discard b.size(1, 1).alignCenter()
          else:
            discard b.size(14, rowHeight)
          discard b.textStyleIndex(int(UiStyleIndexMutedText))
          let icon = fileExplorerIcon(cursor.fieldName, fileCursor.kind)
          let tint = fileExplorerIconColor(icon,
            b.themeTextStyle(UiStyleIndexMutedText).textColor)
          if terminal:
            discard b.text(if fileCursor.kind == FileKind.Directory: "📁" else: "📄")
          else:
            b.node:
              discard b.position(0, floor((rowHeight - 14.0'f32) * 0.5'f32))
              if not b.svg(icon, 14, 14, tint, pixelSnap = true):
                discard b.text(if fileCursor.kind == FileKind.Directory: "📁" else: "📄")
        b.node:
          discard b.fillX().textStyleIndex(int(UiStyleIndexDefaultText))
          if terminal:
            discard b.fitY()
          else:
            discard b.height(rowHeight).textLayout(layout)
          discard b.text(cursor.fieldName)
      b.node:
        let childCount = if fileCursor.kind == FileKind.Directory:
          cursor.childCount()
        else:
          0
        discard b.fit().textStyleIndex(int(UiStyleIndexSmallText))
          .text(if fileCursor.kind == FileKind.Directory: $childCount else: "")

      discard b.fitY(false).height(ceil(b.currentNode.size.y))

      if clicked:
        if fileCursor.kind == FileKind.File:
          discard getServiceChecked(LayoutService).openFile(fileCursor.fullPath)
        else:
          # The pending toggle is a single slot, so a chevron click doesn't toggle twice.
          discard b.requestTreeTableToggle(cursor)
    except:
      discard

  proc renderFileExplorerNui(
      self: FileExplorerView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      self.resetDirty()
      let root = self.selectedRootPath()
      if self.cursor == nil or self.rootPath != root or
          self.rootFolders != self.workspaceFolderPaths():
        self.resetCursor()

      nui.viewPanel("file-explorer", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4).withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText))
            .text("File Explorer")
        nui.layoutHorizontalReverse:
          discard nui.fillX().fitY().backendGap(4)
          if nui.button("Refresh"):
            self.fileExplorerRefresh()
          if nui.button(if self.root == WorkspaceRoot: "Show VFS" else: "Show Workspaces"):
            self.selectRoot(if self.root == WorkspaceRoot:
              VirtualFileSystemRoot else: WorkspaceRoot)
      do:
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)

        nui.layoutVertical("file-explorer-tree-" & $self.cursorVersion):
          discard nui.fillX().fillY()
          if self.cursor != nil:
            var options = defaultTreeTableOptions()
            options.columns = @[
              tableColumnFill(),
              tableColumnFit(),
            ]
            options.hideRoot = self.root == WorkspaceRoot
            options.showIndentationLines = true
            options.highlightHoveredRow = true
            options.expandCollapseButtons = false
            nui.treeTable(self.cursor, options, renderFileExplorerRow)
          else:
            nui.node:
              discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText))
                .text("No workspace")

  proc kind(self: FileExplorerView): string = "file-explorer"
  proc desc(self: FileExplorerView): string = "File Explorer"
  proc display(self: FileExplorerView): string = "File Explorer"
  proc copy(self: FileExplorerView): View = self

  proc saveLayout(self: FileExplorerView, discardedViews: HashSet[Id]): JsonNode =
    result = newJObject()
    result["kind"] = "file-explorer".toJson

  proc saveState(self: FileExplorerView): JsonNode =
    result = newJObject()
    result["kind"] = "file-explorer".toJson

  proc newFileExplorerView(workspace: Workspace, vfs: VFS): FileExplorerView =
    result = FileExplorerView(workspace: workspace, vfs: vfs)
    result.renderNuiImpl = proc(
        view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderFileExplorerNui(view.FileExplorerView, nui)
    result.kindImpl = proc(self: View): string = kind(self.FileExplorerView)
    result.descImpl = proc(self: View): string = desc(self.FileExplorerView)
    result.displayImpl = proc(self: View): string = display(self.FileExplorerView)
    result.copyImpl = proc(self: View): View = copy(self.FileExplorerView)
    result.saveLayoutImpl = proc(
        self: View, discardedViews: HashSet[Id]): JsonNode =
      saveLayout(self.FileExplorerView, discardedViews)
    result.saveStateImpl = proc(self: View): JsonNode =
      saveState(self.FileExplorerView)
    result.fileExplorerRefresh()

  proc fileExplorerToggle(view: FileExplorerView) {.gcsafe, raises: [].} =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      view.fileExplorerRefresh()
      layout.addView(view, slot = "#small-left", focus = true)

  include generated/file_explorer_commands

  proc init_module_file_explorer*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize file explorer: no services found"
      return

    gFileExplorerView = newFileExplorerView(
      services.getServiceChecked(Workspace),
      services.getServiceChecked(VFSService).vfs)
    let view = gFileExplorerView
    let layout = services.getServiceChecked(LayoutService)

    layout.addViewFactory "file-explorer", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(services.getServiceChecked(CommandService))