#use layout command_service workspace vfs_service session
import std/[algorithm, json, os, sets, tables]
import service, view
import component

export component

const currentSourcePath2 = currentSourcePath()
include module_base

## File explorer built on `TreeView[WorkspaceFileItem]`.
##
## - The workspaces root displays `workspace.fileTree` itself (shared, fully scanned, searchable without
##   expanding anything) and follows rescans through `onCachedFilesUpdated`.
## - The virtual file system root owns an `ItemTree` which starts with the top level listing. Directories
##   are listed when they are expanded (`TreeView.onExpansionChanged`) and the listing is put into the tree in
##   place with `setChild`, always through `requestTreeMutation` and addressed by key path, because the tree
##   may have changed by the time the listing arrives. A listed directory which is one of the workspace folders
##   uses the subtree of `workspace.fileTree` instead (shared, not copied) and is spliced again after a rescan.
## - Collapsing only hides rows, loaded subtrees stay in the tree and stay searchable.

when implModule:
  import std/[math, strutils, options]
  import misc/[custom_async, custom_logger, id, myjsonutils, event, item_tree, item_tree_filter]
  import layout/layout, command_service, workspace, vfs, vfs_service, platform, view_panel, config_provider, custom_widgets, document
  import nuigi
  from nuigi/widgets import tableColumnFill,
    tableColumnFit
  import nuigi/widgets/tree_table
  import file_icons
  import session, tree_table_session, tree_view
  import input_handler/input_handler

  logCategory "file-explorer"

  const
    ExplorerRefreshIcon = smallIconSvg("M3 12 A9 9 0 0 1 18.7 5.7 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 5.3 18.3 L3 16 M3 21 V16 H8")
    ExplorerVfsIcon = smallIconSvg("M12 3 A9 9 0 1 0 12 21 A9 9 0 1 0 12 3 M3 12 H21 M12 3 C7 7 7 17 12 21 M12 3 C17 7 17 17 12 21")
    ExplorerLocateIcon = smallIconSvg("M12 8 A4 4 0 1 0 12 16 A4 4 0 1 0 12 8 M12 2 V6 M12 18 V22 M2 12 H6 M18 12 H22")
    ExplorerHiddenIcon = smallIconSvg("M1 12 C4 6 8 4 12 4 C16 4 20 6 23 12 C20 18 16 20 12 20 C8 20 4 18 1 12 M12 9 A3 3 0 1 0 12 15 A3 3 0 1 0 12 9")
    FieldName = 0 ## Match field of the file name

  type
    FileExplorerRoot = enum
      VirtualFileSystemRoot
      WorkspaceRoot

    FileExplorerView* = ref object of View
      workspace: Workspace
      vfs: VFS
      trees: array[FileExplorerRoot, TreeView[WorkspaceFileItem]]
      vfsTree: ItemTree[WorkspaceFileItem] # Owned by the explorer, nil until the VFS root was shown once
      vfsRootPending: bool
      # Key paths (joined with `KeySeparator`) of directories of `vfsTree`
      loaded: HashSet[string] ## Listed or spliced, never listed again just because they are expanded
      spliced: HashSet[string] ## Subtree is shared with `workspace.fileTree`
      pending: HashSet[string] ## Listing in flight
      failed: HashSet[string] ## Listing failed, retried on refresh
      root: FileExplorerRoot = WorkspaceRoot
      scanListener: Id
      pendingRevealPath: string ## File which gets expanded and scrolled into view as soon as the tree is ready

    FileExplorerDragUserData = ref object of UiDragUserData
      item: WorkspaceFileItem
      keyPath: seq[string]
      isRoot: bool ## Top level entries (workspace folders, VFS mounts) are not moved.

  var gFileExplorerView: FileExplorerView

  proc fileItemKey(item: WorkspaceFileItem): string = item.name

  proc fileItemCanExpand(item: WorkspaceFileItem): bool = item.isDirectory

  proc joinKey(keyPath: openArray[string]): string = keyPath.join($KeySeparator)

  proc splitKey(key: string): seq[string] = key.split(KeySeparator)

  proc listingItems(parentPath: string, listing: vfs.DirectoryListing): seq[WorkspaceFileItem] =
    ## Directories first, then files, both sorted by name. Names are unique among siblings.
    var folders = listing.folders
    var files = listing.files
    folders.sort(system.cmp[string])
    files.sort(system.cmp[string])
    var seen = initHashSet[string]()
    for name in folders:
      if not seen.containsOrIncl(name):
        result.add WorkspaceFileItem(name: name, path: parentPath // name, isDirectory: true)
    for name in files:
      if not seen.containsOrIncl(name):
        result.add WorkspaceFileItem(name: name, path: parentPath // name)

  proc buildListedTree(items: seq[WorkspaceFileItem], old: ItemTree[WorkspaceFileItem]): ItemTree[WorkspaceFileItem] =
    ## Tree for a listing. Subtrees which were loaded below directories of the same name in `old` are kept.
    var oldDirs = initTable[string, int]()
    if not old.isNil:
      for i in 0 ..< old.len:
        if old[i].isDirectory and old.hasChild(i):
          oldDirs[old[i].name] = i
    var builder = TreeBuilder[WorkspaceFileItem]()
    for item in items:
      let index = builder.add item
      if item.isDirectory and item.name in oldDirs:
        builder.addChild(index, old.child(oldDirs[item.name]))
    return builder.build()

  proc itemAtKeyPath(tree: ItemTree[WorkspaceFileItem], keyPath: seq[string]): Option[tuple[path: seq[int], item: WorkspaceFileItem]] =
    if tree.isNil or keyPath.len == 0:
      return
    let found = tree.findKeyPath(fileItemKey, keyPath)
    if found.isNone:
      return
    let path = found.get
    let owner = tree.subtreeAt(path[0..^2])
    if owner.isNil:
      return
    return some((path: path, item: owner[path[^1]]))

  # The VFS has no move operation, so drag and drop only works for entries on the local disk.
  proc localNativePath(vfs: VFS, path: string): string =
    ## Returns the native path of `path`, or "" if it is not on the local disk.
    let (pathVfs, relativePath) = vfs.getVFS(path)
    if pathVfs != vfs.getVFS("local://").vfs:
      return ""
    relativePath.normalizeNativePath

  proc comparableNativePath(path: string): string =
    result = path
    when defined(windows):
      result = result.toLowerAscii

  proc comparableAbsolutePath(path: string): string =
    try:
      return comparableNativePath(path.absolutePath.normalizeNativePath)
    except CatchableError:
      return comparableNativePath(path.normalizeNativePath)

  func isUnder(key, prefix: string): bool =
    key.len > prefix.len and key.startsWith(prefix) and key[prefix.len] == KeySeparator

  proc isLoadedKey(view: FileExplorerView, key: string): bool =
    if key in view.loaded:
      return true
    for s in view.spliced:
      if key.isUnder(s):
        return true
    return false

  proc workspaceFolderIndex(view: FileExplorerView, path: string): int =
    ## Index of the root item of `workspace.fileTree` which is the directory `path`, or -1.
    if view.workspace == nil or view.workspace.fileTree.isNone:
      return -1
    let native = localNativePath(view.vfs, path)
    if native.len == 0:
      return -1
    let key = comparableAbsolutePath(native)
    let tree = view.workspace.fileTree.get
    for i in 0 ..< tree.len:
      if comparableAbsolutePath(tree[i].path) == key:
        return i
    return -1

  proc insideWorkspace(view: FileExplorerView, nativePath: string): bool =
    if view.workspace == nil or nativePath.len == 0:
      return false
    let key = comparableAbsolutePath(nativePath)
    for folder in @[view.workspace.path] & view.workspace.additionalPaths:
      if folder.len == 0:
        continue
      let folderKey = comparableAbsolutePath(folder)
      if key == folderKey or key.startsWith(folderKey & "/"):
        return true
    return false

  proc forgetBelow(view: FileExplorerView, key: string, onlyMissing: bool) =
    ## Drops the state of directories below `key`: all of them, or only those which aren't in the tree anymore.
    for s in [addr view.loaded, addr view.spliced, addr view.failed, addr view.pending]:
      var gone: seq[string]
      for k in s[]:
        if k.isUnder(key) and (not onlyMissing or
            view.vfsTree.findKeyPath(fileItemKey, splitKey(k)).isNone):
          gone.add k
      for k in gone:
        s[].excl k

  proc applySplice(view: FileExplorerView, keyPath: seq[string]) =
    ## Makes the directory at `keyPath` share the subtree of the workspace folder it is. Mutation, apply only
    ## through `requestTreeMutation`.
    let key = joinKey(keyPath)
    view.pending.excl key
    view.markDirty()
    let found = view.vfsTree.itemAtKeyPath(keyPath)
    if found.isNone:
      return
    let (path, item) = found.get
    let index = view.workspaceFolderIndex(item.path)
    if index < 0:
      # The folder isn't part of the workspace anymore, it is listed normally when it is expanded again.
      if key in view.spliced:
        view.vfsTree.removeChild(path)
        view.loaded.excl key
        view.spliced.excl key
        view.forgetBelow(key, onlyMissing = false)
      return
    let sub = view.workspace.fileTree.get.child(index)
    if sub.isNil:
      view.vfsTree.removeChild(path)
    else:
      view.vfsTree.setChild(path, sub)
    view.loaded.incl key
    view.spliced.incl key
    view.failed.excl key
    view.forgetBelow(key, onlyMissing = false)

  proc applyListing(view: FileExplorerView, keyPath: seq[string], items: seq[WorkspaceFileItem], error: string) =
    ## Puts a listing into the tree. Mutation, apply only through `requestTreeMutation`.
    let key = joinKey(keyPath)
    view.pending.excl key
    view.markDirty()
    if error.len > 0:
      log lvlError, "Failed to list '", key.replace($KeySeparator, "/"), "': ", error
      view.failed.incl key
      return
    let found = view.vfsTree.itemAtKeyPath(keyPath)
    if found.isNone:
      return # The tree changed while the listing was in flight
    let path = found.get.path
    if items.len == 0:
      view.vfsTree.removeChild(path)
    else:
      view.vfsTree.setChild(path, buildListedTree(items, view.vfsTree.subtreeAt(path)))
    view.loaded.incl key
    view.spliced.excl key
    view.failed.excl key
    view.forgetBelow(key, onlyMissing = true)

  proc requestListing(view: FileExplorerView, keyPath: seq[string], path: string) =
    ## Lists the directory `path` which is at `keyPath` in the VFS tree (or splices the workspace subtree)
    ## and replaces its children, also if it was loaded before.
    let key = joinKey(keyPath)
    if key in view.pending:
      return
    view.pending.incl key
    view.failed.excl key
    view.markDirty()
    if view.workspaceFolderIndex(path) >= 0:
      requestTreeMutation(proc() {.gcsafe, raises: [].} = view.applySplice(keyPath))
      return

    proc load() {.async: (raises: []).} =
      var items: seq[WorkspaceFileItem]
      var error = ""
      try:
        let listing = await view.vfs.getDirectoryListing(path)
        items = listingItems(path, listing)
      except CatchableError as e:
        error = if e.msg.len > 0: e.msg else: "unknown error"
      requestTreeMutation(proc() {.gcsafe, raises: [].} = view.applyListing(keyPath, items, error))
    asyncSpawn load()

  proc requestRootListing(view: FileExplorerView) =
    if view.vfsRootPending:
      return
    view.vfsRootPending = true
    proc load() {.async: (raises: []).} =
      let listing = await view.vfs.getDirectoryListing("")
      let items = listingItems("", listing)
      requestTreeMutation(proc() {.gcsafe, raises: [].} =
        view.vfsRootPending = false
        # The root items can't be replaced in place, so the tree is rebuilt. Loaded subtrees are kept.
        view.vfsTree = buildListedTree(items, view.vfsTree)
        view.trees[VirtualFileSystemRoot].setTree(view.vfsTree)
        view.markDirty())
    asyncSpawn load()

  proc ensureVfsTree(view: FileExplorerView) =
    if not view.vfsTree.isNil:
      return
    view.vfsTree = newTree[WorkspaceFileItem](@[])
    view.trees[VirtualFileSystemRoot].setTree(view.vfsTree)
    view.requestRootListing()

  proc reloadDirectory(view: FileExplorerView, keyPath: seq[string]) =
    ## Lists a directory again if it was loaded.
    let key = joinKey(keyPath)
    if keyPath.len == 0 or not (key in view.loaded or key in view.failed):
      return
    let found = view.vfsTree.itemAtKeyPath(keyPath)
    if found.isSome:
      view.requestListing(keyPath, found.get.item.path)

  proc refreshVfs(view: FileExplorerView) =
    ## Lists the root and every loaded directory which is still in the tree again. Spliced directories are
    ## spliced again, and the workspace is rescanned so they get up to date.
    if view.vfsTree.isNil:
      view.ensureVfsTree()
      return
    view.requestRootListing()
    var keys: seq[string]
    for key in view.loaded:
      keys.add key
    for key in view.failed:
      if key notin view.loaded:
        keys.add key
    keys.sort(proc(a, b: string): int = cmp(a.count(KeySeparator), b.count(KeySeparator)))
    var anySpliced = false
    for key in keys:
      anySpliced = anySpliced or key in view.spliced
      view.reloadDirectory(splitKey(key))
    if anySpliced and view.workspace != nil:
      view.workspace.recomputeFileCache()

  proc vfsExpansionChanged(view: FileExplorerView, item: WorkspaceFileItem, keyPath: seq[string], expanded: bool) =
    if not expanded or not item.isDirectory:
      return
    let key = joinKey(keyPath)
    if view.isLoadedKey(key) or key in view.pending:
      return
    view.requestListing(keyPath, item.path)

  proc syncWorkspaceTree(view: FileExplorerView) =
    let tree = if view.workspace != nil and view.workspace.fileTree.isSome:
      view.workspace.fileTree.get
    else:
      newTree[WorkspaceFileItem](@[])
    view.trees[WorkspaceRoot].setTree(tree)
    view.markDirty()

  proc workspaceScanned(view: FileExplorerView) =
    view.syncWorkspaceTree()
    var keys: seq[string]
    for key in view.spliced:
      keys.add key
    for key in keys:
      let keyPath = splitKey(key)
      requestTreeMutation(proc() {.gcsafe, raises: [].} = view.applySplice(keyPath))

  proc selectRoot(view: FileExplorerView, root: FileExplorerRoot) =
    if view.root == root:
      return
    view.root = root
    if root == VirtualFileSystemRoot:
      view.ensureVfsTree()
    view.markDirty()

  proc setShowHidden(view: FileExplorerView, show: bool) =
    if view.workspace == nil or view.workspace.showHidden == show:
      return
    view.workspace.showHidden = show
    view.workspace.recomputeFileCache()
    view.markDirty()

  proc fileExplorerRefresh(view: FileExplorerView) {.gcsafe, raises: [].} =
    try:
      case view.root
      of VirtualFileSystemRoot:
        view.refreshVfs()
      of WorkspaceRoot:
        if view.workspace != nil:
          view.workspace.recomputeFileCache()
      view.markDirty()
    except CatchableError:
      log lvlError, "Failed to refresh file explorer"

  proc absoluteNativePath(path: string): string =
    try:
      return path.absolutePath.normalizeNativePath
    except CatchableError:
      return path.normalizeNativePath

  proc workspaceKeyPath(view: FileExplorerView, path: string): seq[string] =
    ## Key path of the file in `workspace.fileTree`, empty if it isn't inside one of the workspace folders.
    if view.workspace == nil or view.workspace.fileTree.isNone:
      return
    let native = localNativePath(view.vfs, path)
    if native.len == 0:
      return
    let file = absoluteNativePath(native)
    let tree = view.workspace.fileTree.get
    for i in 0 ..< tree.len:
      let folder = absoluteNativePath(tree[i].path)
      if file.len > folder.len and file[folder.len] == '/' and
          comparableNativePath(file[0 ..< folder.len]) == comparableNativePath(folder):
        return @[tree[i].name] & file[folder.len + 1 .. ^1].split('/')

  proc vfsKeyPath(view: FileExplorerView, path: string): seq[string] =
    ## Key path of the file below the top level entry of the VFS tree which is the longest prefix of the path.
    for candidate in [path, view.vfs.normalize(path)]:
      var bestLen = -1
      var best = -1
      for i in 0 ..< view.vfsTree.len:
        let prefix = view.vfsTree[i].path
        if prefix.len > bestLen and candidate.startsWith(prefix) and
            (candidate.len == prefix.len or prefix.endsWith("/") or candidate[prefix.len] == '/'):
          best = i
          bestLen = prefix.len
      if best >= 0:
        let rest = candidate[bestLen .. ^1].strip(chars = {'/'}, trailing = false)
        return @[view.vfsTree[best].name] & (if rest.len > 0: rest.split('/') else: @[])

  proc processReveal(view: FileExplorerView) =
    ## Expands the pending file and scrolls it into view. Waits for the tree it needs to be loaded.
    let path = view.pendingRevealPath
    if path.len == 0:
      return
    case view.root
    of WorkspaceRoot:
      if view.workspace != nil and view.workspace.fileTree.isNone:
        return
      let keyPath = view.workspaceKeyPath(path)
      if keyPath.len > 0:
        view.pendingRevealPath = ""
        view.trees[WorkspaceRoot].reveal(keyPath)
      else:
        view.selectRoot(VirtualFileSystemRoot)
    of VirtualFileSystemRoot:
      view.ensureVfsTree()
      if view.vfsRootPending:
        return
      view.pendingRevealPath = ""
      let keyPath = view.vfsKeyPath(path)
      if keyPath.len > 0:
        view.trees[VirtualFileSystemRoot].reveal(keyPath)
    view.markDirty()

  proc activeFilePath(): string =
    ## File of the active view if it's a document editor, otherwise of the previous view.
    let layout = getServiceChecked(LayoutService)
    for view in [layout.tryGetCurrentView(), layout.tryGetPreviousView()]:
      if view.isSome and view.get of EditorView:
        let document = view.get.EditorView.document
        if document != nil and document.filename.len > 0:
          return document.filename

  proc revealActiveFile(view: FileExplorerView) =
    view.pendingRevealPath = activeFilePath()
    view.processReveal()

  proc closeFileExplorer(view: FileExplorerView) =
    ## Stops listening to workspace scans and tree changes.
    if view.workspace != nil:
      view.workspace.onCachedFilesUpdated.unsubscribe(view.scanListener)
    for tree in view.trees:
      if tree != nil:
        tree.close()

  proc getFileExplorerView(): FileExplorerView =
    {.gcsafe.}:
      if gFileExplorerView.isNil:
        raise newException(ValueError, "File explorer view not initialized")
      gFileExplorerView

  proc canMoveEntry(view: FileExplorerView, dragged: FileExplorerDragUserData, target: WorkspaceFileItem): bool =
    if dragged == nil or not target.isDirectory or dragged.isRoot or dragged.item.path.endsWith("://"):
      return false
    let source = localNativePath(view.vfs, dragged.item.path)
    let sourceParent = localNativePath(view.vfs, parentDirectory(dragged.item.path))
    let targetDir = localNativePath(view.vfs, target.path)
    if source.len == 0 or sourceParent.len == 0 or targetDir.len == 0:
      return false

    let sourceKey = comparableNativePath(source)
    let targetKey = comparableNativePath(targetDir)
    if targetKey == sourceKey or targetKey.startsWith(sourceKey & "/"):
      return false
    if targetKey == comparableNativePath(sourceParent):
      return false
    let destination = targetDir / dragged.item.name
    return not fileExists(destination) and not dirExists(destination)

  proc moveEntry(view: FileExplorerView, dragged: FileExplorerDragUserData, target: WorkspaceFileItem,
      targetKeyPath: seq[string]): bool =
    if not view.canMoveEntry(dragged, target):
      return false
    let source = localNativePath(view.vfs, dragged.item.path)
    let destination = localNativePath(view.vfs, target.path) / dragged.item.name
    try:
      if dragged.item.isDirectory:
        moveDir(source, destination)
      else:
        moveFile(source, destination)
    except CatchableError as e:
      log lvlError, "Failed to move '", source, "' to '", destination, "': ", e.msg
      return false

    if view.root == VirtualFileSystemRoot and dragged.keyPath.len > 1:
      view.reloadDirectory(dragged.keyPath[0..^2])
      view.reloadDirectory(targetKeyPath)
    # The scanned workspace tree (shown directly, or spliced into the VFS tree) is only updated by a rescan.
    if view.insideWorkspace(source) or view.insideWorkspace(destination):
      view.workspace.recomputeFileCache()
    return true

  proc buildFileExplorerDragTooltip(
      b: var UiBuilder, userData: UiDragUserData, canDrop: bool) {.nimcall, raises: [].} =
    if userData == nil or not (userData of FileExplorerDragUserData):
      return
    let dragged = FileExplorerDragUserData(userData).item
    discard b.fit().fillBackground().styleIndex(UiStyleIndexTooltip)
      .backendBorderWidth(1, 0).backendPaddingX(6, 1).backendPaddingY(4, 0)
    discard b.textStyleIndex(int(UiStyleIndexDefaultText)).fit()
      .text(dragged.name & (if canDrop: " - move here" else: " - cannot move here"))

  proc rowCountText(view: FileExplorerView, root: FileExplorerRoot, item: WorkspaceFileItem,
      row: TreeViewRow): string =
    if not item.isDirectory:
      return ""
    if view != nil and root == VirtualFileSystemRoot:
      if row.key in view.pending:
        return "..."
      if row.key in view.failed:
        return "failed"
      if not view.isLoadedKey(row.key):
        return ""
    if row.cursor == nil:
      return "0"
    return $row.cursor.childCount()

  proc renderFileExplorerRow(b: var UiBuilder, view: FileExplorerView, root: FileExplorerRoot,
      item: WorkspaceFileItem, row: TreeViewRow) {.gcsafe, raises: [].} =
    try:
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
          let icon = fileIcon(item.name, item.isDirectory)
          let tint = fileIconColor(icon,
            b.themeTextStyle(UiStyleIndexMutedText).textColor)
          if terminal:
            discard b.text(if item.isDirectory: "📁" else: "📄")
          else:
            b.node:
              discard b.position(0, floor((rowHeight - 14.0'f32) * 0.5'f32))
              if not b.svg(icon, 14, 14, tint, pixelSnap = true):
                discard b.text(if item.isDirectory: "📁" else: "📄")
        b.node:
          discard b.fillX().textStyleIndex(int(UiStyleIndexDefaultText))
          if terminal:
            discard b.fitY()
          else:
            discard b.height(rowHeight).textLayout(layout)
          discard b.text(item.name)
          let namePositions = row.matchPositions(FieldName)
          if namePositions.len > 0 and b.measureStyledText != nil:
            discard b.textRuns(matchRuns(item.name, namePositions, b.themeStyle(UiStyleIndexAccent)[].fillColor))

          if view != nil:
            # OS file drops are left to the app's file drop handling, so they are not consumed here.
            if b.beginDrop() and not b.isExternalDrag():
              let userData = b.dragData.userData
              let canDrop = userData != nil and userData of FileExplorerDragUserData and
                view.canMoveEntry(FileExplorerDragUserData(userData), item)
              if canDrop:
                discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
              if b.endDrop(canDrop) and
                  view.moveEntry(FileExplorerDragUserData(userData), item, splitKey(row.key)):
                discard b.requestTreeTableExpand(row.cursor)

            let (_, began) = b.beginDrag()
            if began:
              b.setDragData(FileExplorerDragUserData(item: item, keyPath: splitKey(row.key),
                isRoot: row.depth == 0))
              b.setDragUiCallback(buildFileExplorerDragTooltip)
      b.node:
        discard b.fit().textStyleIndex(int(UiStyleIndexSmallText))
          .text(view.rowCountText(root, item, row))

      discard b.fitY(false).height(ceil(b.currentNode.size.y))

      if clicked:
        if not item.isDirectory:
          discard getServiceChecked(LayoutService).openFile(item.path)
        else:
          # The pending toggle is a single slot, so a chevron click doesn't toggle twice.
          discard b.requestTreeTableToggle(row.cursor)
    except:
      discard

  proc fileItemText(item: WorkspaceFileItem): string = item.name

  proc newExplorerTree(view: FileExplorerView, root: FileExplorerRoot): TreeView[WorkspaceFileItem] =
    let tree = newTreeView[WorkspaceFileItem]("file-explorer-tree-" & $root,
      proc(b: var UiBuilder, item: WorkspaceFileItem, row: TreeViewRow) {.gcsafe, raises: [].} =
        renderFileExplorerRow(b, view, root, item, row),
      fileItemKey, fileItemCanExpand)
    result = tree
    tree.setMatcher(fuzzyMatcher[WorkspaceFileItem](
      [FuzzyField[WorkspaceFileItem](id: FieldName, text: fileItemText, weight: 1.0)]))
    tree.searchHint = "Search files..."
    tree.options.columns = @[tableColumnFill(), tableColumnFit()]
    tree.options.showIndentationLines = true
    tree.options.highlightHoveredRow = true
    tree.options.expandCollapseButtons = false
    tree.setFilterOptions(FilterOptions(scope: AllNodes, display: WithParents, sort: PerNodeSort, trackBest: 3))
    tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()
    if root == VirtualFileSystemRoot:
      tree.onExpansionChanged = proc(item: WorkspaceFileItem, keyPath: seq[string], expanded: bool) {.gcsafe, raises: [].} =
        view.vfsExpansionChanged(item, keyPath, expanded)

  proc renderFileExplorerNui(
      self: FileExplorerView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      self.processReveal()
      let dirty = self.dirty
      self.resetDirty()
      # A focused search field gets its text input without any mouse event, which would keep the cache.
      let searching = nui.focusedNode != noneNodeId()

      nui.viewPanel("file-explorer", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4, cacheSubtree: true, cacheDirty: dirty or searching)
            .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText))
            .text("File Explorer")
      do:
        if nui.smallIconButton("Show active file", ExplorerLocateIcon, "◎"):
          self.revealActiveFile()
        if self.workspace != nil:
          let hiddenLabel = if self.workspace.showHidden: "Hide ignored files" else: "Show ignored files"
          if nui.smallIconButton(hiddenLabel, ExplorerHiddenIcon, "H"):
            self.setShowHidden(not self.workspace.showHidden)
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
          if self.root == WorkspaceRoot and self.workspace == nil:
            nui.node:
              discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText))
                .text("No workspace")
          elif self.root == WorkspaceRoot and self.workspace.fileTree.isNone:
            nui.node:
              discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText))
                .text("Scanning workspace...")
          else:
            nui.build(self.trees[self.root])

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
    if view.workspace != nil:
      result["showHidden"] = %view.workspace.showHidden
    for root in FileExplorerRoot:
      result[$root] = view.trees[root].table.saveTreeExpansion()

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
        view.trees[root].table.restoreExpansionState(expansions[root])
      view.selectRoot(selected)
      if data.hasKey("showHidden") and data["showHidden"].kind == JBool:
        view.setShowHidden(data["showHidden"].getBool())
      view.markDirty()
    except CatchableError as e:
      log lvlError, "Failed to restore file explorer session: ", e.msg

  proc newFileExplorerView(workspace: Workspace, vfs: VFS): FileExplorerView =
    let view = FileExplorerView(workspace: workspace, vfs: vfs)
    result = view
    for root in FileExplorerRoot:
      view.trees[root] = view.newExplorerTree(root)
    view.renderNuiImpl = proc(
        view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderFileExplorerNui(view.FileExplorerView, nui)
    view.getEventHandlersImpl = proc(
        self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      let explorer = self.FileExplorerView
      let focused = getServiceChecked(PlatformService).platform.nui.focusedNode
      explorer.trees[explorer.root].getEventHandlers(focused)
    view.kindImpl = proc(self: View): string = kind(self.FileExplorerView)
    view.descImpl = proc(self: View): string = desc(self.FileExplorerView)
    view.displayImpl = proc(self: View): string = display(self.FileExplorerView)
    view.copyImpl = proc(self: View): View = copy(self.FileExplorerView)
    view.saveLayoutImpl = proc(
        self: View, discardedViews: HashSet[Id]): JsonNode =
      saveLayout(self.FileExplorerView, discardedViews)
    view.saveStateImpl = proc(self: View): JsonNode =
      saveState(self.FileExplorerView)
    if workspace != nil:
      view.scanListener = workspace.onCachedFilesUpdated.subscribe(
        proc() {.gcsafe, raises: [].} = view.workspaceScanned())
    view.syncWorkspaceTree()

  proc fileExplorerToggle(view: FileExplorerView) {.gcsafe, raises: [].} =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      if view.root == VirtualFileSystemRoot:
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
