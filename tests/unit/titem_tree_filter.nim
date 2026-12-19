discard """
  action: "run"
  cmd: "nim $target --threads:on --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 60
  targets: "c"
  matrix: ""
"""

import std/[unittest, strutils, atomics]
import nimsumtree/arc
import misc/[item_tree_filter, custom_async, fuzzy_matching]

type Item = object
  name: string

# readme
# src
#   main
#   alpha
#   util
#     alpha2
#     zeta
# alpha_root
proc makeTree(): ItemTree[Item] =
  var util = TreeBuilder[Item]()
  util.add Item(name: "alpha2")
  util.add Item(name: "zeta")
  var src = TreeBuilder[Item]()
  src.add Item(name: "main")
  src.add Item(name: "alpha")
  let utilIndex = src.add Item(name: "util")
  src.addChild(utilIndex, util.build())
  var root = TreeBuilder[Item]()
  root.add Item(name: "readme")
  let srcIndex = root.add Item(name: "src")
  root.add Item(name: "alpha_root")
  root.addChild(srcIndex, src.build())
  root.build()

# Shorter names are better
let scorer: ItemScorer[Item] = proc(item: Item, query: string): float32 =
  if item.name.contains(query): 100 - item.name.len.float32 else: NoMatch

proc run(query: string, options: FilterOptions): ItemView[Item] =
  result = emptyItemView(makeTree())
  check result.filterAndSort(query, scorer, options)

proc names(view: ItemView[Item]): seq[string] =
  for r in view:
    result.add r.item.name

suite "Item tree filtering":
  test "leaves only, matches only, global sort":
    let view = run("alpha", FilterOptions())
    check view.names == @["alpha", "alpha2", "alpha_root"]
    check view.viewIndex.get.parents == @[-1'i32, -1, -1]

  test "leaves only with parents, per node sort":
    let view = run("alpha", FilterOptions(display: WithParents, sort: PerNodeSort))
    check view.names == @["src", "alpha", "util", "alpha2", "alpha_root"]
    check view.viewIndex.get.parents == @[-1'i32, 0, 0, 2, -1]

  test "per node sort ranks parents by best descendant":
    let view = run("a", FilterOptions(display: WithParents, sort: PerNodeSort))
    check view.names == @["src", "main", "util", "zeta", "alpha2", "alpha", "readme", "alpha_root"]

  test "tree order without sorting":
    let view = run("a", FilterOptions(display: WithParents, sort: NoSort))
    check view.names == @["readme", "src", "main", "alpha", "util", "alpha2", "zeta", "alpha_root"]

  test "global sort with parents falls back to per node":
    let options = FilterOptions(display: WithParents, sort: GlobalSort)
    check options.effectiveSort == PerNodeSort
    check run("a", options).names == run("a", FilterOptions(display: WithParents, sort: PerNodeSort)).names

  test "intermediate nodes can be matched":
    check run("src", FilterOptions(scope: AllNodes)).names == @["src"]
    check run("src", FilterOptions()).names.len == 0
    check run("util", FilterOptions(scope: AllNodes, display: WithParents)).names == @["src", "util"]

  test "nested matches stay nested":
    let view = run("l", FilterOptions(scope: AllNodes, sort: NoSort))
    check view.names == @["alpha", "util", "alpha2", "alpha_root"]
    check view.viewIndex.get.parents == @[-1'i32, -1, 1, -1]

  test "empty query keeps everything in tree order":
    check run("", FilterOptions()).names == @["readme", "main", "alpha", "alpha2", "zeta", "alpha_root"]
    check run("", FilterOptions(display: WithParents, sort: PerNodeSort)).names ==
      @["readme", "src", "main", "alpha", "util", "alpha2", "zeta", "alpha_root"]

  test "filtering can be disabled":
    let view = run("alpha", FilterOptions(enabled: false))
    check view.names == @["alpha", "alpha2", "alpha_root", "readme", "main", "zeta"]

  test "best matches and sibling indices are recorded":
    let view = run("alpha", FilterOptions(display: WithParents, sort: PerNodeSort, trackBest: 2))
    check view.names == @["src", "alpha", "util", "alpha2", "alpha_root"]
    check view.viewIndex.get.best == @[1'i32, 3] # alpha and alpha2, not their parents
    check view.viewIndex.get.siblingIndex == @[0'i32, 0, 1, 0, 1]

  test "min score":
    check run("a", FilterOptions(minScore: 0.989)).names == @["main", "zeta", "alpha"] # scores are normalized to the best

  test "scores are normalized":
    let view = run("a", FilterOptions())
    check view.score(0) == 1 # main
    check abs(view.score(view.len - 1) - 90.0 / 96.0) < 0.0001 # alpha_root

  test "negative scores are normalized by the lowest and zero stays zero":
    var tree = TreeBuilder[Item]()
    for name in ["best", "zero", "worse", "worst"]:
      tree.add Item(name: name)
    var view = emptyItemView(tree.build())
    let raw = proc(item: Item, query: string): float32 =
      case item.name
      of "best": 50
      of "zero": 0
      of "worse": -100
      else: -200
    check view.filterAndSort("x", raw, FilterOptions())
    check view.names == @["best", "zero", "worse", "worst"]
    check view.score(0) == 1
    check view.score(1) == 0
    check view.score(2) == -0.5
    check view.score(3) == -1

  test "fuzzy scorer":
    let fuzzy = fuzzyScorer[Item](proc(item: Item): string = item.name)
    var view = emptyItemView(makeTree())
    check view.filterAndSort("alp", fuzzy, FilterOptions())
    check view.names.len > 0
    check view.names[0] == "alpha"

  test "fuzzy matcher scores and highlights the same fields":
    let matcher = fuzzyMatcher[Item]([
      FuzzyField[Item](id: 0, text: proc(item: Item): string = item.name),
      FuzzyField[Item](id: 1, text: proc(item: Item): string = "xx" & item.name, weight: 0.5)])
    let item = Item(name: "alpha")
    check matcher.scorer(item, "alp") > 0
    check matcher.scorer(item, "zzz") == NoMatch
    let match = matcher.highlighter(item, "alp")
    check match.positions(0) == @[0, 1, 2]
    check match.positions(1) == @[2, 3, 4]
    check match.positions(2).len == 0
    check matcher.highlighter(item, "zzz").fields.len == 0

  test "match spans":
    check matchSpans("alpha", [0, 1, 3]) == @[(start: 0'i32, length: 2'i32), (start: 3'i32, length: 1'i32)]
    check matchSpans("alpha", [1, 9, -1, 2]) == @[(start: 1'i32, length: 2'i32)]
    check matchSpans("alpha", []).len == 0

  test "cancel":
    var builder = TreeBuilder[Item]()
    for i in 0..<2000:
      builder.add Item(name: "item" & $i)
    var view = emptyItemView(builder.build())
    var flag: Atomic[bool]
    flag.store(true)
    check not view.filterAndSort("item", scorer, FilterOptions(), addr flag)
    check view.len == 0

  test "background job moves the view":
    var view = emptyItemView(makeTree())
    let job = newFilterJob(move(view), "alpha", scorer, FilterOptions())
    check view.isMovedFrom
    waitFor job.wait()
    check job.completed
    var result = job.takeView()
    job.destroy()
    check result.names == @["alpha", "alpha2", "alpha_root"]
    check result.hasIndex

  test "key paths and expandable are built on the worker":
    var view = emptyItemView(makeTree())
    check view.filterAndSort("alpha", scorer, FilterOptions(display: WithParents, sort: NoSort),
      keyOf = proc(item: Item): string = item.name,
      canExpand = proc(item: Item): bool = item.name == "alpha_root")
    check view.names == @["src", "alpha", "util", "alpha2", "alpha_root"]
    let sep = $KeySeparator
    check view.viewIndex.get.keys == @["src", "src" & sep & "alpha", "src" & sep & "util",
      "src" & sep & "util" & sep & "alpha2", "alpha_root"]
    check view.viewIndex.get.expandable == @[true, false, true, false, true]

  test "job is a tree search until it is done":
    var view = emptyItemView(makeTree())
    let job = newFilterJob(move(view), "alpha", scorer, FilterOptions())
    check searchesInFlight() == 0
    let fut = job.wait()
    check searchesInFlight() == 1
    waitFor fut
    check searchesInFlight() == 0
    job.destroy()

  test "mutation cancels a running job and is applied after it":
    var builder = TreeBuilder[Item]()
    for i in 0..<200000:
      builder.add Item(name: "item" & $i)
    let tree = builder.build()
    let job = newFilterJob(emptyItemView(tree), "item1", scorer, FilterOptions())
    let fut = job.wait()
    var applied = false
    requestTreeMutation(proc() =
      tree.appendItems([], @[Item(name: "new")])
      applied = true)
    check not applied
    check not searchesAllowed()
    waitFor fut
    check applied
    check searchesAllowed()
    check tree.len == 200001
    var result = job.takeView()
    check result.isStale # built before the mutation, no matter whether the job was cancelled or not
    job.destroy()
    check searchesInFlight() == 0
