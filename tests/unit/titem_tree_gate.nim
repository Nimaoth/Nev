discard """
  action: "run"
  cmd: "nim $target --threads:on $options $file"
  timeout: 60
  targets: "c"
  matrix: ""
"""

import std/[unittest]
import misc/item_tree_gate

suite "Item tree gate":
  test "applies immediately without searches":
    var applied = 0
    let epoch = treeEpoch()
    requestTreeMutation(proc() = inc applied)
    check applied == 1
    check treeEpoch() == epoch + 1

  test "queues while searching, cancels, applies on last end":
    var applied = 0
    var cancelled1 = 0
    var cancelled2 = 0
    let epoch = treeEpoch()
    let t1 = beginTreeSearch(proc() = inc cancelled1)
    let t2 = beginTreeSearch(proc() = inc cancelled2)
    check searchesInFlight() == 2
    check searchesAllowed()

    requestTreeMutation(proc() = inc applied)
    requestTreeMutation(proc() = inc applied)
    check applied == 0
    check cancelled1 == 1 and cancelled2 == 1
    check not searchesAllowed()

    endTreeSearch(t1)
    check applied == 0
    endTreeSearch(t2)
    check applied == 2
    check treeEpoch() == epoch + 1 # one batch, one bump
    check searchesAllowed()
    check searchesInFlight() == 0

  test "pending mutation cancels searches started anyway":
    var cancelled = 0
    let t1 = beginTreeSearch(proc() = discard)
    var applied = 0
    requestTreeMutation(proc() = inc applied)
    let t2 = beginTreeSearch(proc() = inc cancelled)
    check cancelled == 1
    endTreeSearch(t1)
    check applied == 0
    endTreeSearch(t2)
    check applied == 1

  test "listeners are notified once per batch":
    var notified = 0
    let id = subscribeTreeChanged(proc() = inc notified)
    requestTreeMutation(proc() = discard)
    check notified == 1

    let t = beginTreeSearch(proc() = discard)
    requestTreeMutation(proc() = discard)
    requestTreeMutation(proc() = discard)
    check notified == 1
    endTreeSearch(t)
    check notified == 2

    unsubscribeTreeChanged(id)
    requestTreeMutation(proc() = discard)
    check notified == 2

  test "reentrancy":
    var order: seq[string] = @[]
    let id = subscribeTreeChanged(proc() {.gcsafe.} =
      {.cast(gcsafe).}:
        order.add "notify"
        if order.len < 3:
          requestTreeMutation(proc() {.gcsafe.} =
            {.cast(gcsafe).}:
              order.add "inner"))
    requestTreeMutation(proc() {.gcsafe.} =
      {.cast(gcsafe).}:
        order.add "outer"
        requestTreeMutation(proc() {.gcsafe.} =
          {.cast(gcsafe).}:
            order.add "nested"))
    unsubscribeTreeChanged(id)
    check order == @["outer", "notify", "nested", "inner", "notify"]
    check searchesInFlight() == 0
    check searchesAllowed()

  test "cancel callback may end the search":
    var token = 0
    var applied = 0
    token = beginTreeSearch(proc() = endTreeSearch(token))
    requestTreeMutation(proc() = inc applied)
    check applied == 1
    check searchesInFlight() == 0

  test "listener may start a search":
    var token = 0
    var applied = 0
    let id = subscribeTreeChanged(proc() =
      if token == 0:
        token = beginTreeSearch(proc() = discard))
    requestTreeMutation(proc() = discard)
    unsubscribeTreeChanged(id)
    check searchesInFlight() == 1
    requestTreeMutation(proc() = inc applied)
    check applied == 0
    endTreeSearch(token)
    check applied == 1
