discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib -d:nimAllocStats --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

include ../../modules/builds
import std/unittest

proc buildTreeStore(): ConfigStore =
  result = ConfigStore(settings: newJexObject())
  result.set("builds", %%*{
    "first": {"command": "first", "category": "Nev.Debug"},
    "second": {"command": "second", "category": "Nev.Release"}})

suite "Build tree caching":
  test "unchanged rendering allocates no tree snapshots":
    let store = buildTreeStore()
    let view = BuildsView()
    view.updateBuildTree(store)
    let root = view.treeRoot
    let before = getAllocStats()
    for frame in 0 ..< 1000:
      view.updateBuildTree(store)
    let after = getAllocStats()
    check view.treeRoot == root
    check after == before

  test "unrelated settings and build status do not replace the tree":
    let store = buildTreeStore()
    let view = BuildsView()
    view.updateBuildTree(store)
    let root = view.treeRoot
    store.set("editor.unrelated", %%*true)
    view.states["first"] = BuildState(status: Running)
    view.extraArgs["first"] = "--extra"
    view.updateBuildTree(store)
    check view.treeRoot == root

  test "build edits additions and removals refresh cached rows":
    let store = buildTreeStore()
    let view = BuildsView()
    view.updateBuildTree(store)
    let root = view.treeRoot
    store.set("builds.first.description", %%*"Updated")
    store.set("builds.first.command", %%*"updated-command")
    view.updateBuildTree(store)
    check view.treeRoot != root
    check view.treeRoot.children[0].children[0].children[0].label == "Updated"
    check view.treeRoot.children[0].children[0].children[0].config.command == "updated-command"
    store.set("builds", %%*{"third": {"command": "third", "category": "WebAssembly"}})
    view.updateBuildTree(store)
    check view.treeRoot.children.len == 1
    check view.treeRoot.children[0].label == "WebAssembly"
    check view.treeConfigs.len == 1
    store.set("builds", newJexObject())
    view.updateBuildTree(store)
    check view.treeRoot.children.len == 0
    check view.treeConfigs.len == 0

  test "category icons and pin changes invalidate the snapshot":
    let store = buildTreeStore()
    let view = BuildsView(treeState: newTreeTable(TreeCursor()))
    view.updateBuildTree(store)
    let root = view.treeRoot
    store.set("build-categories", %%*[{"category": "Nev", "icon": "run"}])
    view.updateBuildTree(store)
    check view.treeRoot != root
    check view.treeRoot.children[0].icon == "run"
    let revision = store.revision
    view.togglePinned("first")
    view.updateBuildTree(store)
    check store.revision == revision
    check view.treeRoot.children[0].key == "pinned"
    check view.treeRoot.children[0].children[0].config.name == "first"
    view.togglePinned("first")
    view.updateBuildTree(store)
    check view.treeRoot.children[0].key == "category:Nev"
    view.loadBuildsSession(%*{"pinned": ["second"]})
    view.updateBuildTree(store)
    check view.treeRoot.children[0].key == "pinned"
    check view.treeRoot.children[0].children[0].config.name == "second"

  test "replacing the config store refreshes even at the same revision":
    let store = buildTreeStore()
    let replacement = ConfigStore(settings: newJexObject())
    replacement.set("builds", %%*{"replacement": {"command": "replacement", "category": "Tools"}})
    check store.revision == replacement.revision
    let view = BuildsView()
    view.updateBuildTree(store)
    view.updateBuildTree(replacement)
    check view.treeConfigs[0].name == "replacement"
    check view.treeRoot.children[0].label == "Tools"

suite "Build tree scrolling":
  test "retained cursors navigate snapshots after a rebuild":
    let view = BuildsView(treeState: newTreeTable(TreeCursor()))
    let configs = @[
      BuildConfig(name: "first", category: "Nev", command: "first"),
      BuildConfig(name: "second", category: "Nev", command: "second")]
    view.rebuildTree(configs, initTable[string, string]())
    var original = cursorAt(view.treeRoot.children[0].children[0])
    let cursor = original.clone()
    original = nil
    view.rebuildTree(configs, initTable[string, string]())
    check cursor.enterChild()
    check cursor.cursorKey() == "category:Nev/build:first/details"
    check cursor.exitChild()
    check cursor.moveNext()
    check cursor.cursorKey() == "category:Nev/build:second"
    check cursor.exitChild()
    check cursor.exitChild()
    check cursor.cursorKey() == "builds"

  test "scroll seeks keep distinct rows across frames with nested expansions":
    let view = BuildsView(treeState: newTreeTable(TreeCursor()))
    let configs = @[
      BuildConfig(name: "first", category: "Nev.Debug", command: "first"),
      BuildConfig(name: "second", category: "Nev.Debug", command: "second"),
      BuildConfig(name: "wasm", category: "WebAssembly", command: "wasm")]
    view.rebuildTree(configs, initTable[string, string]())
    let root = view.treeRoot
    let category = root.children[0]
    let nested = category.children[0]
    let build = nested.children[0]
    view.treeState.cursor = cursorAt(root)
    view.treeState.expandNode(cursorAt(category))
    view.treeState.expandNode(cursorAt(nested))
    view.treeState.expandNode(cursorAt(build))
    view.treeState.expandNode(cursorAt(root.children[1]))
    let expected = @[
      "category:Nev", "category:Nev:Debug",
      "category:Nev:Debug/build:first", "category:Nev:Debug/build:first/details",
      "category:Nev:Debug/build:second", "category:WebAssembly",
      "category:WebAssembly/build:wasm"]
    for frame in 0 ..< 3:
      # Only the details row was visible; its retained ancestor chain must refresh.
      view.treeState.renderedCursors = @[
        TreeCursor(cursorAt(view.treeRoot.children[0].children[0].children[0].children[0]))]
      view.rebuildTree(configs, initTable[string, string]())
      view.treeState.cursor = cursorAt(view.treeRoot)
      view.treeState.refreshRenderedNode(view.treeState.cursor)
      view.treeState.refreshRenderedNodes(rootAlreadyRefreshed = true)
      for index, key in expected:
        view.treeState.walkIndex = 0
        check view.treeState.seek(index + 1)
        check view.treeState.walkCursor.cursorKey() == key

proc exerciseSnapshotRebuilds(count: int) =
  let view = BuildsView()
  let configs = @[
    BuildConfig(name: "first", category: "Nev.Debug", command: "first"),
    BuildConfig(name: "second", category: "Nev.Release", command: "second")]
  view.rebuildTree(configs, initTable[string, string]())
  var retained = cursorAt(view.treeRoot.children[0].children[0].children[0]).clone()
  for frame in 0 ..< count:
    view.rebuildTree(configs, initTable[string, string]())
  doAssert retained.exitChild()
  doAssert retained.exitChild()
  doAssert retained.exitChild()
  doAssert retained.cursorKey() == "builds"
  retained = nil

proc renderTestBuildRow(b: var UiBuilder, cursor: TreeCursor, index: int)
    {.nimcall, gcsafe, raises: [].} =
  discard b.fitY().text(cursor.fieldName)

proc renderTestBuildTree(view: BuildsView, store: ConfigStore, b: var UiBuilder) =
  view.updateBuildTree(store)
  discard b.beginUiFrame(400, 240)
  b.layoutVertical("build-tree"):
    discard b.fillX().fillY()
    var options = defaultTreeTableOptions()
    options.hideRoot = true
    options.expandCollapseButtons = false
    options.columns = @[tableColumnFill()]
    b.treeTable(view.treeState, cursorAt(view.treeRoot), options, renderTestBuildRow)
  b.endUiFrame(buildMeshRenderCommands = false)

suite "Build tree memory":
  test "virtualized rendering stays allocation-balanced after warmup":
    let store = buildTreeStore()
    let view = BuildsView(treeState: newTreeTable(TreeCursor()))
    view.updateBuildTree(store)
    view.treeState.cursor = cursorAt(view.treeRoot)
    view.treeState.expandNode(cursorAt(view.treeRoot.children[0]))
    view.treeState.expandNode(cursorAt(view.treeRoot.children[0].children[0]))
    view.treeState.expandNode(cursorAt(view.treeRoot.children[0].children[1]))
    var builder = newBuilder(nil)
    for frame in 0 ..< 20:
      view.renderTestBuildTree(store, builder)
    let root = view.treeRoot
    let before = getAllocStats()
    for frame in 0 ..< 500:
      view.renderTestBuildTree(store, builder)
    let delta = getAllocStats() - before
    var allocated, freed: int
    for name, count in fieldPairs(delta):
      case name
      of "allocCount": allocated = count
      of "deallocCount": freed = count
    check view.treeRoot == root
    check view.treeState.renderedCursors.len == 5
    check allocated > 0
    check allocated == freed
    builder.clearWidgetCaches()

  test "reclaims rebuilt and cursor-retained snapshots without cycle collection":
    GC_disableMarkAndSweep()
    defer: GC_enableMarkAndSweep()
    exerciseSnapshotRebuilds(1)
    let before = getAllocStats()
    exerciseSnapshotRebuilds(1000)
    let delta = getAllocStats() - before
    var allocated, freed: int
    for name, count in fieldPairs(delta):
      case name
      of "allocCount": allocated = count
      of "deallocCount": freed = count
    check allocated > 0
    check allocated == freed

suite "Build tree session":
  test "saves category expansion and collapsed auto-expand decisions":
    let view = BuildsView(treeState: newTreeTable(TreeCursor()),
      autoExpanded: toHashSet(["category:Collapsed"]))
    let entries = @[TreeTableExpansionEntry(parentKey: "builds",
      key: "category:Expanded", index: 0)]
    view.treeState.restoreExpansionState(entries)
    let restored = BuildsView(treeState: newTreeTable(TreeCursor()))
    restored.loadBuildsSession(view.saveBuildsSession())
    check "category:Collapsed" in restored.autoExpanded
    check entries[0] in restored.treeState.expansionState()

  test "keeps legacy expansion requests until their rows become available":
    let view = BuildsView(treeState: newTreeTable(TreeCursor()))
    view.loadBuildsSession(%*{"expanded": ["category:Build/build:run"]})
    check "category:Build/build:run" in view.pendingExpand
    let restored = BuildsView(treeState: newTreeTable(TreeCursor()))
    restored.loadBuildsSession(view.saveBuildsSession())
    check view.pendingExpand == restored.pendingExpand
