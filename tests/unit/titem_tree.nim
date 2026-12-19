discard """
  action: "run"
  cmd: "nim $target --threads:on $options $file"
  timeout: 60
  targets: "c"
  matrix: ""
"""

import std/[unittest, strutils, options]
import nimsumtree/arc
import misc/[item_tree, item_tree_gate]

type Item = object
  name: string

proc makeTree(): ItemTree[Item] =
  var sub = TreeBuilder[Item]()
  sub.add Item(name: "sub-a")
  sub.add Item(name: "sub-b")
  var root = TreeBuilder[Item]()
  root.add Item(name: "file1")
  let dir = root.add Item(name: "dir")
  root.add Item(name: "file2")
  root.addChild(dir, sub.build())
  root.build()

proc scoreByQuery(query: string): proc(item: Item): float32 {.gcsafe, raises: [].} =
  return proc(item: Item): float32 =
    if item.name.contains(query): item.name.len.float32 else: -1

suite "Item tree":
  test "tree structure":
    let tree = makeTree()
    check tree.len == 3
    check tree.totalLen == 5
    check tree.hasChild(1) and not tree.hasChild(0)
    check tree.child(1)[1].name == "sub-b"
    check tree.child(0).isNil

  test "view modes":
    let tree = makeTree()
    var all = newItemView(tree, AllItems)
    check all.len == 5
    check all.item(2).name == "sub-a" # depth first, parent before children
    check all[1].isBranch

    var leaves = newItemView(tree, LeavesOnly)
    check leaves.len == 4
    for r in leaves:
      check not r.isBranch

  test "views share the tree":
    let tree = makeTree()
    check tree.refCount == 1
    var a = newItemView(tree)
    var b = a.fork()
    check tree.refCount == 3
    a.filter(scoreByQuery("sub"))
    check a.len == 2
    check b.len == 5 # untouched
    check tree[0].name == "file1"
    discard b
    discard a

  test "filter and sort don't modify the tree":
    let tree = makeTree()
    var view = newItemView(tree)
    view.filter(scoreByQuery("file"))
    view.sort()
    check view.len == 2
    check view.score(0) == 5
    check tree.totalLen == 5

  test "narrow":
    let tree = makeTree()
    var view = newItemView(tree)
    check view.narrow(1)
    check view.len == 2
    check view.item(0).name == "sub-a"
    check not view.narrow(0)

  test "view index":
    let tree = makeTree()
    var view = newItemView(tree)
    check not view.hasIndex
    view.ensureIndex()
    let index = view.viewIndex
    check index.get.parents == @[-1'i32, -1, 1, 1, -1]
    view.filter(scoreByQuery("sub"))
    check not view.hasIndex # stale after changes
    view.ensureIndex()
    check view.viewIndex.get.parents == @[-1'i32, -1]
    check index.get.parents.len == 5 # earlier handle unaffected

  test "move semantics":
    let tree = makeTree()
    var a = newItemView(tree)
    let data = cast[int](unsafeAddr a[0])
    var b = move(a)
    check a.isMovedFrom
    check not b.isMovedFrom
    check cast[int](unsafeAddr b[0]) == data # no copy of the entries
    check tree.refCount == 2

suite "Item view across threads":
  test "move through std Channel":
    let tree = makeTree()
    var toWorker: Channel[ItemView[Item]]
    var fromWorker: Channel[ItemView[Item]]
    toWorker.open()
    fromWorker.open()

    var view = newItemView(tree)
    view.version = 7
    let data = cast[int](unsafeAddr view[0])
    toWorker.send(move view)
    check view.isMovedFrom

    var thread: Thread[(ptr Channel[ItemView[Item]], ptr Channel[ItemView[Item]])]
    createThread(thread, proc(chans: (ptr Channel[ItemView[Item]], ptr Channel[ItemView[Item]])) {.thread.} =
      var v = chans[0][].recv()
      v.filter(scoreByQuery("sub"))
      v.sort()
      chans[1][].send(move v)
    , (addr toWorker, addr fromWorker))
    joinThread(thread)

    var result = fromWorker.recv()
    check result.version == 7
    check result.len == 2
    check cast[int](unsafeAddr result[0]) == data
    check tree.refCount == 2
    toWorker.close()
    fromWorker.close()

suite "Item tree in place mutation":
  test "setChild adds and replaces in place":
    let tree = makeTree()
    let id = tree.nodeId
    var sub = TreeBuilder[Item]()
    sub.add Item(name: "new")
    tree.setChild([0], sub.build())
    check tree.nodeId == id
    check tree.hasChild(0) and tree.hasChild(1)
    check tree.node.childOf == @[0'i32, 1]
    check tree.child(0)[0].name == "new"
    check tree.totalLen == 6

    let dirNode = tree.child(1).nodeId
    tree.setChild([1], newTree(@[Item(name: "x")]))
    check tree.child(1).nodeId != dirNode
    check tree.child(1).len == 1
    check tree.totalLen == 5

    tree.setChild([2], newTree(@[Item(name: "y")]))
    check tree.node.childOf == @[0'i32, 1, 2]

  test "removeChild":
    let tree = makeTree()
    tree.removeChild([1])
    check not tree.hasChild(1)
    check tree.totalLen == 3
    tree.removeChild([1])
    check tree.totalLen == 3

  test "appendItems and setItem along a path":
    let tree = makeTree()
    let id = tree.nodeId
    let subId = tree.child(1).nodeId
    tree.appendItems([], @[Item(name: "file3")])
    check tree.len == 4 and tree.totalLen == 6
    tree.appendItems([1], @[Item(name: "sub-c"), Item(name: "sub-d")])
    check tree.child(1).len == 4
    check tree.totalLen == 8
    check tree.nodeId == id and tree.child(1).nodeId == subId
    tree.setItem([1], 0, Item(name: "renamed"))
    check tree.child(1)[0].name == "renamed"
    tree.setItem([], 0, Item(name: "first"))
    check tree[0].name == "first"
    check tree.totalLen == 8

  test "nested path updates every node on the path":
    let tree = makeTree()
    tree.setChild([1, 0], newTree(@[Item(name: "deep")]))
    check tree.totalLen == 6
    check tree.child(1).totalLen == 3
    check subtreeAt(tree, [1, 0])[0].name == "deep"
    check subtreeAt(tree, [0]).isNil
    check subtreeAt(tree, [1, 1]).isNil
    tree.appendItems([1, 0], @[Item(name: "deeper")])
    check tree.totalLen == 7
    check tree.child(1).totalLen == 4
    tree.removeChild([1, 0])
    check tree.totalLen == 5

  test "shared subtree is visible through two parents":
    let shared = newTree(@[Item(name: "s1")])
    var a = TreeBuilder[Item]()
    a.addChild(a.add(Item(name: "a")), shared)
    var b = TreeBuilder[Item]()
    b.addChild(b.add(Item(name: "b")), shared)
    let treeA = a.build()
    let treeB = b.build()
    check treeA.child(0).nodeId == treeB.child(0).nodeId

    treeA.appendItems([0], @[Item(name: "s2")])
    check treeB.child(0).len == 2
    check shared.len == 2
    check treeA.totalLen == 3
    check treeB.totalLen == 2 # only the ancestors on the used path are updated
    treeB.setItem([0], 1, Item(name: "s2b"))
    check treeA.child(0)[1].name == "s2b"

  test "mutations make views stale":
    let tree = makeTree()
    var view = newItemView(tree)
    var empty = emptyItemView(tree)
    let fork = view.fork()
    check not view.isStale and not empty.isStale and not fork.isStale
    tree.appendItems([], @[Item(name: "file3")])
    check view.isStale and empty.isStale and fork.isStale
    check treeEpoch() > 0
    view.reset()
    check not view.isStale
    check view.len == 6
    check fork.isStale
    var sorted = newItemView(tree)
    sorted.setEntries(@[sorted[0]])
    check not sorted.isStale

  test "mutation after the last search ended":
    let tree = makeTree()
    let token = beginTreeSearch(proc() = discard)
    endTreeSearch(token)
    tree.appendItems([], @[Item(name: "x")])
    check tree.len == 4

suite "Item tree keys":
  proc nameOf(item: Item): string = item.name

  test "key paths follow the ancestors in the tree":
    let tree = makeTree()
    var view = newItemView(tree)
    view.ensureIndex(keyOf = nameOf)
    let keys = view.viewIndex.get.keys
    let sep = $KeySeparator
    check keys == @["file1", "dir", "dir" & sep & "sub-a", "dir" & sep & "sub-b", "file2"]

    var leaves = newItemView(tree, LeavesOnly)
    leaves.ensureIndex(keyOf = nameOf)
    check leaves.viewIndex.get.keys == @["file1", "dir" & sep & "sub-a", "dir" & sep & "sub-b", "file2"] # parents not in the view

    var plain = newItemView(tree)
    plain.ensureIndex()
    check plain.viewIndex.get.keys.len == 0

  test "same names in different directories get distinct keys in a flat view":
    var a = TreeBuilder[Item]()
    a.add Item(name: "same")
    let aSub = a.add Item(name: "sub")
    var aSubTree = TreeBuilder[Item]()
    aSubTree.add Item(name: "same")
    a.addChild(aSub, aSubTree.build())
    var b = TreeBuilder[Item]()
    b.add Item(name: "same")
    var root = TreeBuilder[Item]()
    let aIndex = root.add Item(name: "a")
    let bIndex = root.add Item(name: "b")
    root.addChild(aIndex, a.build())
    root.addChild(bIndex, b.build())
    let tree = root.build()

    var flat = newItemView(tree, LeavesOnly)
    flat.ensureIndex(keyOf = nameOf)
    let keys = flat.viewIndex.get.keys
    check keys.len == 3
    for i in 0..<keys.len:
      for j in i + 1..<keys.len:
        check keys[i] != keys[j]
    # Each key resolves back to the entry it belongs to
    for i in 0..<keys.len:
      let path = tree.findKeyPath(nameOf, keys[i].split(KeySeparator)).get
      var nodePath = path
      nodePath.setLen(path.len - 1)
      let owner = if nodePath.len == 0: tree else: tree.subtreeAt(nodePath)
      check owner.nodeId == flat[i].nodeId
      check path[^1] == flat[i].index.int

  test "expandable":
    let tree = makeTree()
    var view = newItemView(tree)
    view.ensureIndex()
    check view.viewIndex.get.expandable == @[false, true, false, false, false]

    var lazy = newItemView(tree)
    lazy.ensureIndex(canExpand = proc(item: Item): bool = item.name == "file2")
    check lazy.viewIndex.get.expandable == @[false, true, false, false, true]

  test "findKeyPath":
    let tree = makeTree()
    check tree.findKeyPath(nameOf, newSeq[string]()).get == newSeq[int]()
    check tree.findKeyPath(nameOf, ["dir"]).get == @[1]
    check tree.findKeyPath(nameOf, ["dir", "sub-b"]).get == @[1, 1]
    check tree.findKeyPath(nameOf, ["file1", "x"]).isNone # file1 has no subtree
    check tree.findKeyPath(nameOf, ["nope"]).isNone
    check tree.findKeyPath(nameOf, ["dir", "nope"]).isNone

    let path = tree.findKeyPath(nameOf, ["dir", "sub-a"]).get
    tree.setChild(path, newTree(@[Item(name: "deep")]))
    check tree.findKeyPath(nameOf, ["dir", "sub-a", "deep"]).get == @[1, 0, 0]
