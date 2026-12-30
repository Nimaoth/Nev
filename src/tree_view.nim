import std/[tables, strutils, math]
import nimsumtree/arc
import misc/[item_tree_filter, custom_async]
import nuigi
import nuigi/widgets/[tree_table, textfield]
from nuigi/widgets import tableColumnFill, button, slider
import misc/item_tree
import custom_widgets, config_provider
import input_handler/input_handler
import std/json, misc/jsonex
from nuigi/layout/flex import flexLayout, flexDirection, FlexDirectionRow, alignItems, FlexAlignCenter, flex

export tree_table.TreeTableOptions, tree_table.defaultTreeTableOptions

{.push gcsafe.}
{.push raises: [].}

## Reusable tree view: a search field on top of a tree table which renders an `ItemView`.
##
## The widget owns the view while it is displayed. To filter/sort on another thread use `takeView` to move
## the view out and `setView` to move the result back in. While the view is out the widget keeps rendering
## the rows it showed last (the model keeps a small cache of the rendered entries and the tree stays alive).
##
## The hierarchy shown is derived from the tree: an entry is a child of the entry which owns the node the
## entry lives in. Entries whose parent isn't part of the view (e.g. leaves only, or filtered out parents)
## are shown at the top level.
##
## Entries are linked by the view's `ViewIndex`. It is built with `ItemView.ensureIndex`, which should be
## called on the thread which filtered/sorted the view, so `setView` on the main thread stays O(1).
## `setView` builds it as a fallback if it is missing.
##
## Filtering and sorting (see `item_tree_filter`) run on a background thread: typing in the search field,
## `setFilterOptions` and `setTree` start (or restart) a job which takes the view, and the result is moved
## back in when done. Use `setTree` rather than `setView` to display a tree, since it never does O(n) work on the
## calling thread. What is matched, shown and how it is sorted is configured with `setFilterOptions`.
##
## The tree is shared, not owned: it can be mutated in place (see `item_tree_gate`, mutations have to go
## through `requestTreeMutation`) while several `TreeView`s display it. A job counts as a search in the gate,
## so the widget doesn't start one while `searchesAllowed()` is false, it waits for the tree-changed
## notification instead. After a mutation the view is stale (its `ItemRef`s must not be dereferenced), the
## widget then renders the copies of the rows it cached when they were rendered from a fresh view, and
## refilters with the current search text and options. Call `close` when the widget isn't used anymore.
##
## Nodes stay expanded across such mutations if the items have names: pass `keyOf` and the entries are
## identified by the path of the names of their ancestors (`ViewIndex.keys`) instead of their location in
## the tree, so replacing a subtree (`setChild`) doesn't collapse it. With `canExpand` items without children
## can show an expand chevron, e.g. directories which are loaded when they are expanded, see
## `onExpansionChanged`.

type
  TreeViewRow* = object
    cursor*: TreeCursor
    index*: int ## Index of the visible row.
    depth*: int ## 0 for top level rows.
    position*: int ## Position of the entry in the view.
    hasChildren*: bool ## Whether there are entries below this one in the view.
    expandable*: bool ## Whether the row can be expanded, see `ViewIndex.expandable`.
    key*: string ## Key path of the entry, see `ViewIndex.keys`.
    score*: float32 ## Normalized score from the last filter (see `ItemScorer`), `NoMatch` if the item didn't match.
    match*: ItemMatch ## Matched characters for the query of the last filter, nil without query or highlighter.

  TreeViewRowRenderer*[T] = proc(b: var UiBuilder, item: T, row: TreeViewRow) {.gcsafe, raises: [].}

  TreeViewExpansionChanged*[T] = proc(item: T, keyPath: seq[string], expanded: bool) {.gcsafe, raises: [].}

  CachedRow[T] = object
    ## Copy of everything needed to render a row, independent of the tree which may change.
    item: T
    key: string
    position: int32
    score: float32
    hasChildren: bool
    expandable: bool
    frame: int
    match: ItemMatch # Computed lazily when the row is rendered, nil if not computed yet

  ItemTreeModelBase* = ref object of RootObj
    index: Arc[ViewIndex] # Shared with the view, so it stays usable while the view is away or stale
    renderRowImpl: proc(m: ItemTreeModelBase, b: var UiBuilder, cursor: TreeCursor, index: int) {.nimcall, gcsafe, raises: [].}

  ItemTreeModel*[T] = ref object of ItemTreeModelBase
    view: ItemView[T]
    cache: Table[int32, CachedRow[T]] # Filled from the view whenever a row is rendered
    frame: int
    renderRow: TreeViewRowRenderer[T]
    highlighter: ItemHighlighter[T]
    matchQuery: string # Query which produced `view`, the search text may already have moved on

  ItemViewCursor* = ref object of TreeCursor
    model: ItemTreeModelBase
    pos: int32 ## Position in the view, -1 for the virtual root.

  TreeView*[T] = ref object
    id: string
    model: ItemTreeModel[T]
    cursor: ItemViewCursor
    table: TreeTable
    renderRow: TreeViewRowRenderer[T]
    options*: TreeTableOptions
    showSearch*: bool = true
    showOptions*: bool = true ## Gear button next to the search field which opens the filter/sort/display options.
    optionsOpen*: bool
    minScoreSlider: float32 = 0.5 # Needs a stable address, the slider derives its id from it
    searchHint*: string = "Search..."
    search*: string
    searchNodeId: UiNodeId
    inputHandler: EventHandler
    onSearchChanged*: proc(text: string) {.gcsafe, raises: [].}
    onViewChanged*: proc() {.gcsafe, raises: [].} ## Called when a filter job delivered a new view, e.g. to request a redraw.
    expandAllOnTree*: bool ## Expands every node when a tree passed to `setTree` is displayed.
    onExpansionChanged*: TreeViewExpansionChanged[T]
      ## Called, on the UI thread, when a row is expanded or collapsed. `keyPath` is the key of the row split at
      ## `KeySeparator` (root first). Not called for rows whose item isn't known (never rendered while the view
      ## was away). May call `requestTreeMutation`, e.g. to load the children of a directory.
    scorer*: ItemScorer[T] ## Nil matches everything.
    highlighter: ItemHighlighter[T] ## See `setMatcher`.
    keyOf*: ItemKeyProc[T] ## Nil identifies entries by their location in the tree.
    canExpand*: ItemCanExpandProc[T]
    filterOptions: FilterOptions
    filtering: bool
    refilterRequested: bool
    needsAutoExpand: bool # The next result should expand the parents of the best matches
    waiting: bool # runFilter waits for `searchesAllowed()`
    startEvent: AsyncEvent
    closed: bool
    treeListener: int
    job: FilterJob[T]
    pendingView: ItemView[T] # Handed to `runFilter`, which moves it out
    pendingTree: ItemTree[T] # Replaces the filtered tree when set while a job is running
    pendingExpand: seq[int32] # Entries whose parents get expanded when the table is built next
    pendingExpandAll: bool # Expands every node when the table is built next, see `expandAllOnTree`
    pendingReveal: string # Key of an entry which gets its parents expanded and scrolled into view, see `reveal`

const
  RootKey = $KeySeparator & "root" # Can't be the key of an item
  CacheLimit = 4096

# Model index

func group(m: ItemTreeModelBase, pos: int32): int = (if pos < 0: m.index.get.parents.len else: pos.int)

func parentOf(m: ItemTreeModelBase, pos: int32): int32 = m.index.get.parents[pos]

func childCountOf(m: ItemTreeModelBase, pos: int32): int =
  let g = m.group(pos)
  (m.index.get.childStarts[g + 1] - m.index.get.childStarts[g]).int

func childAt(m: ItemTreeModelBase, pos: int32, i: int): int32 =
  m.index.get.childList[m.index.get.childStarts[m.group(pos)] + i.int32]

proc keyAt(m: ItemTreeModelBase, pos: int32): string =
  ## Depends only on the shared index, so it doesn't change when the view is moved away or replaced.
  ## Keys which change for an existing cursor corrupt the bookkeeping of the tree table.
  if m.index.get.keys.len > 0:
    return m.index.get.keys[pos]
  $m.index.get.nodeIds[pos] & ":" & $m.index.get.itemIndices[pos]

proc hasKey(m: ItemTreeModelBase, pos: int32, key: string): bool =
  if m.index.get.keys.len > 0:
    return m.index.get.keys[pos] == key
  m.keyAt(pos) == key

proc fillRow[T](m: ItemTreeModel[T], pos: int32): bool =
  ## Makes sure `m.cache[pos]` is up to date. Entries of the view are only dereferenced while the view is
  ## present and fresh, otherwise the cached copy is used. Returns false if there is none.
  if pos < 0 or pos >= m.index.get.parents.len:
    return false
  if not m.view.isMovedFrom and not m.view.isStale and m.view.isValidIndex(pos):
    let r = m.view[pos]
    var match: ItemMatch = nil
    m.cache.withValue(pos, old):
      match = old[].match
    m.cache[pos] = CachedRow[T](
      match: match,
      item: r.item,
      key: m.keyAt(pos),
      position: pos,
      score: r.score,
      hasChildren: m.childCountOf(pos) > 0,
      expandable: m.index.get.expandable[pos],
      frame: m.frame,
    )
    return true
  m.cache.withValue(pos, entry):
    entry[].frame = m.frame
    return true
  return false

proc beginFrame[T](m: ItemTreeModel[T]) =
  inc m.frame
  if m.cache.len > CacheLimit:
    var stale: seq[int32] = @[]
    for pos in m.cache.keys:
      if m.cache[pos].frame < m.frame - 1:
        stale.add pos
    for pos in stale:
      m.cache.del(pos)

proc itemAt[T](m: ItemTreeModel[T], pos: int32, item: var T): bool =
  if m.fillRow(pos):
    m.cache.withValue(pos, entry):
      item = entry[].item
      return true
  return false

proc renderRowImpl[T](m: ItemTreeModelBase, b: var UiBuilder, cursor: TreeCursor, index: int) =
  let model = ItemTreeModel[T](m)
  let c = ItemViewCursor(cursor)
  if not model.fillRow(c.pos):
    # View is away or stale and this row wasn't rendered before
    b.node:
      discard b.fillX().height(14)
    return

  model.cache.withValue(c.pos, entry):
    if entry[].match.isNil and model.highlighter != nil and model.matchQuery.len > 0:
      # Only rows which are rendered get matched, the result is cached with the row.
      entry[].match = model.highlighter(entry[].item, model.matchQuery)
    let row = TreeViewRow(
      match: entry[].match,
      cursor: cursor,
      index: index,
      depth: max(0, cursor.path.len - 1),
      position: entry[].position.int,
      hasChildren: entry[].hasChildren,
      expandable: entry[].expandable,
      key: entry[].key,
      score: entry[].score,
    )
    model.renderRow(b, entry[].item, row)

proc newModel[T](renderRow: TreeViewRowRenderer[T], view: sink ItemView[T], keyOf: ItemKeyProc[T],
    canExpand: ItemCanExpandProc[T], highlighter: ItemHighlighter[T] = nil, matchQuery = ""): ItemTreeModel[T] =
  result = ItemTreeModel[T](view: view.ensureMove, renderRow: renderRow, highlighter: highlighter,
    matchQuery: matchQuery)
  result.renderRowImpl = renderRowImpl[T]
  # O(1) if whoever filtered/sorted the view built the index already
  result.view.ensureIndex(keyOf = keyOf, canExpand = canExpand)
  result.index = result.view.viewIndex

# Cursor

proc rootCursor(m: ItemTreeModelBase): ItemViewCursor =
  ItemViewCursor(model: m, pos: -1)

method clone*(c: ItemViewCursor): TreeCursor {.gcsafe, raises: [].} =
  ItemViewCursor(model: c.model, pos: c.pos, fieldName: c.fieldName, index: c.index, path: c.path)

method cursorKey*(c: ItemViewCursor): string {.gcsafe, raises: [].} =
  if c.pos < 0:
    return RootKey
  return c.model.keyAt(c.pos)

method childCount*(c: ItemViewCursor): int {.gcsafe, raises: [].} =
  c.model.childCountOf(c.pos)

method isExpandable*(c: ItemViewCursor): bool {.gcsafe, raises: [].} =
  if c.pos < 0:
    return c.model.childCountOf(c.pos) > 0
  c.model.index.get.expandable[c.pos]

method enterChild*(c: ItemViewCursor): bool {.gcsafe, raises: [].} =
  if c.model.childCountOf(c.pos) == 0:
    return false
  c.pos = c.model.childAt(c.pos, 0)
  c.index = 0
  c.path.add 0
  return true

proc moveBy(c: ItemViewCursor, count: int): bool =
  if c.pos < 0:
    return false
  let parent = c.model.parentOf(c.pos)
  let newIndex = c.index + count
  if newIndex < 0 or newIndex >= c.model.childCountOf(parent):
    return false
  c.pos = c.model.childAt(parent, newIndex)
  c.index = newIndex
  c.path[^1] = newIndex
  return true

method moveNext*(c: ItemViewCursor, count: int = 1): bool {.gcsafe, raises: [].} = c.moveBy(count)
method movePrev*(c: ItemViewCursor, count: int = 1): bool {.gcsafe, raises: [].} = c.moveBy(-count)

method exitChild*(c: ItemViewCursor): bool {.gcsafe, raises: [].} =
  if c.pos < 0:
    return false
  c.pos = c.model.parentOf(c.pos)
  c.path.setLen(c.path.len - 1)
  c.index = if c.path.len > 0: c.path[^1] else: 0
  return true

proc findChildByKey(c: ItemViewCursor, key: string, hint: int): int =
  let count = c.model.childCountOf(c.pos)
  if hint >= 0 and hint < count and c.model.hasKey(c.model.childAt(c.pos, hint), key):
    return hint
  for i in 0..<count:
    if c.model.hasKey(c.model.childAt(c.pos, i), key):
      return i
  return -1

proc childCursor(c: ItemViewCursor, i: int): ItemViewCursor =
  var path = c.path
  path.add i
  ItemViewCursor(model: c.model, pos: c.model.childAt(c.pos, i), index: i, path: path)

method resolveChild*(c: ItemViewCursor, child: TreeCursor): TreeCursor {.gcsafe, raises: [].} =
  let found = c.findChildByKey(child.cursorKey(), child.index)
  if found < 0:
    return nil
  return c.childCursor(found)

method resolveChildKey*(c: ItemViewCursor, key: string, indexHint: int): TreeCursor {.gcsafe, raises: [].} =
  let found = c.findChildByKey(key, indexHint)
  if found < 0:
    return nil
  return c.childCursor(found)

# Widget

proc renderTreeViewRow(b: var UiBuilder, cursor: TreeCursor, index: int) {.nimcall, gcsafe, raises: [].} =
  let c = ItemViewCursor(cursor)
  c.model.renderRowImpl(c.model, b, cursor, index)

proc handleExpansionChanged[T](self: TreeView[T], cursor: TreeCursor, expanded: bool) =
  if self.onExpansionChanged == nil or not (cursor of ItemViewCursor):
    return
  let c = ItemViewCursor(cursor)
  if c.pos < 0:
    return
  var item: T
  if ItemTreeModel[T](c.model).itemAt(c.pos, item):
    self.onExpansionChanged(item, c.model.keyAt(c.pos).split(KeySeparator), expanded)

proc onTreeChanged[T](self: TreeView[T])

proc newTreeView*[T](id: string, renderRow: TreeViewRowRenderer[T], keyOf: ItemKeyProc[T] = nil,
    canExpand: ItemCanExpandProc[T] = nil): TreeView[T] =
  ## Rows keep their expansion state as long as the tree stays the same. Without `keyOf` items are identified
  ## by their location in the tree, with it by the names of their ancestors and themselves, which survives
  ## replacing subtrees. Subscribes to tree changes, call `close` when done with the widget.
  let self = TreeView[T](id: id, renderRow: renderRow, options: defaultTreeTableOptions(), keyOf: keyOf,
    canExpand: canExpand)
  result = self
  result.options.columns = @[tableColumnFill()]
  result.options.expandCollapseButtons = false
  result.model = newModel[T](renderRow, ItemView[T](), keyOf, canExpand)
  result.cursor = result.model.rootCursor()
  result.table = newTreeTable(result.cursor)
  result.startEvent = newAsyncEvent()
  result.table.onExpansionChanged = proc(cursor: TreeCursor, expanded: bool) {.gcsafe, raises: [].} =
    self.handleExpansionChanged(cursor, expanded)
  result.treeListener = subscribeTreeChanged(proc() {.gcsafe, raises: [].} = self.onTreeChanged())

proc installView[T](self: TreeView[T], view: sink ItemView[T], matchQuery: string) =
  ## `matchQuery` is the query `view` was filtered with, matched characters are computed for it.
  self.model = newModel[T](self.renderRow, view.ensureMove, self.keyOf, self.canExpand, self.highlighter,
    matchQuery)
  self.cursor = self.model.rootCursor()

proc setView*[T](self: TreeView[T], view: sink ItemView[T]) =
  ## Takes ownership of `view` and displays it.
  self.installView(view.ensureMove, self.search)
  self.pendingExpand = self.model.index.get.best

proc takeView*[T](self: TreeView[T]): ItemView[T] =
  ## Moves the view out, e.g. to filter it on a background thread. The widget keeps showing the last
  ## rendered rows until `setView` is called.
  result = move(self.model.view)

func table*[T](self: TreeView[T]): TreeTable = self.table
  ## The table holding the expansion state, e.g. to save and restore it with `tree_table_session`.

func hasView*[T](self: TreeView[T]): bool = not self.model.view.isMovedFrom

func isFiltering*[T](self: TreeView[T]): bool = self.filtering

proc getEventHandlers*[T](self: TreeView[T], focusedNode: UiNodeId): seq[EventHandler] =
  ## Returns a handler which consumes all input while the search field is focused, so editor key bindings
  ## don't apply. Call from `View.getEventHandlersImpl` with the focused node of the ui builder.
  if focusedNode == noneNodeId() or focusedNode != self.searchNodeId:
    return @[]
  if self.inputHandler == nil:
    let settings = ConfigStore.new("tree-view-input", "", settings = %%*{
      "input.tree-view-search.consume-all-input": true})
    let config = EventHandlerConfig(context: "tree-view-search", settings: settings)
    assignEventHandler(self.inputHandler, config):
      discard
  @[self.inputHandler]

func filterOptions*[T](self: TreeView[T]): FilterOptions = self.filterOptions

proc isStale*[T](self: TreeView[T]): bool =
  ## True if the displayed view predates the last tree mutation. The widget then renders cached rows only.
  self.hasView and self.model.view.isStale

proc runFilter[T](self: TreeView[T]) {.async: (raises: []).} =
  var current = move(self.pendingView)
  var autoExpand = false
  var jobQuery = ""
  while true:
    # A mutation is pending until the running searches have ended, the tree-changed notification wakes us.
    while not self.closed and not searchesAllowed():
      self.waiting = true
      self.startEvent.clear()
      try:
        await self.startEvent.wait()
      except CancelledError:
        discard
      self.waiting = false
    if self.closed:
      break

    self.refilterRequested = false
    autoExpand = autoExpand or self.needsAutoExpand
    self.needsAutoExpand = false
    if not self.pendingTree.isNil:
      current = emptyItemView(self.pendingTree)
      self.pendingTree = ItemTree[T]()

    jobQuery = self.search
    let job = newFilterJob[T](move(current), jobQuery, self.scorer, self.filterOptions, self.keyOf,
      self.canExpand)
    self.job = job
    try:
      await job.wait()
    except CancelledError:
      discard
    self.job = nil
    current = job.takeView()
    let completed = job.completed
    job.destroy()

    if self.closed:
      break
    if self.refilterRequested or not completed or current.isStale:
      continue # The query, options or tree changed meanwhile, the result would be stale.
    break

  self.filtering = false
  if self.closed:
    return
  self.installView(move(current), jobQuery)
  if autoExpand and self.expandAllOnTree:
    self.pendingExpandAll = true
  elif autoExpand:
    self.pendingExpand = self.model.index.get.best
  if self.onViewChanged != nil:
    self.onViewChanged()

proc startFilter[T](self: TreeView[T]) =
  ## `refilter` without requesting that the best matches get expanded, used after the tree was mutated.
  if self.closed:
    return
  if self.filtering:
    self.refilterRequested = true
    if self.job != nil:
      self.job.cancel()
    return
  if not self.hasView:
    return
  self.filtering = true
  self.pendingView = self.takeView()
  asyncSpawn self.runFilter()

proc refilter*[T](self: TreeView[T]) =
  ## Filters and sorts the view again with the current search text and options on a background thread.
  ## If a job is already running it is cancelled and restarted with the new parameters. Expands the parents of
  ## the best matches when done, see `FilterOptions.trackBest`.
  self.needsAutoExpand = true
  self.startFilter()

proc onTreeChanged[T](self: TreeView[T]) =
  ## A mutation of a tree was applied. Called by the gate with no search in flight.
  if self.closed:
    return
  if self.waiting:
    self.startEvent.fire()
  elif self.filtering:
    self.refilterRequested = true # The job in flight (if any) is already over, it can't use the new tree state
  elif self.isStale:
    self.startFilter() # Coalesced: further notifications just set `refilterRequested`

proc close*[T](self: TreeView[T]) =
  ## Stops listening to tree changes and cancels filtering. The widget must not be used afterwards.
  if self.closed:
    return
  self.closed = true
  unsubscribeTreeChanged(self.treeListener)
  self.table.onExpansionChanged = nil
  self.onViewChanged = nil
  self.onExpansionChanged = nil
  self.pendingView = ItemView[T]()
  self.pendingTree = ItemTree[T]()
  if self.job != nil:
    self.job.cancel()
  if self.waiting:
    self.startEvent.fire()

proc setMatcher*[T](self: TreeView[T], matcher: ItemMatcher[T]) =
  ## Sets the scorer used for filtering (background thread) and the highlighter which computes the matched
  ## characters of visible rows (main thread, cached per row). `refilter` afterwards if there is a search text.
  self.scorer = matcher.scorer
  self.highlighter = matcher.highlighter
  self.model.highlighter = matcher.highlighter
  for entry in self.model.cache.mvalues:
    entry.match = nil

func matchPositions*(row: TreeViewRow, field: MatchField): seq[int] =
  ## Byte offsets of the matched characters of `field`, empty if nothing matched.
  row.match.positions(field)

proc matchRuns*(text: string, positions: openArray[int], color: UiColor): seq[UiTextStyleRun] =
  ## Text style runs which color the matched characters, for `textRuns`.
  for span in matchSpans(text, positions):
    result.add UiTextStyleRun(start: span.start, length: span.length, fields: {UiTextStyleField.Color},
      color: color)

proc setFilterOptions*[T](self: TreeView[T], options: FilterOptions) =
  ## Changes what is matched, displayed and how it is sorted, and refilters.
  if options != self.filterOptions:
    self.filterOptions = options
    self.refilter()

proc setTree*[T](self: TreeView[T], tree: ItemTree[T], autoExpand = true) =
  ## Displays `tree`, filtered by the current search text. The previous rows stay visible until the
  ## background thread is done, so nothing linear happens on the calling thread. The tree is shared, not
  ## owned: it can be mutated in place through `requestTreeMutation`, the widget refilters then.
  ## With `autoExpand` the parents of the best matches are expanded and everything else collapsed, pass false
  ## when only the contents of the same tree changed, so the expansion state is kept while searching.
  if self.closed:
    return
  if autoExpand:
    self.needsAutoExpand = true
  if self.filtering:
    self.pendingTree = tree
    self.refilterRequested = true
    if self.job != nil:
      self.job.cancel()
    return
  self.filtering = true
  self.pendingView = emptyItemView(tree)
  asyncSpawn self.runFilter()

proc expandAll*[T](self: TreeView[T]) =
  self.table.cursor = self.cursor # The table only picks up a new cursor when it is built
  self.table.expandAll()

func view*[T](self: TreeView[T]): lent ItemView[T] =
  assert self.hasView
  self.model.view

proc reveal*[T](self: TreeView[T], keyPath: openArray[string]) =
  ## Expands the parents of the entry at `keyPath` and scrolls it into view. Directories which have to be loaded
  ## first (`onExpansionChanged`) are waited for. The request is dropped when the search text changes. Needs `keyOf`.
  self.pendingReveal = keyPath.join($KeySeparator)
  if self.onViewChanged != nil:
    self.onViewChanged()

proc applyPendingReveal[T](self: TreeView[T]) =
  if self.pendingReveal.len == 0 or self.filtering or not self.hasView:
    return
  let m = self.model
  let keys {.cursor.} = m.index.get.keys
  var positions: Table[string, int32]
  for pos in 0 ..< keys.len:
    positions[keys[pos]] = pos.int32

  let target = self.pendingReveal
  var parts = target.split(KeySeparator)
  self.table.cursor = self.cursor # The table only picks up a new cursor when it is built
  self.table.refreshRenderedNodes()
  self.table.expandNode(self.cursor)
  for i in 0 ..< parts.len:
    let key = parts[0..i].join($KeySeparator)
    if key notin positions:
      return # Not loaded yet
    let pos = positions[key]
    var chain: seq[int32] = @[pos]
    var p = m.parentOf(pos)
    while p >= 0:
      chain.add p
      p = m.parentOf(p)
    var path: seq[int]
    for k in countdown(chain.high, 0):
      path.add m.index.get.siblingIndex[chain[k]].int
    let cursor = ItemViewCursor(model: m, pos: pos, index: path[^1], path: path)
    if i == parts.high:
      self.table.scrollToCursor(cursor)
      self.pendingReveal = ""
      return
    self.table.expandNode(cursor)

proc applyPendingExpand[T](self: TreeView[T]) =
  ## Collapses everything and expands the parents of the best matches (see `FilterOptions.trackBest`).
  if self.pendingExpand.len == 0:
    return
  let best = move(self.pendingExpand)
  self.pendingExpand = @[]
  let m = self.model

  self.table.cursor = self.cursor # The table only picks up a new cursor when it is built
  self.table.refreshRenderedNodes()
  self.table.collapseAll()
  self.table.expandNode(self.cursor)
  for pos in best:
    var chain: seq[int32]
    var p = m.parentOf(pos)
    while p >= 0:
      chain.add p
      p = m.parentOf(p)

    var path: seq[int]
    for k in countdown(chain.high, 0):
      path.add m.index.get.siblingIndex[chain[k]].int
      self.table.expandNode(ItemViewCursor(model: m, pos: chain[k], index: path[^1], path: path))

const
  AutoExpandBestCount = 3
  ScopeLabels: array[FilterScope, string] = ["Leaves only", "All nodes"]
  DisplayLabels: array[FilterDisplay, string] = ["Matches only", "With parents"]
  SortLabels: array[SortMode, string] = ["None", "Global", "Per node"]
  OptionsGearIcon = smallIconSvg(
    "M12 9 A3 3 0 1 0 12 15 A3 3 0 1 0 12 9 M12 5 A7 7 0 1 0 12 19 A7 7 0 1 0 12 5 " &
    "M12 2 V5 M12 19 V22 M2 12 H5 M19 12 H22 M4.9 4.9 L7 7 M17 17 L19.1 19.1 M4.9 19.1 L7 17 M17 7 L19.1 4.9")
  ClearSearchIcon = smallIconSvg("M6 6 L18 18 M18 6 L6 18")

func popupSpacing(b: UiBuilder, graphical, terminal: float32): float32 =
  if b.backendType == UiBackendType.Terminal: terminal else: graphical

proc popupGap(b: var UiBuilder, graphical: float32, terminal = 0.0'f32): var UiBuilder {.discardable.} =
  discard b.gap(b.popupSpacing(graphical, terminal))
  b

proc popupPaddingX(b: var UiBuilder, graphical: float32, terminal = 0.0'f32): var UiBuilder {.discardable.} =
  discard b.paddingX(b.popupSpacing(graphical, terminal))
  b

proc popupPaddingY(b: var UiBuilder, graphical: float32, terminal = 0.0'f32): var UiBuilder {.discardable.} =
  discard b.paddingY(b.popupSpacing(graphical, terminal))
  b

proc popupBorder(b: var UiBuilder, graphical: float32, terminal = 1.0'f32): var UiBuilder {.discardable.} =
  discard b.borderWidth(b.popupSpacing(graphical, terminal))
  b
proc optionChoice[E: enum](b: var UiBuilder, title: string, current: E, labels: array[E, string]): E =
  result = current
  b.layoutHorizontal:
    discard b.fit().popupGap(4)
    b.node:
      discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text(title)
    for value in E:
      let label = if value == current: "[" & labels[value] & "]" else: labels[value]
      if b.button(label):
        result = value

proc buildOptionsPopup[T](b: var UiBuilder, self: TreeView[T], anchorX, anchorY, gearWidth, gearHeight: float32,
    popupIndex: var int) =
  var options = self.filterOptions
  b.withParent(b.overlays):
    b.layoutVertical(self.id & "-options"):
      popupIndex = b.currentNodeIndex
      discard b.fit().fillBackground().styleIndex(UiStyleIndexMenu)
        .popupBorder(1, 0).popupPaddingX(6, 1).popupPaddingY(4, 0).popupGap(4, 0)
        .offsets(anchorX + gearWidth, anchorY + gearHeight, 0, 0)
        .pivot(1, 0).finishAnchors()

      options.scope = b.optionChoice("Match:", options.scope, ScopeLabels)
      options.display = b.optionChoice("Display:", options.display, DisplayLabels)
      options.sort = b.optionChoice("Sort:", options.sort, SortLabels)

      b.layoutHorizontal:
        discard b.fit().popupGap(4)
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text("Filtering:")
        if b.button(if options.enabled: "[On]" else: "[Off]"):
          options.enabled = not options.enabled
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text("Auto expand best:")
        if b.button(if options.trackBest > 0: "[On]" else: "[Off]"):
          options.trackBest = if options.trackBest > 0: 0 else: AutoExpandBestCount
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text("Expand matches:")
        if b.button(if options.expandMatches: "[On]" else: "[Off]"):
          options.expandMatches = not options.expandMatches

      b.layoutHorizontal:
        discard b.fit().popupGap(4)
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexMutedText)).text(
            "Min score: " & formatFloat(options.minScore, ffDecimal, 2))
        if b.slider(self.minScoreSlider, -1, 1, 0.5):
          options.minScore = self.minScoreSlider

      if options.effectiveSort != options.sort:
        b.node:
          discard b.fit().textStyleIndex(int(UiStyleIndexSmallText)).text(
            "Global sort can't show parents, sorting per node instead")

  if options != self.filterOptions:
    self.setFilterOptions(options)
    if self.onViewChanged != nil:
      self.onViewChanged()

proc build*[T](b: var UiBuilder, self: TreeView[T]) =
  self.model.beginFrame()
  self.applyPendingExpand()
  if self.pendingExpandAll:
    self.pendingExpandAll = false
    self.expandAll()
  self.applyPendingReveal()
  b.layoutVertical(self.id):
    discard b.fillX().fillY()
    if self.showSearch:
      let before = self.search
      var gearIndex = -1
      b.node(self.id & "-search"):
        discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
          .alignItems(FlexAlignCenter).popupGap(4)
        let fieldIndex = b.nodes.len
        discard b.textField(self.search, self.searchHint)
        self.searchNodeId = b.nodes[fieldIndex].id
        # textField is sized to its content, so let it take the space left of the gear instead
        b.withParent(fieldIndex):
          discard b.fitX(false).flex(1, 1, 0).minWidth(0).maskChildren()
        if self.search.len > 0 and b.wasHovered(fieldIndex, includeChildren = true):
          let terminal = b.backendType == UiBackendType.Terminal
          let clearWidth = if terminal: 2.0'f32 else: 22.0'f32
          let clearHeight = if terminal: 1.0'f32 else: 18.0'f32
          let clearPad = if terminal: 0.0'f32 else: 3.0'f32
          b.withParent(fieldIndex):
            b.node:
              b.debugName("search-clear")
              discard b.anchors(1, 0.5'f32, 1, 0.5'f32).offsets(-clearWidth - clearPad, -clearHeight * 0.5'f32,
                -clearPad, clearHeight * 0.5'f32).finishAnchors()
              if b.smallIconButton("Clear search", ClearSearchIcon, "x"):
                self.search = ""
                discard b.requestFocus(self.searchNodeId)
        if self.showOptions:
          gearIndex = b.nodes.len
          if b.smallIconButton("Filter options", OptionsGearIcon, "⚙", active = self.optionsOpen):
            self.optionsOpen = not self.optionsOpen
            if self.onViewChanged != nil:
              self.onViewChanged()
      if self.search != before:
        self.pendingReveal = ""
        if self.onSearchChanged != nil:
          self.onSearchChanged(self.search)
        self.refilter()

      if self.optionsOpen and gearIndex >= 0:
        let terminal = b.backendType == UiBackendType.Terminal
        let gearWidth = if terminal: 2.0'f32 else: 22.0'f32
        let gearHeight = if terminal: 1.0'f32 else: 18.0'f32
        let anchor = b.absoluteNodePosPrev(b.nodes[gearIndex].id, gearIndex)
        var popupIndex = -1
        b.buildOptionsPopup(self, anchor.x, anchor.y, gearWidth, gearHeight, popupIndex)
        let input = b.frameCtx.input
        if KeyEscape in input.keysPressed or
            (MouseLeft in input.mousePressed and popupIndex >= 0 and
              not b.wasHovered(popupIndex, includeChildren = true) and
              not b.wasHovered(gearIndex, includeChildren = true)):
          self.optionsOpen = false
          if self.onViewChanged != nil:
            self.onViewChanged()

    b.layoutVertical(self.id & "-rows"):
      discard b.fillX().fillY()
      var options = self.options
      options.hideRoot = true
      b.treeTable(self.table, self.cursor, options, renderTreeViewRow)
