discard """
  action: "run"
  cmd: "nim $target --threads:on --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

import std/[unittest, strutils, options, atomics, os]
import nuigi
import nuigi/core/vecmath as nuiMath
import misc/[item_tree_filter, custom_async]
import tree_view

type Item = object
  name: string
  lazy: bool

var rendered: seq[tuple[name: string, depth: int, hasChildren: bool]]

proc measure(text: openArray[char], fontId: UiFontId, fontSize, maxWidth: float32,
    textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.len.float32 * 8, 20)

proc renderItem(b: var UiBuilder, item: Item, row: TreeViewRow) {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    rendered.add (item.name, row.depth, row.hasChildren)
  b.node:
    discard b.fillX().height(20).text(item.name)

proc makeTree(): ItemTree[Item] =
  var sub = TreeBuilder[Item]()
  sub.add Item(name: "x")
  sub.add Item(name: "y")
  var root = TreeBuilder[Item]()
  root.add Item(name: "a")
  let dir = root.add Item(name: "dir")
  root.add Item(name: "b")
  root.addChild(dir, sub.build())
  root.build()

proc frame(builder: var UiBuilder, view: TreeView[Item]): seq[tuple[name: string, depth: int, hasChildren: bool]] =
  rendered.setLen(0)
  discard builder.beginUiFrame(800, 600, UiInputSnapshot())
  builder.build(view)
  builder.endUiFrame(buildMeshRenderCommands = false)
  return rendered

# Views listen to every tree mutation, so the ones of finished tests are closed.
var created: seq[TreeView[Item]]

proc track(view: TreeView[Item]): TreeView[Item] =
  created.add view
  return view

proc closeAll() =
  for view in created:
    view.close()
  created.setLen(0)
  var tries = 0
  while searchesInFlight() > 0 and tries < 3000:
    waitFor sleepAsync(1.milliseconds)
    inc tries

suite "Tree view filtering":
  teardown:
    closeAll()

  proc waitFiltered(view: TreeView[Item]) =
    var tries = 0
    while view.isFiltering and tries < 2000:
      waitFor sleepAsync(1.milliseconds)
      inc tries
    check not view.isFiltering

  proc newFilterView(): TreeView[Item] =
    result = track newTreeView[Item]("filter-tree", renderItem)
    result.scorer = proc(item: Item, query: string): float32 =
      if item.name.contains(query): 100 - item.name.len.float32 else: NoMatch
    result.options.expandCollapseButtons = false

  test "setTree filters on a background thread":
    let view = newFilterView()
    view.setTree(makeTree())
    check view.isFiltering
    view.waitFiltered()
    var builder = newBuilder(measure)
    check builder.frame(view).len == 4 # leaves: a, x, y, b

  test "search text and options refilter":
    let view = newFilterView()
    view.setTree(makeTree())
    view.waitFiltered()
    var builder = newBuilder(measure)

    view.search = "x"
    view.refilter()
    view.waitFiltered()
    check builder.frame(view) == @[("x", 0, false)]

    view.setFilterOptions(FilterOptions(display: WithParents, sort: PerNodeSort))
    view.waitFiltered()
    view.expandAll()
    var rows = builder.frame(view)
    for i in 0..3:
      rows = builder.frame(view)
    check rows == @[("dir", 0, true), ("x", 1, false)]

  test "parents of the best match are expanded":
    let view = newFilterView()
    view.setTree(makeTree())
    view.waitFiltered()
    var builder = newBuilder(measure)
    view.search = "y"
    view.setFilterOptions(FilterOptions(display: WithParents, sort: PerNodeSort, trackBest: 1))
    view.waitFiltered()
    var rows = builder.frame(view)
    for i in 0..3:
      rows = builder.frame(view)
    check rows == @[("dir", 0, true), ("y", 1, false)]

  test "typing with auto expand keeps working":
    # Regression test for a hang: many queries in a row with the best matches expanded each time
    var root = TreeBuilder[Item]()
    for p in 0..<6:
      var package = TreeBuilder[Item]()
      for m in 0..<6:
        var module = TreeBuilder[Item]()
        for f in 0..<8:
          module.add Item(name: "file" & $p & $m & $f & (if f mod 2 == 0: "alpha" else: "beta"))
        let moduleIndex = package.add Item(name: "mod" & $p & $m)
        package.addChild(moduleIndex, module.build())
      let packageIndex = root.add Item(name: "pkg" & $p)
      root.addChild(packageIndex, package.build())

    let view = newFilterView()
    view.setTree(root.build())
    view.waitFiltered()
    view.setFilterOptions(FilterOptions(display: WithParents, sort: PerNodeSort, trackBest: 3))
    view.waitFiltered()
    var builder = newBuilder(measure)
    for query in ["a", "al", "alp", "alph", "alpha", "alph", "al", "f", "fi", "file3", "file31", "", "b", "be"]:
      view.search = query
      view.refilter()
      view.waitFiltered()
      discard builder.frame(view)
      discard builder.frame(view)
    # Also without rendering in between
    for query in ["a", "al", "alp", "file1", "file2", "x", "beta"]:
      view.search = query
      view.refilter()
      view.waitFiltered()
    discard builder.frame(view)
    check view.hasView

    # Rendering while jobs are running and queries changing before they finish
    for query in ["a", "al", "alp", "file1", "file2", "x", "beta", "be", "b", "", "alpha"]:
      view.search = query
      view.refilter()
      for i in 0..2:
        discard builder.frame(view)
        waitFor sleepAsync(1.milliseconds)
    while view.isFiltering:
      discard builder.frame(view)
      waitFor sleepAsync(1.milliseconds)
    discard builder.frame(view)
    check view.hasView

  test "expanded rows which were never rendered keep a stable identity":
    # The best matches are far below the viewport, so their expanded parents are never rendered. While the
    # view is away such cursors can't be resolved through the view, their keys must stay the same anyway.
    var root = TreeBuilder[Item]()
    for p in 0..<60:
      var package = TreeBuilder[Item]()
      for m in 0..<3:
        var module = TreeBuilder[Item]()
        for f in 0..<3:
          module.add Item(name: "file" & $p & "_" & $m & "_" & $f)
        let moduleIndex = package.add Item(name: "mod" & $p & "_" & $m)
        package.addChild(moduleIndex, module.build())
      let packageIndex = root.add Item(name: "pkg" & $p)
      root.addChild(packageIndex, package.build())

    let view = newFilterView()
    view.setTree(root.build())
    view.waitFiltered()
    view.setFilterOptions(FilterOptions(display: WithParents, sort: NoSort, trackBest: 3))
    view.waitFiltered()
    var builder = newBuilder(measure)
    for query in ["file55", "file55_1", "file57_2_1", "file5", "file59", "file", "file58_0", "file41"]:
      view.search = query
      view.refilter()
      for i in 0..2:
        discard builder.frame(view) # while the view is away
        waitFor sleepAsync(1.milliseconds)
      view.waitFiltered()
      discard builder.frame(view)
      discard builder.frame(view)
    check view.hasView

  test "a newer request restarts a running job":
    let view = newFilterView()
    view.setTree(makeTree())
    view.search = "y"
    view.refilter() # cancels/restarts while the first job is in flight
    view.setFilterOptions(FilterOptions(scope: AllNodes))
    view.waitFiltered()
    var builder = newBuilder(measure)
    check builder.frame(view) == @[("y", 0, false)]

suite "Tree view":
  teardown:
    closeAll()

  test "renders hierarchy of the tree":
    let tree = makeTree()
    let view = track newTreeView[Item]("test-tree", renderItem)
    view.setView(newItemView(tree))
    var builder = newBuilder(measure)

    check builder.frame(view).len == 3 # collapsed
    view.expandAll()
    var rows = builder.frame(view)
    for i in 0..3:
      rows = builder.frame(view)
    check rows == @[("a", 0, false), ("dir", 0, true), ("x", 1, false), ("y", 1, false), ("b", 0, false)]

  test "options popup builds with the gear button":
    let tree = makeTree()
    let view = track newTreeView[Item]("test-tree", renderItem)
    view.setView(newItemView(tree))
    var builder = newBuilder(measure)
    check builder.frame(view).len == 3
    view.optionsOpen = true
    check builder.frame(view).len == 3 # rows still render with the overlay open
    check builder.frame(view).len == 3
    view.optionsOpen = false
    view.showOptions = false
    check builder.frame(view).len == 3

  test "gear button stays inside the view next to the search field":
    let tree = makeTree()
    let view = track newTreeView[Item]("test-tree", renderItem)
    view.setView(newItemView(tree))
    var builder = newBuilder(measure)
    discard builder.frame(view)
    discard builder.frame(view)
    var found = false
    for i in 0 ..< builder.frame.nodes.len:
      if builder.nodeText(i).text == "⚙".uiString:
        found = true
        let right = builder.absoluteNodePos(i).x + 22 # width of the icon button, the fake text measure is wider
        check right <= 800
        check builder.absoluteNodePos(i).x > 400 # to the right of the search field, still visible
    check found

  test "leaves only view is flat":
    let tree = makeTree()
    let view = track newTreeView[Item]("test-tree", renderItem)
    view.setView(newItemView(tree, LeavesOnly))
    var builder = newBuilder(measure)
    var rows = builder.frame(view)
    check rows.len == 4
    for r in rows:
      check r.depth == 0 and not r.hasChildren

  test "keeps rendering while the view is moved away":
    let tree = makeTree()
    let view = track newTreeView[Item]("test-tree", renderItem)
    view.setView(newItemView(tree))
    var builder = newBuilder(measure)
    let before = builder.frame(view)
    check before.len == 3

    var taken = view.takeView()
    check not view.hasView
    check taken.len == 5
    check builder.frame(view) == before

    taken.filter(proc(item: Item): float32 = (if item.name == "dir": 1 else: -1))
    check not taken.hasIndex
    taken.ensureIndex() # done on the worker thread in real use
    check taken.hasIndex
    view.setView(move(taken))
    check view.hasView
    check builder.frame(view) == @[("dir", 0, false)] # its children were filtered out
    check tree.totalLen == 5

proc nameOf(item: Item): string = item.name

proc waitDone(view: TreeView[Item]) =
  var tries = 0
  while view.isFiltering and tries < 3000:
    waitFor sleepAsync(1.milliseconds)
    inc tries
  check not view.isFiltering

proc waitSettled(view: TreeView[Item]) =
  ## Waits until a pending mutation was applied and the view was refiltered for it.
  var tries = 0
  while (view.isStale or view.isFiltering) and tries < 3000:
    waitFor sleepAsync(1.milliseconds)
    inc tries
  check not view.isStale
  check not view.isFiltering

proc newKeyedView(tree: ItemTree[Item]): TreeView[Item] =
  result = track newTreeView[Item]("shared-tree", renderItem, nameOf, proc(item: Item): bool = item.lazy)
  result.options.expandCollapseButtons = false
  result.setFilterOptions(FilterOptions(display: WithParents, sort: NoSort))
  result.setTree(tree)

var releaseJobs: Atomic[bool]

proc blockingScorer(item: Item, query: string): float32 {.gcsafe, raises: [].} =
  while not releaseJobs.load:
    sleep(1)
  return 1

proc newBlockedView(tree: ItemTree[Item]): TreeView[Item] =
  ## The filter job of this view stays in flight until `releaseJobs` is set.
  releaseJobs.store(false)
  result = track newTreeView[Item]("blocked-tree", renderItem, nameOf)
  result.options.expandCollapseButtons = false
  result.scorer = blockingScorer
  result.search = "x"
  result.setFilterOptions(FilterOptions(display: WithParents, sort: NoSort))
  result.setTree(tree)

proc settle(builder: var UiBuilder, view: TreeView[Item]): seq[tuple[name: string, depth: int, hasChildren: bool]] =
  for i in 0..4:
    result = builder.frame(view)

# a, dir(sub(f1, f2), other), b
proc makeDeepTree(): ItemTree[Item] =
  var sub = TreeBuilder[Item]()
  sub.add Item(name: "f1")
  sub.add Item(name: "f2")
  var dir = TreeBuilder[Item]()
  let subIndex = dir.add Item(name: "sub")
  dir.add Item(name: "other")
  dir.addChild(subIndex, sub.build())
  var root = TreeBuilder[Item]()
  root.add Item(name: "a")
  let dirIndex = root.add Item(name: "dir")
  root.add Item(name: "b")
  root.addChild(dirIndex, dir.build())
  root.build()

suite "Tree view over a shared tree":
  teardown:
    releaseJobs.store(true)
    closeAll()

  test "expanded nodes survive mutations of the tree":
    let tree = makeDeepTree()
    let view = newKeyedView(tree)
    defer: view.close()
    view.waitDone()
    var builder = newBuilder(measure)
    view.expandAll()
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("sub", 1, true), ("f1", 2, false),
      ("f2", 2, false), ("other", 1, false), ("b", 0, false)]

    requestTreeMutation(proc() = tree.appendItems([1, 0], @[Item(name: "f3")]))
    view.waitSettled()
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("sub", 1, true), ("f1", 2, false),
      ("f2", 2, false), ("f3", 2, false), ("other", 1, false), ("b", 0, false)]

    # Replacing the subtree of dir gives all items below it new identities, only their names stay the same
    requestTreeMutation(proc() {.gcsafe, raises: [].} =
      var sub = TreeBuilder[Item]()
      sub.add Item(name: "f1")
      sub.add Item(name: "g")
      var dir = TreeBuilder[Item]()
      dir.add Item(name: "extra")
      let subIndex = dir.add Item(name: "sub")
      dir.addChild(subIndex, sub.build())
      tree.setChild(tree.findKeyPath(nameOf, ["dir"]).get, dir.build()))
    view.waitSettled()
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("extra", 1, false), ("sub", 1, true),
      ("f1", 2, false), ("g", 2, false), ("b", 0, false)]

  test "a stale view renders the cached rows":
    let tree = makeTree()
    let view = newKeyedView(tree)
    defer: view.close()
    view.waitDone()
    var builder = newBuilder(measure)
    view.expandAll()
    let before = builder.settle(view)
    check before == @[("a", 0, false), ("dir", 0, true), ("x", 1, false), ("y", 1, false), ("b", 0, false)]

    # Not through the gate, so nothing refilters. The old subtree is freed.
    tree.setChild([1], newTree(@[Item(name: "p"), Item(name: "q")]))
    check view.isStale
    check builder.settle(view) == before

    view.refilter()
    view.waitDone()
    check not view.isStale
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("p", 1, false), ("q", 1, false),
      ("b", 0, false)]

  test "mutations wait for a running job and the view refilters afterwards":
    let tree = makeTree()
    let view = newBlockedView(tree)
    check view.isFiltering
    check searchesInFlight() == 1
    requestTreeMutation(proc() = tree.appendItems([], @[Item(name: "c")]))
    check not searchesAllowed() # queued, the job is being cancelled
    check searchesInFlight() == 1
    releaseJobs.store(true)
    view.waitDone()
    check searchesAllowed()
    check searchesInFlight() == 0
    check not view.isStale
    var builder = newBuilder(measure)
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("b", 0, false), ("c", 0, false)]

  test "no search is started while a mutation is pending":
    let tree = makeTree()
    var applied = 0
    let blocker = beginTreeSearch(proc() = discard)
    requestTreeMutation(proc() =
      tree.appendItems([], @[Item(name: "c")])
      inc applied)
    check not searchesAllowed()

    let view = newKeyedView(tree)
    defer: view.close()
    check view.isFiltering
    for i in 0..20:
      waitFor sleepAsync(1.milliseconds)
    check searchesInFlight() == 1 # only the blocker
    check not view.hasView

    endTreeSearch(blocker)
    check applied == 1
    view.waitDone()
    check view.hasView
    var builder = newBuilder(measure)
    check builder.settle(view) == @[("a", 0, false), ("dir", 0, true), ("b", 0, false), ("c", 0, false)]

  test "two widgets share one tree":
    let tree = makeTree()
    let a = newKeyedView(tree)
    let b = newKeyedView(tree)
    defer:
      a.close()
      b.close()
    b.scorer = proc(item: Item, query: string): float32 = (if item.name.contains(query): 1 else: NoMatch)
    b.search = "x"
    b.refilter()
    a.waitDone()
    b.waitDone()
    check searchesInFlight() == 0

    requestTreeMutation(proc() = tree.appendItems([1], @[Item(name: "xx")]))
    check a.isFiltering and b.isFiltering
    a.waitDone()
    b.waitDone()
    var builder = newBuilder(measure)
    check builder.settle(a) == @[("a", 0, false), ("dir", 0, true), ("b", 0, false)]
    a.expandAll()
    check builder.settle(a).len == 6
    b.expandAll()
    check builder.settle(b) == @[("dir", 0, true), ("x", 1, false), ("xx", 1, false)]

  test "expansion callback loads lazy nodes":
    var root = TreeBuilder[Item]()
    root.add Item(name: "docs", lazy: true)
    root.add Item(name: "a")
    let tree = root.build()
    let view = newKeyedView(tree)
    defer: view.close()
    view.waitDone()
    var events: seq[tuple[name: string, path: seq[string], expanded: bool]]
    view.onExpansionChanged = proc(item: Item, keyPath: seq[string], expanded: bool) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        events.add (item.name, keyPath, expanded)
        if expanded and item.lazy:
          let path = tree.findKeyPath(nameOf, keyPath).get
          requestTreeMutation(proc() {.gcsafe, raises: [].} =
            {.cast(gcsafe).}:
              tree.setChild(path, newTree(@[Item(name: "readme")])))

    var builder = newBuilder(measure)
    check builder.settle(view) == @[("docs", 0, false), ("a", 0, false)]
    view.expandAll()
    check events == @[("docs", @["docs"], true)]
    view.waitDone()
    check builder.settle(view) == @[("docs", 0, true), ("readme", 1, false), ("a", 0, false)]
    check events.len == 1

  test "close stops filtering and listening":
    let tree = makeTree()
    let view = newBlockedView(tree)
    check view.isFiltering
    check searchesInFlight() == 1
    view.close()
    releaseJobs.store(true)
    view.waitDone()
    check searchesInFlight() == 0

    let other = newKeyedView(tree)
    other.waitDone()
    other.close()
    requestTreeMutation(proc() = tree.appendItems([], @[Item(name: "c")]))
    check not other.isFiltering
    check searchesInFlight() == 0
