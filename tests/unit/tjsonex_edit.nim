import std/[unittest, options, strutils]
import results
import misc/[jsonex, jsonex_edit]

proc set(text: string, path: string, value: JsonNodeEx, mode = KeyMode.Unchanged): string =
  setSetting(text, path.split('.'), value, mode).get

proc remove(text: string, path: string): string =
  removeSetting(text, path.split('.')).get

suite "jsonex_edit set":
  test "replaces only the value":
    let text = "{\n  // comment\n  \"a\": 1, /* x */\n  \"b\": \"s\" // trailing\n}\n"
    check text.set("a", newJexInt(42)) == text.replace("\"a\": 1", "\"a\": 42")
    check text.set("b", newJexString("t")) == text.replace("\"s\"", "\"t\"")

  test "finds dotted, prefixed and nested forms":
    let text = "{\n  \"+a.b\": 1,\n  \"c\": {\"+d\": [1]},\n  \"e.f\": {\"g\": 2}\n}"
    check text.set("a.b", newJexInt(2)) == text.replace("\"+a.b\": 1", "\"+a.b\": 2")
    check text.set("c.d", newJexArray()) == text.replace("[1]", "[]")
    check text.set("e.f.g", newJexInt(3)) == text.replace("\"g\": 2", "\"g\": 3")

  test "last duplicate is the effective entry":
    let text = "{\"a\": 1, \"a\": 2}"
    check text.set("a", newJexInt(3)) == "{\"a\": 1, \"a\": 3}"
    let loc = locateSetting(text, @["a"]).get.get
    check loc.duplicates == 1
    check text[loc.valueSpan.a ..< loc.valueSpan.b] == "2"

  test "keys with escapes or escaped periods are not matched":
    let text = "{\n  \"a..b\": 1\n}"
    check locateSetting(text, @["a", "b"]).get.isNone
    check locateSetting(text, @["a.b"]).get.isSome

  test "adds to the end of the top level object":
    let text = "{\n    \"a\": 1 // one\n}\n"
    check text.set("b.c", newJexBool(true)) == "{\n    \"a\": 1, // one\n    \"b.c\": true\n}\n"

  test "keeps trailing comma style":
    let text = "{\n  \"a\": 1,\n}"
    check text.set("b", newJexInt(2)) == "{\n  \"a\": 1,\n  \"b\": 2,\n}"

  test "adds into the deepest existing parent":
    let text = "{\n  \"ui\": {\n    \"toast\": {\n      \"max\": 1\n    }\n  }\n}"
    check text.set("ui.toast.style", newJexString("box")) ==
      "{\n  \"ui\": {\n    \"toast\": {\n      \"max\": 1,\n      \"style\": \"box\"\n    }\n  }\n}"
    check text.set("ui.view.gap", newJexInt(3)) ==
      "{\n  \"ui\": {\n    \"toast\": {\n      \"max\": 1\n    },\n    \"view.gap\": 3\n  }\n}"

  test "adds into empty and single line objects":
    check "{}".set("a", newJexInt(1)) == "{\n    \"a\": 1\n}"
    check "{\n}".set("a", newJexInt(1)) == "{\n    \"a\": 1\n}"
    check "{\"a\": 1}".set("b", newJexInt(2)) == "{\"a\": 1, \"b\": 2}"
    check "{\"a\": 1,}".set("b", newJexInt(2)) == "{\"a\": 1, \"b\": 2,}"

  test "uses the indentation of the file":
    check "{\n\t\"a\": 1\n}".set("b", newJexInt(2)) == "{\n\t\"a\": 1,\n\t\"b\": 2\n}"
    check "{}".set("a", newJexInt(1)) == "{\n    \"a\": 1\n}"
    check "{\n  \"a\": 1\n}".set("b", newJexInt(2)) == "{\n  \"a\": 1,\n  \"b\": 2\n}"

  test "keeps CRLF":
    let text = "{\r\n  \"a\": 1\r\n}\r\n"
    check text.set("b", newJexInt(2)) == "{\r\n  \"a\": 1,\r\n  \"b\": 2\r\n}\r\n"

  test "arrays and objects extend by default":
    let list = newJexArray(@[newJexString("x"), newJexString("y")])
    check "{}".set("l", list) == "{\n    \"+l\": [\"x\", \"y\"]\n}"
    check "{}".set("l", list, Override) == "{\n    \"l\": [\"x\", \"y\"]\n}"
    check "{}".set("n", newJexInt(1), Extend) == "{\n    \"+n\": 1\n}"
    let obj = newJexObject()
    obj["k"] = newJexInt(1)
    check "{\n  \"a\": 1\n}".set("o", obj) == "{\n  \"a\": 1,\n  \"+o\": {\n    \"k\": 1\n  }\n}"

  test "mode only rewrites the prefix of the last segment":
    let text = "{\n  \"a.+b\": [1], // c\n  \"c\": 1\n}"
    check text.set("a.b", newJexArray(@[newJexInt(1)]), Override) == text.replace("\"a.+b\"", "\"a.b\"")
    check text.set("c", newJexInt(1), Extend) == text.replace("\"c\"", "\"+c\"")
    check text.set("a.b", newJexArray(@[newJexInt(1)]), Extend) == text
    check text.set("a.b", newJexArray(@[newJexInt(1)])) == text
    check "{\"+a.b\": 1}".set("a.b", newJexInt(1), Extend) == "{\"+a.+b\": 1}"

  test "invalid input is an error":
    check setSetting("{\"a\": ", @["a"], newJexInt(1)).isErr
    check setSetting("[1]", @["a"], newJexInt(1)).isErr
    check setSetting("{}", @[], newJexInt(1)).isErr

suite "jsonex_edit remove":
  test "removes whole lines":
    let text = "{\n  \"a\": 1,\n  \"b\": 2, // two\n  \"c\": 3\n}\n"
    check text.remove("b") == "{\n  \"a\": 1,\n  \"c\": 3\n}\n"
    check text.remove("a") == "{\n  \"b\": 2, // two\n  \"c\": 3\n}\n"

  test "removing the last entry removes the dangling comma":
    let text = "{\n  // keep\n  \"a\": 1,\n  \"b\": 2\n}\n"
    check text.remove("b") == "{\n  // keep\n  \"a\": 1\n}\n"
    let trailing = "{\n  \"a\": 1,\n  \"b\": 2,\n}\n"
    check trailing.remove("b") == "{\n  \"a\": 1,\n}\n"

  test "removes entries on a shared line":
    check "{\"a\": 1, \"b\": 2, \"c\": 3}".remove("a") == "{\"b\": 2, \"c\": 3}"
    check "{\"a\": 1, \"b\": 2, \"c\": 3}".remove("b") == "{\"a\": 1, \"c\": 3}"
    check "{\"a\": 1, \"b\": 2}".remove("b") == "{\"a\": 1}"

  test "removes multi line values and nested entries":
    let text = "{\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  },\n  \"c\": 1\n}"
    check text.remove("a") == "{\n  \"c\": 1\n}"
    check text.remove("a.b") == "{\n  \"a\": {\n  },\n  \"c\": 1\n}"

  test "missing settings leave the text alone":
    let text = "{\"a\": 1}"
    check text.remove("b") == text
    check removeSetting("{", @["a"]).isErr
