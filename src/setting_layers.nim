import std/[tables, options, strutils]
import misc/jsonex
import config_store

{.push gcsafe.}
{.push raises: [].}

## Shows how a setting is built from the stores of a store chain (base, app, user, workspace, runtime, ...).

type
  SettingLayer* = object
    store*: ConfigStore
    value*: JsonNodeEx ## The value set by this store itself, nil if it doesn't set the setting.
    extend*: bool ## The store extends the lower layers instead of replacing them, see `JsonNodeEx.extend`.
    hidden*: bool ## A higher layer replaces the value of this one, so it doesn't contribute to the result.
    winning*: bool ## The highest layer which sets the setting. For scalars this is where the value comes from.

  SettingLayers* = object
    layers*: seq[SettingLayer] ## Lowest priority first, one entry per store in the chain.
    effective*: JsonNodeEx ## Merged result as seen from the top store, nil if no store sets the setting.

func isSet*(layer: SettingLayer): bool = layer.value != nil

func contributes*(layer: SettingLayer): bool = layer.value != nil and not layer.hidden

proc ownValue(store: ConfigStore, path: seq[string]): tuple[value: JsonNodeEx, extend: bool] =
  var node = store.settings
  var extend = node.extend
  for name in path:
    if node.isNil or node.kind != JsonexNodeKind.JObject:
      return (nil, true)
    node = node.fields.getOrDefault(name)
    if node != nil:
      extend = extend and node.extend
  if node.isNil:
    return (nil, true)
  (node, extend)

proc settingLayers*(top: ConfigStore, key: string): SettingLayers =
  ## Collects the value of `key` (dotted path) in every store from `top` down to the root of its chain.
  ## Keys containing a literal period can't be addressed.
  var path: seq[string]
  for part in key.split('.'):
    path.add part

  for store in top.parentStores:
    let (value, extend) = store.ownValue(path)
    result.layers.add SettingLayer(store: store, value: value, extend: extend)

  # Stores were visited top first.
  var blocked = false
  var topKind = JsonexNodeKind.JNull
  var seenTop = false
  for layer in result.layers.mitems:
    if layer.value == nil:
      continue
    if not seenTop:
      layer.winning = true
      seenTop = true
      topKind = layer.value.kind
      blocked = not layer.extend or topKind notin {JsonexNodeKind.JObject, JsonexNodeKind.JArray}
    elif blocked:
      layer.hidden = true
    elif layer.value.kind != topKind:
      layer.hidden = true
      blocked = true
    elif not layer.extend:
      blocked = true

  result.effective = top.get(key)

  for i in 0 ..< result.layers.len div 2:
    swap(result.layers[i], result.layers[result.layers.high - i])
