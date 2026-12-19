import std/[algorithm, tables, options]
import nimsumtree/arc
import misc/item_tree_gate

export item_tree_gate

{.push gcsafe.}
{.push raises: [].}

## Tree of items plus movable views onto it.
##
## - `ItemTree[T]` is a cheap, atomically ref-counted handle to a tree. Copying it only bumps a refcount,
##   so it can be shared freely between views and other trees.
## - `ItemView[T]` is a flat list of references into one tree (plus a per-entry score). It is move-only
##   (copying is a compile error) so that handing it to a background thread for filtering/sorting never copies
##   the entries. Filtering and sorting never modify the tree.
## - `TreeBuilder[T]` creates a tree.
## - A tree can be modified in place (`setChild`, `removeChild`, `appendItems`, `setItem`) on the main
##   thread, while no background search reads it, see `item_tree_gate`. Nodes are not copied, they are
##   shared by handle, so a node (subtree) which hangs below several parents or several trees changes for
##   all of them. Every mutation bumps `treeEpoch()`, which makes all existing views stale: their entries
##   point into nodes which may have been changed or freed, so they must not be dereferenced until the view
##   was rebuilt (`reset`, `setEntries`).

const KeySeparator* = '\x1f' ## Separates the keys of the ancestors in `ViewIndex.keys`.

type
  ItemKeyProc*[T] = proc(item: T): string {.gcsafe, raises: [].}
    ## Name of an item, unique among its siblings. Used to build key paths which identify entries across
    ## changes of the tree, e.g. to keep nodes expanded when a subtree is replaced.

  ItemCanExpandProc*[T] = proc(item: T): bool {.gcsafe, raises: [].}
    ## Whether an item can be expanded even though it has no children (yet), e.g. a lazily loaded directory.

  TreeNode*[T] = object
    items*: seq[T]
    children*: seq[ItemTree[T]] ## Sorted by `childOf`
    childOf*: seq[int32] ## Parallel to `children`, index into `items` of the owner. Unique and ascending.
    totalLen: int

  ItemTree*[T] = object
    node: Arc[TreeNode[T]]

  TreeBuilder*[T] = object
    items: seq[T]
    children: seq[tuple[owner: int32, tree: ItemTree[T]]]

  ViewMode* = enum
    AllItems ## Every item in the tree, including items which have children.
    LeavesOnly ## Only items without children.

  ItemRef*[T] = object
    ## Points into the tree owned by the `ItemView` that stores it. Don't keep it beyond the view's lifetime.
    node: ptr TreeNode[T]
    index*: int32
    score*: float32

  ViewIndex* = object
    ## Parent/child relations between the entries of a view, by entry position. Immutable once built, so it
    ## is shared (via `Arc`) between the view and whoever displays it.
    parents*: seq[int32] ## -1 for entries whose parent isn't part of the view
    childStarts*: seq[int32] ## Group `parents.len` is the virtual root.
    childList*: seq[int32]
    siblingIndex*: seq[int32] ## Position of each entry within its parent's (or the root's) child list
    nodeIds*: seq[uint] ## Identity of each entry, stable for as long as the tree lives, see `itemIndices`
    itemIndices*: seq[int32] ## Index of each entry within its tree node
    best*: seq[int32] ## Positions of the best matches of the last filter, best first. See `filterAndSort`.
    keys*: seq[string] ## Key path of each entry: the keys of its ancestors in the view and its own, joined with
      ## `KeySeparator`. Empty if the index was built without a `keyOf` proc.
    expandable*: seq[bool] ## Whether each entry can be expanded: it has children in the view or `canExpand` said so.

  ItemView*[T] = object
    root: ItemTree[T] # Keeps everything `entries` points to alive.
    entries: seq[ItemRef[T]]
    index: Arc[ViewIndex] # Nil when stale, see `ensureIndex`
    mode*: ViewMode
    version*: int ## Free to use by the owner, e.g. to discard stale background results.
    epoch*: int ## `treeEpoch()` when the entries were last (re)built, see `isStale`.

proc `=copy`*[T](a: var ItemView[T], b: ItemView[T]) {.error: "ItemView can't be copied, use move or fork".}
proc `=dup`*[T](a: ItemView[T]): ItemView[T] {.error: "ItemView can't be copied, use move or fork".}

# Tree

func isNil*[T](tree: ItemTree[T]): bool = tree.node.isNil

func refCount*[T](tree: ItemTree[T]): int = tree.node.count

func nodePtr[T](tree: ItemTree[T]): ptr TreeNode[T] =
  assert not tree.node.isNil
  cast[ptr TreeNode[T]](tree.node.getMutUnsafe.addr)

func len*[T](tree: ItemTree[T]): int =
  ## Number of items directly in the root node.
  tree.node.get.items.len

func totalLen*[T](tree: ItemTree[T]): int =
  ## Number of items in the root node and all subtrees.
  tree.node.get.totalLen

func node*[T](tree: ItemTree[T]): lent TreeNode[T] = tree.node.get

func `[]`*[T](tree: ItemTree[T], index: int): lent T = tree.node.get.items[index]

func findChild[T](node: TreeNode[T], index: int): int =
  ## Returns the position in `node.children` of the subtree owned by item `index`, or -1.
  var lo = 0
  var hi = node.childOf.len
  while lo < hi:
    let mid = (lo + hi) div 2
    if node.childOf[mid] < index.int32:
      lo = mid + 1
    else:
      hi = mid
  if lo < node.childOf.len and node.childOf[lo] == index.int32:
    return lo
  return -1

func child*[T](tree: ItemTree[T], index: int): ItemTree[T] =
  ## Subtree owned by item `index`, or a nil tree.
  let pos = tree.node.get.findChild(index)
  if pos >= 0:
    return tree.node.get.children[pos]

func hasChild*[T](tree: ItemTree[T], index: int): bool = tree.node.get.findChild(index) >= 0

# Builder

proc add*[T](builder: var TreeBuilder[T], item: sink T): int {.discardable.} =
  ## Returns the index of the item in the node being built.
  result = builder.items.len
  builder.items.add item

proc addChild*[T](builder: var TreeBuilder[T], owner: int, tree: ItemTree[T]) =
  ## Attach `tree` as the subtree of item `owner`. Replaces an existing subtree of that item.
  assert owner >= 0 and owner < builder.items.len
  assert not tree.isNil
  for c in builder.children.mitems:
    if c.owner == owner.int32:
      c.tree = tree
      return
  builder.children.add (owner.int32, tree)

proc build*[T](builder: sink TreeBuilder[T]): ItemTree[T] =
  var node = TreeNode[T](items: builder.items.ensureMove)
  builder.children.sort(proc(a, b: tuple[owner: int32, tree: ItemTree[T]]): int = cmp(a.owner, b.owner))
  node.totalLen = node.items.len
  for c in builder.children.mitems:
    node.childOf.add c.owner
    node.totalLen += c.tree.totalLen
    node.children.add c.tree
  ItemTree[T](node: Arc[TreeNode[T]].new(node.ensureMove))

proc newTree*[T](items: sink seq[T]): ItemTree[T] =
  ## Flat tree consisting of a single node.
  var builder = TreeBuilder[T](items: items.ensureMove)
  builder.build()

# In place mutation

proc recomputeTotalLen[T](node: ptr TreeNode[T]) =
  node[].totalLen = node[].items.len
  for c in node[].children:
    node[].totalLen += c.totalLen

proc walk[T](tree: ItemTree[T], nodePath: openArray[int]): seq[ptr TreeNode[T]] =
  ## Nodes from the root down to the node reached by following the owner indices in `nodePath`.
  assert not tree.isNil
  var node = tree.nodePtr
  result = @[node]
  for index in nodePath:
    let pos = node[].findChild(index)
    assert pos >= 0, "Item on the path doesn't own a subtree"
    node = node[].children[pos].nodePtr
    result.add node

proc fixTotalLens[T](nodes: seq[ptr TreeNode[T]]) =
  for i in countdown(nodes.high, 0):
    recomputeTotalLen(nodes[i])

proc subtreeAt*[T](tree: ItemTree[T], ownerPath: openArray[int]): ItemTree[T] =
  ## Subtree owned by the item at `ownerPath`, or a nil tree if there is none. An empty path returns `tree`.
  result = tree
  for index in ownerPath:
    if result.isNil:
      return
    result = result.child(index)

proc findKeyPath*[T](tree: ItemTree[T], keyOf: ItemKeyProc[T], keys: openArray[string]): Option[seq[int]] =
  ## Resolves a key path (components as in `ViewIndex.keys` split at `KeySeparator`, root first) to the item
  ## index path usable with `setChild`, `subtreeAt`, `appendItems` etc. Every item on the path except the
  ## last one has to own a subtree. If several siblings have the same key the first one (preferably one with a
  ## subtree, unless it is the last component) is used. Linear in the size of the nodes on the way.
  if tree.isNil:
    return none(seq[int])
  var path: seq[int] = @[]
  var current = tree
  for k in 0..<keys.len:
    let isLast = k == keys.high
    let node = current.node.get
    var found = -1
    for i in 0..<node.items.len:
      if keyOf(node.items[i]) == keys[k] and (isLast or node.findChild(i) >= 0):
        found = i
        break
    if found < 0:
      return none(seq[int])
    path.add found
    if not isLast:
      current = current.child(found)
  return some(path)

proc setChild*[T](tree: ItemTree[T], ownerPath: openArray[int], sub: ItemTree[T]) =
  ## Sets or replaces, in place, the subtree owned by the item at `ownerPath`. The last element of the path is
  ## the item index inside the node reached by the previous elements, every one of which has to own a subtree.
  ## `totalLen` is only updated for the nodes on the path: a node which is shared between several parents
  ## keeps stale `totalLen`s in the parents which weren't used to reach it.
  ## Invalidates all views of the tree (`isStale`). Main thread only, no search may be in flight.
  assertTreeWritable()
  assert ownerPath.len > 0
  assert not sub.isNil
  let nodes = tree.walk(ownerPath[0..^2])
  let node = nodes[^1]
  let owner = ownerPath[^1]
  assert owner >= 0 and owner < node[].items.len
  let pos = node[].findChild(owner)
  if pos >= 0:
    node[].children[pos] = sub
  else:
    var at = 0
    while at < node[].childOf.len and node[].childOf[at] < owner.int32:
      inc at
    node[].childOf.insert(owner.int32, at)
    node[].children.insert(sub, at)
  nodes.fixTotalLens()
  bumpTreeEpoch()

proc removeChild*[T](tree: ItemTree[T], ownerPath: openArray[int]) =
  ## Removes, in place, the subtree owned by the item at `ownerPath`, if there is one. See `setChild`.
  assertTreeWritable()
  assert ownerPath.len > 0
  let nodes = tree.walk(ownerPath[0..^2])
  let node = nodes[^1]
  let pos = node[].findChild(ownerPath[^1])
  if pos >= 0:
    node[].children.delete(pos)
    node[].childOf.delete(pos)
    nodes.fixTotalLens()
  bumpTreeEpoch()

proc appendItems*[T](tree: ItemTree[T], nodePath: openArray[int], items: sink seq[T]) =
  ## Appends `items` in place to the node reached by following the owner indices in `nodePath` from the root
  ## (empty path: root node). Existing item indices stay valid. See `setChild` for `totalLen` and views.
  assertTreeWritable()
  let nodes = tree.walk(nodePath)
  let node = nodes[^1]
  for i in 0..<items.len:
    node[].items.add move(items[i])
  nodes.fixTotalLens()
  bumpTreeEpoch()

proc setItem*[T](tree: ItemTree[T], nodePath: openArray[int], index: int, item: sink T) =
  ## Replaces, in place, item `index` of the node reached by following `nodePath`. See `appendItems`.
  assertTreeWritable()
  let node = tree.walk(nodePath)[^1]
  assert index >= 0 and index < node[].items.len
  node[].items[index] = item.ensureMove
  bumpTreeEpoch()

# ItemRef

func nodeId*[T](tree: ItemTree[T]): uint =
  ## Identity of the root node, equal to `nodeId` of refs pointing into it.
  cast[uint](tree.nodePtr)

func nodeId*[T](r: ItemRef[T]): uint = cast[uint](r.node)

func item*[T](r: ItemRef[T]): lent T = r.node[].items[r.index]
func isBranch*[T](r: ItemRef[T]): bool = r.node[].findChild(r.index) >= 0
func child*[T](r: ItemRef[T]): ItemTree[T] =
  let pos = r.node[].findChild(r.index)
  if pos >= 0:
    return r.node[].children[pos]

# View

proc collect[T](entries: var seq[ItemRef[T]], node: ptr TreeNode[T], mode: ViewMode) =
  for i in 0..<node[].items.len:
    let pos = node[].findChild(i)
    if mode == AllItems or pos < 0:
      entries.add ItemRef[T](node: node, index: i.int32)
    if pos >= 0:
      collect(entries, node[].children[pos].nodePtr, mode)

proc reset*[T](view: var ItemView[T]) =
  ## Rebuild the entry list from the root (depth first, parents before children), dropping scores.
  view.index = Arc[ViewIndex]()
  view.epoch = treeEpoch()
  view.entries.setLen(0)
  if not view.root.isNil:
    view.entries.collect(view.root.nodePtr, view.mode)

proc reset*[T](view: var ItemView[T], mode: ViewMode) =
  view.mode = mode
  view.reset()

proc newItemView*[T](tree: ItemTree[T], mode: ViewMode = AllItems): ItemView[T] =
  result = ItemView[T](root: tree, mode: mode)
  result.reset()

proc emptyItemView*[T](tree: ItemTree[T], mode: ViewMode = AllItems): ItemView[T] =
  ## O(1) view of `tree` without any entries. Meant to be filled by `filterAndSort` on a background thread.
  ItemView[T](root: tree, mode: mode, epoch: treeEpoch())

func refAt*[T](tree: ItemTree[T], i: int): ItemRef[T] =
  ## Reference to item `i` of the root node of `tree`, with score 0.
  assert i >= 0 and i < tree.len
  ItemRef[T](node: tree.nodePtr, index: i.int32)

proc setEntries*[T](view: var ItemView[T], entries: sink seq[ItemRef[T]]) =
  ## Replaces the entries. They must all point into the tree of this view.
  view.entries = entries.ensureMove
  view.index = Arc[ViewIndex]()
  view.epoch = treeEpoch()

proc isStale*[T](view: ItemView[T]): bool =
  ## True if the tree was mutated since the entries were built. Such a view must not be dereferenced.
  view.epoch != treeEpoch()

func tree*[T](view: ItemView[T]): ItemTree[T] = view.root

func isEmpty*[T](view: ItemView[T]): bool = view.entries.len == 0

func isMovedFrom*[T](view: ItemView[T]): bool = view.root.isNil
  ## True for a default or moved-from view, i.e. one which isn't attached to a tree.

func len*[T](view: ItemView[T]): int = view.entries.len
func high*[T](view: ItemView[T]): int = view.entries.high
func isValidIndex*[T](view: ItemView[T], i: int): bool = i >= 0 and i < view.entries.len
func `[]`*[T](view: ItemView[T], i: int): lent ItemRef[T] = view.entries[i]
func item*[T](view: ItemView[T], i: int): lent T = view.entries[i].item
func score*[T](view: ItemView[T], i: int): float32 = view.entries[i].score

iterator items*[T](view: ItemView[T]): lent ItemRef[T] =
  for i in 0..<view.entries.len:
    yield view.entries[i]

proc filter*[T](view: var ItemView[T], score: proc(item: T): float32 {.gcsafe, raises: [].}, minScore: float32 = 0) =
  ## Keeps entries with `score(item) >= minScore` and stores the score in the entry. Keeps relative order.
  var j = 0
  for i in 0..<view.entries.len:
    var e = view.entries[i]
    let s = score(e.item)
    if s >= minScore:
      e.score = s
      view.entries[j] = e
      inc j
  view.entries.setLen(j)
  view.index = Arc[ViewIndex]()

proc sort*[T](view: var ItemView[T]) =
  ## Stable sort by score, highest first.
  view.entries.sort(proc(a, b: ItemRef[T]): int = cmp(b.score, a.score))
  view.index = Arc[ViewIndex]()

proc truncate*[T](view: var ItemView[T], len: int) =
  if len < view.entries.len:
    view.entries.setLen(max(len, 0))
    view.index = Arc[ViewIndex]()

func hasIndex*[T](view: ItemView[T]): bool = not view.index.isNil

func viewIndex*[T](view: ItemView[T]): Arc[ViewIndex] =
  ## Shared handle to the index, nil if it's stale. Cheap to copy (refcount).
  view.index

proc ensureIndex*[T](view: var ItemView[T], best: sink seq[int32] = @[], keyOf: ItemKeyProc[T] = nil,
    canExpand: ItemCanExpandProc[T] = nil) =
  ## Builds the parent/child index if it is stale. O(n), so call it on the thread which filters/sorts,
  ## after the last change, so the thread which displays the view never has to.
  ## `best` is stored in the index, which is dropped together with the entries it refers to.
  ## With `keyOf` the index also stores the key path of every entry, `canExpand` extends `expandable`.
  if not view.index.isNil:
    return

  let n = view.entries.len
  var owner = initTable[uint, int32]()
  for i in 0..<n:
    if view.entries[i].isBranch:
      owner[view.entries[i].child.nodeId] = i.int32

  var index = ViewIndex(parents: newSeq[int32](n), childStarts: newSeq[int32](n + 2),
    childList: newSeq[int32](n), siblingIndex: newSeq[int32](n), nodeIds: newSeq[uint](n),
    itemIndices: newSeq[int32](n), best: best.ensureMove)
  for i in 0..<n:
    index.nodeIds[i] = view.entries[i].nodeId
    index.itemIndices[i] = view.entries[i].index
  for i in 0..<n:
    let parent = owner.getOrDefault(view.entries[i].nodeId, -1'i32)
    index.parents[i] = parent
    inc index.childStarts[(if parent < 0: n else: parent.int) + 1]
  for g in 0..n:
    index.childStarts[g + 1] += index.childStarts[g]

  var fill = index.childStarts
  for i in 0..<n:
    let g = if index.parents[i] < 0: n else: index.parents[i].int
    index.childList[fill[g]] = i.int32
    index.siblingIndex[i] = fill[g] - index.childStarts[g]
    inc fill[g]

  index.expandable = newSeq[bool](n)
  for i in 0..<n:
    index.expandable[i] = index.childStarts[i + 1] > index.childStarts[i] or
      (canExpand != nil and canExpand(view.entries[i].item))

  if keyOf != nil:
    # Keys follow the ancestors in the tree, not in the view, so items with the same name in different
    # directories stay distinct in flat views and keys don't change when parents are filtered out.
    var prefixes = initTable[uint, string]()
    if not view.root.isNil:
      prefixes[view.root.nodeId] = ""
      var stack = @[view.root]
      while stack.len > 0:
        let current = stack.pop()
        let prefix = prefixes.getOrDefault(current.nodeId)
        let node = current.node.get
        for k in 0..<node.children.len:
          let child = node.children[k]
          prefixes[child.nodeId] = prefix & keyOf(node.items[node.childOf[k]]) & KeySeparator
          stack.add child
    index.keys = newSeq[string](n)
    for i in 0..<n:
      index.keys[i] = prefixes.getOrDefault(view.entries[i].nodeId) & keyOf(view.entries[i].item)

  view.index = Arc[ViewIndex].new(index.ensureMove)

proc narrow*[T](view: var ItemView[T], i: int): bool =
  ## Make the subtree of entry `i` the new root and reset the entries. Returns false if it has no subtree.
  let sub = view.entries[i].child
  if sub.isNil:
    return false
  view.root = sub # entries pointing into the old tree are rebuilt right away
  view.reset()
  return true

proc fork*[T](view: ItemView[T]): ItemView[T] =
  ## Explicit copy: shares the tree, copies only the entry list.
  result = ItemView[T](root: view.root, mode: view.mode, version: view.version, index: view.index,
    epoch: view.epoch)
  result.entries = newSeq[ItemRef[T]](view.entries.len)
  for i in 0..<view.entries.len:
    result.entries[i] = view.entries[i]
