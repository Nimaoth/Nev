include misc/dynlib_export

{.push gcsafe.}
{.push raises: [].}

## Reader/writer gate for `ItemTree`s which are mutated in place.
##
## Background searches only read trees, the main thread mutates them. To make that safe, a search is
## registered with `beginTreeSearch`/`endTreeSearch`, and mutations are routed through `requestTreeMutation`,
## which only runs them while no search is in flight. Mutations requested during a search are queued, the
## running searches are cancelled, and the queue is applied (as one batch) when the last search ends.
## While a mutation is pending `searchesAllowed` is false, so new searches have to wait (writer preference).
##
## All procs must be called from the main thread only. The state is process wide and shared between the
## executable and module DLLs. Cancel callbacks are called on the main thread, they are expected to only
## set a flag the search thread polls.

type
  GateSearch = object
    token: int
    cancelled: bool
    cancel: proc() {.gcsafe, raises: [].}

  GateListener = object
    id: int
    cb: proc() {.gcsafe, raises: [].}

  GateState = object
    epoch: int
    nextToken: int
    nextListenerId: int
    searches: seq[GateSearch]
    pending: seq[proc() {.gcsafe, raises: [].}]
    listeners: seq[GateListener]
    applying: bool

var itemTreeGateState {.apprtlvar.}: GateState

proc gate(): ptr GateState =
  {.cast(gcsafe).}:
    return addr itemTreeGateState

proc treeEpoch*(): int =
  ## Incremented every time a mutation (batch) has been applied. Views remember the epoch they were built at.
  gate().epoch

proc bumpTreeEpoch*() =
  inc gate().epoch

proc searchesInFlight*(): int = gate().searches.len

proc searchesAllowed*(): bool =
  ## False while a mutation is waiting for the in-flight searches to finish.
  gate().pending.len == 0

proc assertTreeWritable*() =
  ## Mutating a tree while a search might read it is a bug, mutations have to go through `requestTreeMutation`.
  assert gate().searches.len == 0, "Tree mutated while a search is in flight"

proc subscribeTreeChanged*(cb: proc() {.gcsafe, raises: [].}): int =
  ## Called after a mutation (batch) was applied. Returns an id for `unsubscribeTreeChanged`.
  let g = gate()
  inc g.nextListenerId
  g.listeners.add GateListener(id: g.nextListenerId, cb: cb)
  return g.nextListenerId

proc unsubscribeTreeChanged*(id: int) =
  let g = gate()
  for i in 0..<g.listeners.len:
    if g.listeners[i].id == id:
      g.listeners.delete(i)
      return

proc flushMutations(g: ptr GateState) =
  if g.applying:
    return # The running loop picks up whatever was queued in the meantime.
  g.applying = true
  while g.pending.len > 0 and g.searches.len == 0:
    let batch = move g.pending
    g.pending = @[]
    for apply in batch:
      apply()
    inc g.epoch

    let ids = block:
      var ids = newSeqOfCap[int](g.listeners.len)
      for l in g.listeners:
        ids.add l.id
      ids
    for id in ids:
      for l in g.listeners:
        if l.id == id:
          l.cb()
          break
  g.applying = false

proc cancelSearches(g: ptr GateState) =
  var toCancel: seq[int] = @[]
  for s in g.searches.mitems:
    if not s.cancelled:
      s.cancelled = true
      toCancel.add s.token
  for token in toCancel:
    var cancel: proc() {.gcsafe, raises: [].} = nil
    for s in g.searches: # The search may have ended because of an earlier cancel callback.
      if s.token == token:
        cancel = s.cancel
    if cancel != nil:
      cancel()

proc beginTreeSearch*(cancel: proc() {.gcsafe, raises: [].}): int =
  ## Registers a search which reads trees. Check `searchesAllowed` before starting one. If a mutation is
  ## pending anyway, `cancel` is called right away. `cancel` may also be called later, from
  ## `requestTreeMutation`. Every search must be ended with `endTreeSearch`, also a cancelled one.
  let g = gate()
  inc g.nextToken
  let token = g.nextToken
  g.searches.add GateSearch(token: token, cancel: cancel, cancelled: g.pending.len > 0)
  if g.pending.len > 0 and cancel != nil:
    cancel()
  return token

proc endTreeSearch*(token: int) =
  ## Applies queued mutations if this was the last search in flight.
  let g = gate()
  for i in 0..<g.searches.len:
    if g.searches[i].token == token:
      g.searches.delete(i)
      break
  if g.searches.len == 0 and g.pending.len > 0:
    g.flushMutations()

proc requestTreeMutation*(apply: proc() {.gcsafe, raises: [].}) =
  ## Runs `apply` now if no search is in flight, otherwise queues it and cancels the searches. Applied
  ## mutations are followed by one epoch bump and one change notification per batch.
  let g = gate()
  g.pending.add apply
  if g.searches.len == 0:
    g.flushMutations()
  else:
    g.cancelSearches()
