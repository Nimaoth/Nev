import std/[unittest, sets, strutils]
import misc/jsonex
import config_provider, core_setting_descriptions, default_settings

suite "core setting descriptions":
  let descriptions = coreSettingDescriptions()

  test "keys are unique and consistent":
    var keys = initHashSet[string]()
    for d in descriptions:
      check not keys.containsOrIncl(d.key)
      check d.key == d.group & "." & d.name
      check (d.kind == SettingKind.Enum) == (d.enumValues.len > 0)

  test "defaults match the generated default settings":
    let store = ConfigStore.new("base", "")
    fillDefaultSettings(store)
    var checkedAny = false
    for d in descriptions:
      if d.default == "null":
        continue
      let value = store.get(d.key)
      check value != nil
      if value != nil:
        check value == d.default.parseJsonex()
        checkedAny = true
    check checkedAny

  test "enum defaults are allowed values":
    for d in descriptions:
      if d.kind == SettingKind.Enum and not d.list and d.default != "null":
        check d.default.parseJsonex().getStr() in d.enumValues
