import std/[json, sets, algorithm]
import nuigi/widgets/tree_table

{.push gcsafe.}

proc saveTreeExpansion*(state: TreeTable): JsonNode {.raises: [].} =
  result = newJArray()
  for entry in state.expansionState():
    result.add %*{"parent": entry.parentKey, "key": entry.key, "index": entry.index}

proc loadTreeExpansion*(data: JsonNode): seq[TreeTableExpansionEntry] =
  if data == nil or data.kind != JArray:
    raise newException(ValueError, "Tree expansion must be an array")
  var keys: HashSet[string]
  for item in data:
    if item.kind != JObject or not item.hasKey("parent") or
        not item.hasKey("key") or not item.hasKey("index") or
        item["parent"].kind != JString or item["key"].kind != JString or
        item["index"].kind != JInt or item["index"].getBiggestInt() < -1 or
        item["index"].getBiggestInt() > int.high.BiggestInt:
      raise newException(ValueError, "Invalid tree expansion entry")
    if item["index"].getBiggestInt() == -1 and item["parent"].getStr().len != 0:
      raise newException(ValueError, "Only the root can have a collapsed expansion marker")
    let key = item["key"].getStr()
    if key in keys:
      raise newException(ValueError, "Duplicate tree expansion key: " & key)
    keys.incl key
    result.add TreeTableExpansionEntry(parentKey: item["parent"].getStr(),
      key: key, index: item["index"].getInt())

proc saveTreeDefaults*(keys: HashSet[string]): JsonNode {.raises: [].} =
  var sorted: seq[string]
  for key in keys:
    sorted.add key
  sorted.sort()
  %sorted

proc loadTreeDefaults*(data: JsonNode): HashSet[string] =
  if data == nil or data.kind != JArray:
    raise newException(ValueError, "Tree defaults must be an array")
  for key in data:
    if key.kind != JString:
      raise newException(ValueError, "Tree default key must be a string")
    result.incl key.getStr()
