#use layout command_service workspace vfs_service session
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
  import layout/layout, command_service, workspace, vfs, vfs_service, platform, view_panel, config_provider, custom_widgets
  import nuigi
  from nuigi/widgets import tableColumnFill,
    tableColumnFit
  import nuigi/widgets/tree_table
  import file_icons
  import session, tree_table_session

  logCategory "file-explorer"

  const
    ExplorerRefreshIcon = smallIconSvg("M3 12 A9 9 0 0 1 18.7 5.7 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 5.3 18.3 L3 16 M3 21 V16 H8")
    ExplorerVfsIcon = smallIconSvg("M12 3 A9 9 0 1 0 12 21 A9 9 0 1 0 12 3 M3 12 H21 M12 3 C7 7 7 17 12 21 M12 3 C17 7 17 17 12 21")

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
      treeStates: array[FileExplorerRoot, TreeTable]
      rootPath: string
      root: FileExplorerRoot = WorkspaceRoot
      rootFolders: seq[string]

    FileExplorerDragUserData = ref object of UiDragUserData
      cursor: VirtualFileSystemCursor

  var gFileExplorerView: FileExplorerView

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
      directoryPath: string,
      reload: bool = false): ptr seq[VirtualFileSystemEntry] =
    prof("requestListing")
    if directoryPath notin cache.listings or reload:
      if directoryPath notin cache.listings:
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
      if view.cursor == nil or view.rootPath != view.selectedRootPath() or
          view.rootFolders != view.workspaceFolderPaths():
        view.resetCursor()
      else:
        var paths: seq[string]
        for path in view.cursor.cache.listings.keys:
          if path != "file-explorer-workspaces://":
            paths.add path
        for path in paths:
          discard view.cursor.cache.requestListing(path, reload = true)
      view.markDirty()
    except:
      log lvlError, "Failed to refresh file explorer"

  proc getFileExplorerView(): FileExplorerView =
    {.gcsafe.}:
      if gFileExplorerView.isNil:
        raise newException(ValueError, "File explorer view not initialized")
      gFileExplorerView

  # The VFS has no move operation, so drag and drop only works for entries on the local disk.
  proc localNativePath(cache: VirtualFileSystemCursorCache, path: string): string =
    ## Returns the native path of `path`, or "" if it is not on the local disk.
    let (vfs, relativePath) = cache.vfs.getVFS(path)
    if vfs != cache.vfs.getVFS("local://").vfs:
      return ""
    relativePath.normalizeNativePath

  proc comparableNativePath(path: string): string =
    result = path
    when defined(windows):
      result = result.toLowerAscii

  proc canMoveEntry(dragged, target: VirtualFileSystemCursor): bool =
    if dragged == nil or target == nil or target.kind != FileKind.Directory:
      return false
    # Roots such as `ws0://` are not moved.
    if dragged.location.parent == nil or dragged.fullPath.endsWith("://"):
      return false
    let cache = dragged.cache
    let source = localNativePath(cache, dragged.fullPath)
    let sourceParent = localNativePath(cache, dragged.location.parentPath)
    let targetDir = localNativePath(cache, target.fullPath)
    if source.len == 0 or sourceParent.len == 0 or targetDir.len == 0:
      return false

    let sourceKey = comparableNativePath(source)
    let targetKey = comparableNativePath(targetDir)
    if targetKey == sourceKey or targetKey.startsWith(sourceKey & "/"):
      return false
    if targetKey == comparableNativePath(sourceParent):
      return false
    let destination = targetDir / dragged.fieldName
    return not fileExists(destination) and not dirExists(destination)

  proc moveEntry(dragged, target: VirtualFileSystemCursor): bool =
    if not canMoveEntry(dragged, target):
      return false
    let cache = dragged.cache
    let source = localNativePath(cache, dragged.fullPath)
    let destination = localNativePath(cache, target.fullPath) / dragged.fieldName
    try:
      if dragged.kind == FileKind.Directory:
        moveDir(source, destination)
      else:
        moveFile(source, destination)
    except CatchableError as e:
      log lvlError, "Failed to move '", source, "' to '", destination, "': ", e.msg
      return false
    discard cache.requestListing(dragged.location.parentPath, reload = true)
    discard cache.requestListing(target.fullPath, reload = true)
    return true

  proc buildFileExplorerDragTooltip(
      b: var UiBuilder, userData: UiDragUserData, canDrop: bool) {.nimcall, raises: [].} =
    if userData == nil or not (userData of FileExplorerDragUserData):
      return
    let dragged = FileExplorerDragUserData(userData).cursor
    discard b.fit().fillBackground().styleIndex(UiStyleIndexTooltip)
      .backendBorderWidth(1, 0).backendPaddingX(6, 1).backendPaddingY(4, 0)
    discard b.textStyleIndex(int(UiStyleIndexDefaultText)).fit()
      .text(dragged.fieldName & (if canDrop: " - move here" else: " - cannot move here"))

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
          let icon = fileIcon(cursor.fieldName, fileCursor.kind == FileKind.Directory)
          let tint = fileIconColor(icon,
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

          # OS file drops are left to the app's file drop handling, so they are not consumed here.
          if b.beginDrop() and not b.isExternalDrag():
            let userData = b.dragData.userData
            let canDrop = userData != nil and userData of FileExplorerDragUserData and
              FileExplorerDragUserData(userData).cursor.canMoveEntry(fileCursor)
            if canDrop:
              discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
            if b.endDrop(canDrop) and moveEntry(FileExplorerDragUserData(userData).cursor, fileCursor):
              discard b.requestTreeTableExpand(cursor)

          let (_, began) = b.beginDrag()
          if began:
            b.setDragData(FileExplorerDragUserData(cursor: VirtualFileSystemCursor(fileCursor.clone())))
            b.setDragUiCallback(buildFileExplorerDragTooltip)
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
      let dirty = self.dirty
      self.resetDirty()
      let root = self.selectedRootPath()
      if self.cursor == nil or self.rootPath != root or
          self.rootFolders != self.workspaceFolderPaths():
        self.resetCursor()

      nui.viewPanel("file-explorer", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4, cacheSubtree: true, cacheDirty: dirty)
            .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText))
            .text("File Explorer")
      do:
        if nui.smallIconButton("Refresh", ExplorerRefreshIcon, "⟳"):
          self.fileExplorerRefresh()
        let rootLabel = if self.root == WorkspaceRoot:
          "Show Virtual File System" else: "Show Workspaces"
        nui.node("file-explorer-root-button"):
          discard nui.fit()
          let hovered = nui.wasHovered(includeChildren = true)
          let buttonId = nui.currentNode.id
          if nui.smallIconButton(rootLabel, ExplorerVfsIcon, "VFS"):
            self.selectRoot(if self.root == WorkspaceRoot:
              VirtualFileSystemRoot else: WorkspaceRoot)
          if hovered:
            let buttonPos = nui.absoluteNodePosPrev(buttonId)
            let buttonHeight = if nui.backendType == UiBackendType.Terminal: 1.0'f32 else: 18.0'f32
            nui.withParent(nui.overlays):
              nui.node("file-explorer-root-tooltip"):
                discard nui.fit().fillBackground().styleIndex(UiStyleIndexTooltip)
                  .backendBorderWidth(1, 0).backendPaddingX(6, 1).backendPaddingY(4, 0)
                  .offsets(buttonPos.x, buttonPos.y + buttonHeight, 0, 0)
                  .pivot(0, 0).finishAnchors().noHover()
                nui.node:
                  discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text(rootLabel)
      do:
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)

        nui.layoutVertical("file-explorer-tree-" & $self.root):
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
            nui.treeTable(self.treeStates[self.root], self.cursor, options, renderFileExplorerRow)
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

  proc saveFileExplorerSession(view: FileExplorerView): JsonNode =
    result = newJObject()
    result["root"] = %($view.root)
    for root in FileExplorerRoot:
      result[$root] = view.treeStates[root].saveTreeExpansion()

  proc loadFileExplorerSession(view: FileExplorerView, data: JsonNode) =
    try:
      if data == nil or data.kind != JObject:
        raise newException(ValueError, "File explorer session must be an object")
      var expansions: array[FileExplorerRoot, seq[TreeTableExpansionEntry]]
      for root in FileExplorerRoot:
        if data.hasKey($root):
          expansions[root] = loadTreeExpansion(data[$root])
      var selected = WorkspaceRoot
      if data.hasKey("root"):
        if data["root"].kind != JString:
          raise newException(ValueError, "File explorer root must be a string")
        selected = parseEnum[FileExplorerRoot](data["root"].getStr())
      for root in FileExplorerRoot:
        view.treeStates[root].restoreExpansionState(expansions[root])
      view.selectRoot(selected)
      view.markDirty()
    except CatchableError as e:
      log lvlError, "Failed to restore file explorer session: ", e.msg

  proc newFileExplorerView(workspace: Workspace, vfs: VFS): FileExplorerView =
    result = FileExplorerView(workspace: workspace, vfs: vfs)
    for root in FileExplorerRoot:
      result.treeStates[root] = newTreeTable(TreeCursor())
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

    services.getServiceChecked(SessionService).addSaveHandler "file-explorer",
      proc(): JsonNode = view.saveFileExplorerSession(),
      proc(data: JsonNode) = view.loadFileExplorerSession(data)

    layout.addViewFactory "file-explorer", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(services.getServiceChecked(CommandService))
