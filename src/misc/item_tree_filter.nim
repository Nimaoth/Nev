import std/[algorithm, atomics, os]
import nimsumtree/arc
import misc/[item_tree, fuzzy_matching, custom_async]

export item_tree

{.push gcsafe.}
{.push raises: [].}

## Filtering and sorting of an `ItemView`, meant to run on a background thread.
##
## `filterAndSort` rebuilds the entries of a view from its tree, so it doesn't depend on previous
## results. Three independent choices control the result:
##
## - `scope`: which items are matched against the query (leaves only, or also intermediate nodes).
## - `display`: show only the matched items, or additionally the parents of matched items.
## - `sort`: keep the tree order, sort all entries by score, or sort the children of each parent separately.
##
## Global sorting can't be combined with showing parents (the same parent would have to appear in several
## places), so it falls back to per node sorting, see `effectiveSort`.
##
## Items which are matched via `AllNodes` and have matching descendants are nested like in the tree, so with
## per node sorting a parent is ranked by the best score in its subtree.

const NoMatch* = float32.low

type
  FilterScope* = enum
    LeavesOnly ## Only items without children are matched.
    AllNodes ## Every item is matched, including intermediate nodes.

  FilterDisplay* = enum
    MatchesOnly ## Only matched items are shown. Without their parents the entries are shown flat.
    WithParents ## Parents of matched items are shown as well, even if they don't match themselves.

  SortMode* = enum
    NoSort ## Keep the order of the tree.
    GlobalSort ## Sort all entries by score.
    PerNodeSort ## Keep the hierarchy and sort the children of each parent by score. Parents are ranked by their best descendant.

  FilterOptions* = object
    enabled*: bool = true ## When false nothing is dropped. Items are still scored (if there is a query) and sorted.
    scope*: FilterScope = LeavesOnly
    display*: FilterDisplay = MatchesOnly
    sort*: SortMode = GlobalSort
    minScore*: float32 = 0.5 ## Matches with a lower (normalized, see `ItemScorer`) score are dropped.
    expandMatches*: bool = true ## Also show all descendants of matched nodes (collapsed), even if they don't match, so matches can be expanded fully.
    trackBest*: int = 0 ## Number of best matches to record in `ViewIndex.best`, e.g. to expand their parents.

  ItemScorer*[T] = proc(item: T, query: string): float32 {.gcsafe, raises: [].}
    ## Returns `NoMatch` if the item doesn't match. Higher is better. The raw scores of all candidates are
    ## normalized before `minScore` is applied and before they are stored in the entries: positive scores are
    ## divided by the highest, negative ones by the lowest, so matches end up in [-1, 1] and zero stays zero.
    ## Not called for empty queries, everything matches with score 0 then. A nil scorer matches everything.

func effectiveSort*(options: FilterOptions): SortMode =
  if options.sort == GlobalSort and options.display == WithParents:
    PerNodeSort
  else:
    options.sort

proc fuzzyScorer*[T](text: proc(item: T): string {.gcsafe, raises: [].},
    config: FuzzyMatchConfig = FuzzyMatchConfig()): ItemScorer[T] =
  ## Fuzzy matches the query against `text(item)`.
  return proc(item: T, query: string): float32 =
    let (score, matched) = matchFuzzy(query, text(item), config)
    if matched: score.float32 else: NoMatch

type
  MatchField* = int
    ## Identifies a piece of text of an item (e.g. a column), chosen by whoever creates the matcher.

  FieldMatch* = object
    field*: MatchField
    positions*: seq[int] ## Sorted byte offsets of the matched characters in the text of the field.

  ItemMatch* = ref object
    fields*: seq[FieldMatch] ## Only fields which matched.

  ItemHighlighter*[T] = proc(item: T, query: string): ItemMatch {.gcsafe, raises: [].}
    ## Computes which characters match, for display. Meant to run on the main thread for visible items only,
    ## the background job just scores (see `ItemScorer`). Not called for empty queries.

  FuzzyField*[T] = object
    id*: MatchField
    text*: proc(item: T): string {.gcsafe, raises: [].}
    config*: FuzzyMatchConfig
    weight*: float32 = 1.0

  ItemMatcher*[T] = object
    scorer*: ItemScorer[T]
    highlighter*: ItemHighlighter[T]

func positions*(m: ItemMatch, field: MatchField): seq[int] =
  ## Empty if there is no match or the field didn't match.
  if m.isNil:
    return @[]
  for f in m.fields:
    if f.field == field:
      return f.positions
  @[]

proc fuzzyMatcher*[T](fields: openArray[FuzzyField[T]]): ItemMatcher[T] =
  ## Fuzzy matches the whole query against each field independently. An item matches if any field does, its
  ## score is the best weighted field score. The scorer and the highlighter use the same fields and configs.
  let fields = @fields
  result.scorer = proc(item: T, query: string): float32 =
    result = NoMatch
    for field in fields:
      let (score, matched) = matchFuzzy(query, field.text(item), field.config)
      if matched:
        result = max(result, score.float32 * field.weight)
  result.highlighter = proc(item: T, query: string): ItemMatch =
    let match = ItemMatch()
    for field in fields:
      var positions: seq[int]
      let (_, matched) = matchFuzzy(query, field.text(item), positions, true, field.config)
      if matched and positions.len > 0:
        match.fields.add FieldMatch(field: field.id, positions: positions)
    return match

proc matchSpans*(text: string, positions: openArray[int]): seq[tuple[start, length: int32]] =
  ## Merges adjacent byte offsets into ranges, e.g. to build text style runs. Offsets outside `text` are
  ## skipped. Multi-byte characters are matched byte by byte, so all their bytes end up in the same range.
  var prev = -2
  for pos in positions:
    if pos < 0 or pos >= text.len:
      continue
    if pos == prev + 1 and result.len > 0:
      inc result[^1].length
    elif pos > prev:
      result.add (start: pos.int32, length: 1'i32)
    else:
      continue
    prev = pos

type
  Collector[T] = object
    query: string
    scorer: ItemScorer[T]
    options: FilterOptions
    cancel: ptr Atomic[bool]
    counter: int
    cancelled: bool
    entries: seq[ItemRef[T]]
    bestRefs: seq[ItemRef[T]] # Best real matches, best first
    scores: seq[float32] # Raw scores of the candidates in visiting order
    scoreIndex: int
    maxScore: float32
    lowestScore: float32

proc trackBest[T](c: var Collector[T], r: ItemRef[T], score: float32) =
  let limit = c.options.trackBest
  if limit <= 0:
    return
  if c.bestRefs.len >= limit and score <= c.bestRefs[^1].score:
    return
  var r = r
  r.score = score
  var pos = c.bestRefs.len
  while pos > 0 and c.bestRefs[pos - 1].score < score:
    dec pos
  c.bestRefs.insert(r, pos)
  if c.bestRefs.len > limit:
    c.bestRefs.setLen(limit)

proc scoreAll[T](c: var Collector[T], tree: ItemTree[T]) =
  ## First pass: scores every candidate in the order `collect` visits them, so the scores can be normalized.
  let node = tree.node
  var childPos = 0
  for i in 0..<node.items.len:
    inc c.counter
    if (c.counter and 511) == 0 and c.cancel != nil and c.cancel[].load(moRelaxed):
      c.cancelled = true
      return

    var child = ItemTree[T]()
    if childPos < node.childOf.len and node.childOf[childPos] == i.int32:
      child = node.children[childPos]
      inc childPos

    if c.options.scope == AllNodes or child.isNil:
      let score = c.scorer(node.items[i], c.query)
      c.scores.add score
      if score > NoMatch:
        c.maxScore = max(c.maxScore, score)
        c.lowestScore = min(c.lowestScore, score)
    if not child.isNil:
      c.scoreAll(child)
      if c.cancelled:
        return

proc normalized[T](c: Collector[T], score: float32): float32 =
  ## Scales positive scores by the highest and negative scores by the lowest score, so all matches are in
  ## [-1, 1] and zero stays zero.
  if score <= NoMatch:
    NoMatch
  elif score > 0 and c.maxScore > 0:
    score / c.maxScore
  elif score < 0 and c.lowestScore < 0:
    score / -c.lowestScore
  else:
    score

proc collect[T](c: var Collector[T], tree: ItemTree[T], force = false): float32 =
  ## Appends the entries for `tree` in tree order. Returns the best score of the appended entries.
  ## With `force` all items are appended, even if they don't match (descendants of matches, see `expandMatches`).
  result = NoMatch
  let node = tree.node
  var childPos = 0
  for i in 0..<node.items.len:
    inc c.counter
    if (c.counter and 511) == 0 and c.cancel != nil and c.cancel[].load(moRelaxed):
      c.cancelled = true
      return

    var child = ItemTree[T]()
    if childPos < node.childOf.len and node.childOf[childPos] == i.int32:
      child = node.children[childPos]
      inc childPos
    let isBranch = not child.isNil

    var score = 0'f32
    var matched = false
    if c.options.scope == AllNodes or not isBranch:
      matched = true
      if c.query.len > 0 and c.scorer != nil:
        score = c.normalized(c.scores[c.scoreIndex])
        inc c.scoreIndex
        let isMatch = score > NoMatch and score >= c.options.minScore
        matched = isMatch or not c.options.enabled
        if isMatch:
          c.trackBest(tree.refAt(i), score)

    let shown = matched or force
    let start = c.entries.len
    let withParents = c.options.display == WithParents
    if shown or withParents:
      var r = tree.refAt(i)
      r.score = score
      c.entries.add r

    var best = if matched: score else: NoMatch
    if isBranch:
      let childForce = force or (matched and c.options.expandMatches and c.query.len > 0)
      best = max(best, c.collect(child, childForce))
      if c.cancelled:
        return

    if not shown and withParents:
      if c.entries.len == start + 1:
        c.entries.setLen(start) # nothing below this item matched
      else:
        c.entries[start].score = best
    result = max(result, best)

proc sortPerNode[T](view: var ItemView[T]) =
  view.ensureIndex()
  let index = view.viewIndex
  let n = view.len

  # Entries come in tree order, so children always follow their parent.
  var blockScore = newSeq[float32](n)
  for i in 0..<n:
    blockScore[i] = view.score(i)
  for i in countdown(n - 1, 0):
    let parent = index.get.parents[i]
    if parent >= 0:
      blockScore[parent] = max(blockScore[parent], blockScore[i])

  var childList = index.get.childList
  for g in 0..n:
    let a = index.get.childStarts[g].int
    let b = index.get.childStarts[g + 1].int
    if b - a < 2:
      continue
    var group = childList[a..<b]
    group.sort(proc(x, y: int32): int = cmp(blockScore[y], blockScore[x]))
    for k in 0..<group.len:
      childList[a + k] = group[k]

  var sorted = newSeqOfCap[ItemRef[T]](n)
  var stack = newSeqOfCap[int32](64)
  template pushChildren(g: int) =
    let first = index.get.childStarts[g].int
    for k in countdown(index.get.childStarts[g + 1].int - 1, first):
      stack.add childList[k]
  pushChildren(n)
  while stack.len > 0:
    let pos = stack.pop()
    sorted.add view[pos]
    pushChildren(pos.int)

  view.setEntries(sorted.ensureMove)

proc filterAndSort*[T](view: var ItemView[T], query: string, scorer: ItemScorer[T], options: FilterOptions,
    cancel: ptr Atomic[bool] = nil, keyOf: ItemKeyProc[T] = nil, canExpand: ItemCanExpandProc[T] = nil): bool =
  ## Replaces the entries of `view` with the filtered and sorted result and builds its index (including key
  ## paths if `keyOf` is given, see `ensureIndex`).
  ## Returns false if cancelled via `cancel`, in which case the view is left empty.
  var c = Collector[T](query: query, scorer: scorer, options: options, cancel: cancel)
  if not view.tree.isNil:
    if query.len > 0 and scorer != nil:
      c.scoreAll(view.tree)
    if not c.cancelled:
      discard c.collect(view.tree)
  if c.cancelled:
    view.setEntries(newSeq[ItemRef[T]]())
    return false

  if options.effectiveSort == GlobalSort:
    c.entries.sort(proc(a, b: ItemRef[T]): int = cmp(b.score, a.score))
  view.setEntries(c.entries.ensureMove)
  if options.effectiveSort == PerNodeSort:
    view.sortPerNode()

  var best: seq[int32]
  if c.bestRefs.len > 0:
    for r in c.bestRefs:
      for pos in 0..<view.len:
        if view[pos].nodeId == r.nodeId and view[pos].index == r.index:
          best.add pos.int32
          break
  view.ensureIndex(best, keyOf, canExpand)
  return true

# Background execution

type
  FilterJobData[T] = object
    view: ItemView[T]
    query: string
    scorer: ItemScorer[T]
    options: FilterOptions
    keyOf: ItemKeyProc[T]
    canExpand: ItemCanExpandProc[T]
    cancelFlag: Atomic[bool]
    finished: Atomic[bool]
    completed: bool
    searchToken: int ## Registration in the tree gate, 0 if none

  FilterJob*[T] = ptr FilterJobData[T]
    ## Owns a view while it is filtered on another thread. The view is moved in and out, never copied.
    ## While `wait` runs the job is registered as a search in `item_tree_gate`, so trees aren't mutated
    ## under it. Check `searchesAllowed()` before starting one.

proc newFilterJob*[T](view: sink ItemView[T], query: string, scorer: ItemScorer[T], options: FilterOptions,
    keyOf: ItemKeyProc[T] = nil, canExpand: ItemCanExpandProc[T] = nil): FilterJob[T] =
  result = cast[FilterJob[T]](allocShared0(sizeof(FilterJobData[T])))
  result.view = view.ensureMove
  result.query = query
  result.scorer = scorer
  result.options = options
  result.keyOf = keyOf
  result.canExpand = canExpand

proc cancel*[T](job: FilterJob[T]) =
  ## Requests the thread to stop. `wait` still has to be awaited before the view can be taken.
  job.cancelFlag.store(true, moRelaxed)

proc filterJobThread[T](job: FilterJob[T]) {.gcsafe, raises: [].} =
  job.completed = filterAndSort(job.view, job.query, job.scorer, job.options, addr job.cancelFlag, job.keyOf,
    job.canExpand)
  job.finished.store(true, moRelease)

proc finishSearch[T](job: FilterJob[T]) =
  if job.searchToken != 0:
    let token = job.searchToken
    job.searchToken = 0
    endTreeSearch(token) # May apply queued mutations and notify listeners.

proc wait*[T](job: FilterJob[T]) {.async: (raises: [CancelledError]).} =
  ## Runs the job on a worker thread and completes when it is done. The job counts as a tree search until
  ## then, also when it is cancelled.
  job.searchToken = beginTreeSearch(proc() {.gcsafe, raises: [].} = job.cancel())
  try:
    await spawnAsync(filterJobThread[T], job)
  except CancelledError as e:
    # The thread still reads the tree, it has to stop before the search can end.
    job.cancel()
    while not job.finished.load(moAcquire):
      sleep(1)
    raise e
  finally:
    job.finishSearch()

func completed*[T](job: FilterJob[T]): bool = job.completed

proc takeView*[T](job: FilterJob[T]): ItemView[T] =
  ## Only valid after `wait` finished.
  result = move(job.view)

proc destroy*[T](job: FilterJob[T]) =
  job.finishSearch()
  `=destroy`(job[])
  deallocShared(job)
