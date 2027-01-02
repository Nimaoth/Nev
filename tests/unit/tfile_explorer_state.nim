discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib --threads:on --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

include ../../modules/file_explorer
import std/[unittest, options]
import nimsumtree/arc
import nuigi
import nuigi/core/vecmath as nuiMath
import vfs_local

type Item = WorkspaceFileItem

var fakeListings: Table[string, vfs.DirectoryListing]
var fakeListCalls: seq[string]

proc fakeListing(self: Arc[VFS2], path: string): Future[vfs.DirectoryListing] {.nimcall, async: (raises: []).} =
  {.cast(gcsafe).}:
    fakeListCalls.add path
    return fakeListings.getOrDefault(path)

proc newFakeVfs(): VFS =
  result = newVFS()
  result.getMutUnsafe.getDirectoryListingImpl = fakeListing

proc resetFakeVfs() =
  fakeListCalls.setLen(0)
  fakeListings = initTable[string, vfs.DirectoryListing]()
  fakeListings[""] = vfs.DirectoryListing(folders: @["beta", "alpha"], files: @["readme.md"])
  fakeListings["alpha"] = vfs.DirectoryListing(folders: @["inner"], files: @["a.txt"])
  fakeListings["alpha/inner"] = vfs.DirectoryListing(files: @["deep.nim"])

proc measureExplorerText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.len.float32 * 8, 20)

proc nameCellIndex(builder: UiBuilder, name: string): int =
  for i in 0 ..< builder.frame.nodes.len:
    if builder.nodeText(i).text == name.uiString:
      return i
  raise newException(ValueError, "No row named " & name)

proc hasRow(builder: UiBuilder, name: string): bool =
  for i in 0 ..< builder.frame.nodes.len:
    if builder.nodeText(i).text == name.uiString:
      return true

proc explorerFrame(builder: var UiBuilder, tree: TreeView[Item], input = UiInputSnapshot()) =
  discard builder.beginUiFrame(800, 600, input)
  builder.layoutVertical("tree"):
    discard builder.fillX().fillY()
    builder.build(tree)
  builder.endUiFrame(buildMeshRenderCommands = false)

proc pump(done: proc(): bool, builder: ptr UiBuilder = nil, tree: TreeView[Item] = nil): bool =
  ## Runs the event loop (and optionally frames, which drive the expansion bookkeeping) until `done`.
  var tries = 0
  while not done() and tries < 3000:
    waitFor sleepAsync(1.milliseconds)
    if builder != nil:
      builder[].explorerFrame(tree)
    inc tries
  return done()

proc settle(tree: TreeView[Item]) =
  check pump(proc(): bool = not tree.isFiltering)

proc settle(view: FileExplorerView) =
  for tree in view.trees:
    tree.settle()

# Views listen to every tree mutation, so the ones of finished tests are closed.
var created: seq[FileExplorerView]

proc track(view: FileExplorerView): FileExplorerView =
  created.add view
  return view

proc closeAll() =
  for view in created:
    view.closeFileExplorer()
  created.setLen(0)
  discard pump(proc(): bool = searchesInFlight() == 0)

proc expandKey(tree: TreeView[Item], key: string) =
  for cursor in tree.table.renderedCursors:
    if cursor.cursorKey() == joinKey(key.split('/')):
      tree.table.expandNode(cursor)
      return
  raise newException(ValueError, "No rendered row " & key)

proc entryNames(tree: TreeView[Item]): seq[string] =
  for entry in tree.view:
    result.add entry.item.name

proc collapseAll(tree: TreeView[Item]) =
  var table = tree.table
  table.collapseAll()

proc localVfs(): VFS =
  let local = newVFSLocal()
  result = newVFS()
  result.mount("", newVFSLink(local, ""))
  result.mount("local://", local)

proc dirItem(path: string): Item =
  let path = path.replace('\\', '/')
  Item(name: path.splitPath.tail, path: path, isDirectory: true)

proc fileItem(path: string): Item =
  let path = path.replace('\\', '/')
  Item(name: path.splitPath.tail, path: path)

proc buildDiskTree(base: string): ItemTree[Item] =
  ## base > (dst, src > a.txt), shaped like a scanned workspace folder.
  var src = TreeBuilder[Item]()
  src.add fileItem(base / "src" / "a.txt")
  var children = TreeBuilder[Item]()
  children.add dirItem(base / "dst")
  let srcIndex = children.add dirItem(base / "src")
  children.addChild(srcIndex, src.build())
  var root = TreeBuilder[Item]()
  let baseIndex = root.add dirItem(base)
  root.addChild(baseIndex, children.build())
  root.build()

proc workspaceTree(): ItemTree[Item] =
  var src = TreeBuilder[Item]()
  src.add Item(name: "needle.nim", path: "proj/src/needle.nim")
  var children = TreeBuilder[Item]()
  let srcIndex = children.add Item(name: "src", path: "proj/src", isDirectory: true)
  children.add Item(name: "readme.md", path: "proj/readme.md")
  children.addChild(srcIndex, src.build())
  var root = TreeBuilder[Item]()
  let projIndex = root.add Item(name: "proj", path: "proj", isDirectory: true)
  root.addChild(projIndex, children.build())
  root.build()

suite "File explorer":
  setup:
    resetFakeVfs()

  teardown:
    closeAll()

  test "dragging a folder row onto another folder row moves it":
    let view = track newFileExplorerView(nil, localVfs())
    let base = getTempDir().normalizeNativePath // "nev-file-explorer-drag"
    removeDir(base)
    defer: removeDir(base)
    createDir(base / "src")
    createDir(base / "dst")
    writeFile(base / "src" / "a.txt", "a")

    let tree = view.trees[WorkspaceRoot]
    tree.setTree(buildDiskTree(base))
    tree.settle()
    tree.expandAll()
    var builder = newBuilder(measureExplorerText)
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    let srcPos = builder.absoluteNodePos(builder.nameCellIndex("src")) + nuiMath.vec2(2, 2)
    let dstPos = builder.absoluteNodePos(builder.nameCellIndex("dst")) + nuiMath.vec2(2, 2)
    builder.explorerFrame(tree, UiInputSnapshot(mouse: dstPos, externalDragActive: true))
    builder.explorerFrame(tree, UiInputSnapshot(mouse: dstPos, externalDragActive: true,
      externalDropped: true, droppedFiles: @[base / "outside.txt"]))
    check not builder.externalDropConsumed
    builder.explorerFrame(tree, UiInputSnapshot(mouse: srcPos,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    builder.explorerFrame(tree, UiInputSnapshot(mouse: dstPos,
      mouseDelta: dstPos - srcPos, mouseDown: {MouseLeft}))
    check builder.dragData.userData of FileExplorerDragUserData
    check FileExplorerDragUserData(builder.dragData.userData).keyPath == @[base.splitPath.tail, "src"]
    builder.explorerFrame(tree, UiInputSnapshot(mouse: dstPos,
      mouseReleased: {MouseLeft}))
    check dirExists(base / "dst" / "src")
    check fileExists(base / "dst" / "src" / "a.txt")
    check not dirExists(base / "src")

  test "drag move relocates a local entry and rejects invalid drops":
    let view = track newFileExplorerView(nil, localVfs())
    let base = getTempDir().normalizeNativePath // "nev-file-explorer-dnd"
    removeDir(base)
    defer: removeDir(base)
    createDir(base / "src" / "sub")
    createDir(base / "dst")
    writeFile(base / "src" / "a.txt", "a")
    writeFile(base / "src" / "b.txt", "b")
    writeFile(base / "dst" / "b.txt", "taken")

    let dst = dirItem(base / "dst")
    let src = dirItem(base / "src")
    let sub = dirItem(base / "src" / "sub")
    let a = fileItem(base / "src" / "a.txt")
    let b = fileItem(base / "src" / "b.txt")
    proc drag(item: Item, isRoot = false): FileExplorerDragUserData =
      FileExplorerDragUserData(item: item, keyPath: @["base", item.name], isRoot: isRoot)
    check not view.canMoveEntry(drag(a), src)     # already in the target's parent
    check not view.canMoveEntry(drag(src), sub)   # folder into its own descendant
    check not view.canMoveEntry(drag(a), b)       # file is not a valid target
    check not view.canMoveEntry(drag(b), dst)     # name collision
    check not view.canMoveEntry(drag(src, isRoot = true), dst) # top level entries stay
    check view.canMoveEntry(drag(a), dst)
    check view.moveEntry(drag(a), dst, @["base", "dst"])
    check fileExists(base / "dst" / "a.txt")
    check not fileExists(base / "src" / "a.txt")

  test "expanding a directory of the VFS root lists it lazily":
    let view = track newFileExplorerView(nil, newFakeVfs())
    view.selectRoot(VirtualFileSystemRoot)
    let tree = view.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = view.vfsTree.len == 3)
    tree.settle()
    builder.explorerFrame(tree)
    # Directories first, then files, each sorted
    check view.vfsTree[0].name == "alpha" and view.vfsTree[1].name == "beta" and view.vfsTree[2].name == "readme.md"
    check not view.vfsTree.hasChild(0)
    check builder.hasRow("alpha") and not builder.hasRow("a.txt")
    check fakeListCalls == @[""]

    tree.expandKey("alpha")
    check pump(proc(): bool = joinKey(["alpha"]) in view.loaded and view.pending.len == 0)
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    check builder.hasRow("a.txt") and builder.hasRow("inner")
    check view.vfsTree.child(0)[0].name == "inner" # directory before file

    tree.collapseAll()
    tree.expandKey("alpha")
    check fakeListCalls == @["", "alpha"]

  test "an empty listing stays loaded and a listing for a vanished directory is dropped":
    fakeListings["alpha"] = vfs.DirectoryListing()
    let view = track newFileExplorerView(nil, newFakeVfs())
    view.selectRoot(VirtualFileSystemRoot)
    let tree = view.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = view.vfsTree.len == 3)
    tree.settle()
    builder.explorerFrame(tree)
    tree.expandKey("alpha")
    check pump(proc(): bool = joinKey(["alpha"]) in view.loaded)
    check not view.vfsTree.hasChild(0)

    tree.settle()
    builder.explorerFrame(tree)
    fakeListCalls.setLen(0)
    tree.collapseAll()
    tree.expandKey("alpha")
    check fakeListCalls.len == 0

    # The key path of a listing which was in flight doesn't resolve anymore when it arrives
    view.pending.incl "gone"
    requestTreeMutation(proc() {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        view.applyListing(@["gone"], @[Item(name: "x", path: "gone/x")], ""))
    check view.pending.len == 0
    check view.vfsTree.totalLen == 3 and joinKey(["gone"]) notin view.loaded

  test "expansion survives a reload and nested directories are listed again":
    let view = track newFileExplorerView(nil, newFakeVfs())
    view.selectRoot(VirtualFileSystemRoot)
    let tree = view.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = view.vfsTree.len == 3)
    tree.settle()
    builder.explorerFrame(tree)
    tree.expandKey("alpha")
    check pump(proc(): bool = joinKey(["alpha"]) in view.loaded, builder.addr, tree)
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    tree.expandKey("alpha/inner")
    check pump(proc(): bool = joinKey(["alpha", "inner"]) in view.loaded, builder.addr, tree)
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    check builder.hasRow("deep.nim")

    fakeListCalls.setLen(0)
    fakeListings["alpha"].files.add "new.txt"
    fakeListings["alpha/inner"].files.add "deeper.nim"
    view.fileExplorerRefresh()
    check pump(proc(): bool = fakeListCalls.len == 3 and view.pending.len == 0 and not view.vfsRootPending,
      builder.addr, tree)
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    check builder.hasRow("new.txt") and builder.hasRow("deeper.nim") and builder.hasRow("deep.nim")
    check view.loaded.len == 2
    check view.vfsTree.subtreeAt([0]).len == 3

  test "search finds items in an expanded lazy directory and in a never expanded workspace tree":
    let workspace = Workspace(path: "proj", fileTree: some(workspaceTree()))
    let view = track newFileExplorerView(workspace, newFakeVfs())
    let wsTree = view.trees[WorkspaceRoot]
    wsTree.settle()
    wsTree.search = "needle"
    wsTree.refilter()
    wsTree.settle()
    check "needle.nim" in wsTree.entryNames()
    check "readme.md" notin wsTree.entryNames()
    check wsTree.view.tree.nodeId == workspace.fileTree.get.nodeId # shared, not copied

    view.selectRoot(VirtualFileSystemRoot)
    let tree = view.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = view.vfsTree.len == 3)
    tree.settle()
    builder.explorerFrame(tree)
    check "deep.nim" notin tree.entryNames()
    tree.expandKey("alpha")
    check pump(proc(): bool = joinKey(["alpha"]) in view.loaded, builder.addr, tree)
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    tree.expandKey("alpha/inner")
    check pump(proc(): bool = joinKey(["alpha", "inner"]) in view.loaded, builder.addr, tree)
    tree.settle()
    tree.search = "deep"
    tree.refilter()
    tree.settle()
    check "deep.nim" in tree.entryNames()
    check "a.txt" notin tree.entryNames()

  test "a workspace folder in the VFS shares the workspace subtree and is spliced again after a scan":
    fakeListings[""] = vfs.DirectoryListing(folders: @["proj", "other"])
    fakeListings["other"] = vfs.DirectoryListing(files: @["o.txt"])
    let workspace = Workspace(path: "proj", fileTree: some(workspaceTree()))
    let view = track newFileExplorerView(workspace, newFakeVfs())
    view.selectRoot(VirtualFileSystemRoot)
    let tree = view.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = view.vfsTree.len == 2)
    tree.settle()
    builder.explorerFrame(tree)
    check view.vfsTree[0].name == "other" and view.vfsTree[1].name == "proj"

    tree.expandKey("proj")
    check pump(proc(): bool = joinKey(["proj"]) in view.spliced)
    check "proj" notin fakeListCalls
    check view.vfsTree.child(1).nodeId == workspace.fileTree.get.child(0).nodeId
    check not view.vfsTree.hasChild(0)

    # Directories below a spliced one are part of it and never listed
    tree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    tree.expandKey("proj/src")
    for i in 0 .. 3:
      builder.explorerFrame(tree)
    check fakeListCalls == @[""]
    check builder.hasRow("needle.nim")

    let rescanned = workspaceTree()
    workspace.fileTree = some(rescanned)
    workspace.onCachedFilesUpdated.invoke()
    check pump(proc(): bool = view.vfsTree.child(1).nodeId == rescanned.child(0).nodeId)
    view.trees[WorkspaceRoot].settle()
    check view.trees[WorkspaceRoot].view.tree.nodeId == rescanned.nodeId
    check joinKey(["proj"]) in view.spliced

  test "restored expansions of unloaded directories are loaded through expansion changes":
    let first = track newFileExplorerView(nil, newFakeVfs())
    first.selectRoot(VirtualFileSystemRoot)
    let firstTree = first.trees[VirtualFileSystemRoot]
    var builder = newBuilder(measureExplorerText)
    check pump(proc(): bool = first.vfsTree.len == 3)
    firstTree.settle()
    builder.explorerFrame(firstTree)
    firstTree.expandKey("alpha")
    check pump(proc(): bool = joinKey(["alpha"]) in first.loaded, builder.addr, firstTree)
    firstTree.settle()
    for i in 0 .. 3:
      builder.explorerFrame(firstTree)
    firstTree.expandKey("alpha/inner")
    check pump(proc(): bool = joinKey(["alpha", "inner"]) in first.loaded, builder.addr, firstTree)
    let saved = first.saveFileExplorerSession()
    check saved["root"].getStr() == "VirtualFileSystemRoot"
    check saved["VirtualFileSystemRoot"].len == 2

    fakeListCalls.setLen(0)
    let second = track newFileExplorerView(nil, newFakeVfs())
    second.loadFileExplorerSession(saved)
    check second.root == VirtualFileSystemRoot
    let secondTree = second.trees[VirtualFileSystemRoot]
    var secondBuilder = newBuilder(measureExplorerText)
    check pump(proc(): bool = joinKey(["alpha", "inner"]) in second.loaded, secondBuilder.addr, secondTree)
    secondTree.settle()
    for i in 0 .. 3:
      secondBuilder.explorerFrame(secondTree)
    check secondBuilder.hasRow("deep.nim")
    check fakeListCalls == @["", "alpha", "alpha/inner"]

  test "workspace and VFS roots preserve expansion independently":
    let view = track newFileExplorerView(nil, newFakeVfs())
    let restored = track newFileExplorerView(nil, newFakeVfs())
    for root in FileExplorerRoot:
      view.trees[root].table.restoreExpansionState(@[
        TreeTableExpansionEntry(parentKey: $root, key: "directory-" & $root, index: 0)])
    restored.loadFileExplorerSession(view.saveFileExplorerSession())
    for root in FileExplorerRoot:
      check restored.trees[root].table.expansionState() == view.trees[root].table.expansionState()
