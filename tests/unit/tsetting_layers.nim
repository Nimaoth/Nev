import std/[unittest, sequtils, tables]
import misc/jsonex
import config_store, setting_layers

proc store(name, text: string, parent: ConfigStore = nil): ConfigStore =
  ConfigStore.new(name, "", parent, text.parseJsonex())

proc names(layers: SettingLayers, pred: proc(l: SettingLayer): bool): seq[string] =
  layers.layers.filterIt(pred(it)).mapIt(it.store.name)

suite "setting layers":
  let base = store("base", """{"s": 1, "arr": [1], "obj": {"a": 1}, "deep": {"x": {"y": 1}}, "mix": [1]}""")
  let app = store("app", """{"arr": [2], "obj": {"b": 2}}""", base)
  let user = store("user", """{"s": 2, "+arr": [3], "+obj": {"c": 3}, "deep.x.y": 5, "+mix": {"k": 1}}""", app)
  let ws = store("ws", """{"*arr": [9], "+obj": {"d": 4}}""", user)
  let runtime = store("runtime", "{}", ws)

  test "order and values of a scalar":
    let l = runtime.settingLayers("s")
    check l.layers.mapIt(it.store.name) == @["base", "app", "user", "ws", "runtime"]
    check l.layers.mapIt(it.isSet) == @[true, false, true, false, false]
    check l.layers.filterIt(it.winning).mapIt(it.store.name) == @["user"]
    check l.layers[0].hidden
    check l.effective.getInt == 2

  test "plain override hides lower layers, extend merges":
    # app replaces base's obj (no prefix), user and ws extend.
    let l = runtime.settingLayers("obj")
    check l.layers.mapIt(it.hidden) == @[true, false, false, false, false]
    check l.layers[1].extend == false
    check l.layers[2].extend and l.layers[3].extend
    check l.effective.fields.len == 3
    check "a" notin l.effective.fields

  test "explicit override in a higher layer":
    let l = runtime.settingLayers("arr")
    check l.layers.mapIt(it.hidden) == @[true, true, true, false, false]
    check l.layers[3].winning and not l.layers[3].extend
    check l.effective.elems.len == 1
    check user.settingLayers("arr").layers.mapIt(it.hidden) == @[true, false, false]
    check user.settingLayers("arr").effective.elems.len == 2

  test "dotted keys extend intermediate objects":
    let l = runtime.settingLayers("deep.x.y")
    check l.layers.mapIt(it.isSet) == @[true, false, true, false, false]
    check not l.layers[2].extend # the last segment itself overrides
    check l.effective.getInt == 5
    let parent = runtime.settingLayers("deep.x")
    check parent.layers[2].isSet and parent.layers[2].extend
    check parent.effective.fields.len == 1

  test "type mismatch replaces":
    let l = runtime.settingLayers("mix")
    check l.layers.mapIt(it.hidden) == @[true, false, false, false, false]
    check l.layers[2].winning

  test "unset settings":
    let l = runtime.settingLayers("nope.x")
    check l.effective == nil
    check l.layers.allIt(not it.isSet and not it.winning and not it.hidden)
