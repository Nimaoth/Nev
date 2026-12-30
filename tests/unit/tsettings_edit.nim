import std/[unittest, options, strutils, sequtils]
import results
import misc/[jsonex, custom_async]
import vfs, config_store, settings_edit

suite "settings_edit text":
  test "set keeps the rest of the file":
    let text = "{\n  // user settings\n  \"ui.toast.max\": 3, // keep\n  \"+lsp\": {\"a\": 1}\n}\n"
    let r = setSettingText(text, "ui.toast.style", newJexString("box"))
    check r.isOk
    check r.get == "{\n  // user settings\n  \"ui.toast.max\": 3, // keep\n  \"+lsp\": {\"a\": 1},\n  \"ui.toast.style\": \"box\"\n}\n"

  test "set replaces existing values in all key forms":
    let text = "{\n  \"a.b\": 1,\n  \"c\": {\"d\": 2},\n  \"+e\": [1]\n}"
    check setSettingText(text, "a.b", newJexInt(5)).get == text.replace("\"a.b\": 1", "\"a.b\": 5")
    check setSettingText(text, "c.d", newJexInt(5)).get == text.replace("\"d\": 2", "\"d\": 5")
    check setSettingText(text, "e", newJexArray(@[newJexInt(2)])).get == text.replace("[1]", "[2]")

  test "extend mode is applied":
    let r = setSettingText("{\"a\": [1]}", "a", newJexArray(@[newJexInt(1)]), KeyMode.Extend)
    check r.get == "{\"+a\": [1]}"

  test "switching the mode only rewrites the key prefix":
    let text = "{\n  // keep\n  \"a\": [1, /* x */ 2],\n  \"x.y\": {\"b\": 1}\n}\n"
    let extended = setKeyModeText(text, "a", KeyMode.Extend).get
    check extended == text.replace("\"a\"", "\"+a\"")
    check setKeyModeText(extended, "a", KeyMode.Override).get == text
    check setKeyModeText(extended, "a", KeyMode.Extend).get == extended
    check setKeyModeText(text, "x.y", KeyMode.Extend).get == text.replace("\"x.y\"", "\"x.+y\"")
    check setKeyModeText(text, "missing", KeyMode.Extend).get == text

  test "remove keeps the rest of the file":
    let text = "{\n  // c\n  \"a\": 1,\n  \"b.c\": 2\n}\n"
    check removeSettingText(text, "b.c").get == "{\n  // c\n  \"a\": 1\n}\n"
    check removeSettingText(text, "x").get == text

  test "files which can't be parsed are not touched":
    check setSettingText("{\"a\": ", "a", newJexInt(1)).isErr
    check removeSettingText("{\"a\": ", "a").isErr

suite "settings_edit files":
  proc fixture(text: Option[string]): tuple[vfs: VFS, store: ConfigStore] =
    let root = newVFS()
    root.mount("cfg://", newVFSInMemory())
    if text.isSome:
      waitFor root.write("cfg://settings.json", text.get)
    result.vfs = root
    result.store = ConfigStore.new("user", "cfg://settings.json", nil, "{}".parseJsonex())

  test "writes the file and updates the store":
    let (root, store) = fixture("{\n  // note\n  \"a\": 1\n}\n".some)
    check waitFor(writeSetting(root, store, "ui.toast.max", newJexInt(7))).isOk
    let text = waitFor root.read("cfg://settings.json")
    check text == "{\n  // note\n  \"a\": 1,\n  \"ui.toast.max\": 7\n}\n"
    check store.originalText == text
    check store.get("ui.toast.max", 0) == 7

  test "edits the file on disk rather than the loaded text":
    let (root, store) = fixture("{\"a\": 1}".some)
    store.originalText = "{}"
    waitFor root.write("cfg://settings.json", "{\"a\": 1, \"b\": 2}")
    check waitFor(writeSetting(root, store, "c", newJexInt(3))).isOk
    check waitFor(root.read("cfg://settings.json")) == "{\"a\": 1, \"b\": 2, \"c\": 3}"

  test "creates missing files":
    let (root, store) = fixture(string.none)
    check waitFor(writeSetting(root, store, "a", newJexBool(true))).isOk
    check waitFor(root.read("cfg://settings.json")) == "{\n    \"a\": true\n}\n"

  test "removes settings":
    let (root, store) = fixture("{\n  \"a\": 1,\n  \"b\": 2\n}\n".some)
    check waitFor(removeSetting(root, store, "b")).isOk
    check waitFor(root.read("cfg://settings.json")) == "{\n  \"a\": 1\n}\n"
    check store.get("b") == nil

  test "concurrent edits of one file don't lose changes":
    let (root, store) = fixture("{}".some)
    let futs = @[
      writeSetting(root, store, "a", newJexInt(1)),
      writeSetting(root, store, "b", newJexInt(2)),
      writeSetting(root, store, "c.d", newJexInt(3)),
      removeSetting(root, store, "a"),
    ]
    waitFor allFutures(futs)
    check futs.allIt(it.read.isOk)
    let text = waitFor root.read("cfg://settings.json")
    check store.get("b", 0) == 2
    check store.get("c.d", 0) == 3
    check store.get("a") == nil
    check "\"b\": 2" in text and "\"c.d\": 3" in text and "\"a\"" notin text

  test "stores which aren't files are rejected":
    let (root, _) = fixture(string.none)
    let runtime = ConfigStore.new("runtime", "settings://runtime")
    check waitFor(writeSetting(root, runtime, "a", newJexInt(1))).isErr
