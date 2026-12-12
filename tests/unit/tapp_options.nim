discard """
  action: "run"
  cmd: "nim $target $options $file"
"""

import std/[options, unittest]
import results
import app_options

suite "Browser app options":
  test "browser defaults can be explicitly overridden":
    let defaults = browserAppOptions("").get
    check defaults.disableNimScriptPlugins
    check defaults.disableOldWasmPlugins
    check defaults.disableWasmPlugins
    check defaults.fileToOpen.isNone
    let options = browserAppOptions(
      "?disableNimScriptPlugins=false&disableWasmPlugins=false&disableOldWasmPlugins=false&skipUserSettings").get
    check not options.disableNimScriptPlugins
    check not options.disableWasmPlugins
    check not options.disableOldWasmPlugins
    check options.skipUserSettings

  test "decodes paths, settings, and repeated commands in order":
    let options = browserAppOptions(
      "?fileToOpen=%2Fhome%2Fweb_user%2FREADME.md&sessionOverride=my+session" &
      "&settings=ui.font-size%3D18&settings=name%3Da%2Bb" &
      "&earlyCommands=first&earlyCommands=second&lateCommands=last" &
      "&monitor=2&locationLine=10&locationColumn=5&kittyKeyboardFlags=flags").get
    check options.fileToOpen == "/home/web_user/README.md".some
    check options.sessionOverride == "my session".some
    check options.settings == @["ui.font-size=18", "name=a+b"]
    check options.earlyCommands == @["first", "second"]
    check options.lateCommands == @["last"]
    check options.monitor == 2.some
    check options.locationLine == 10.some
    check options.locationColumn == 5.some
    check options.kittyKeyboardFlags == "flags"

  test "duplicate scalar options use the last value":
    let options = browserAppOptions("noUI=true&noUI=false&fileToOpen=first&fileToOpen=second").get
    check not options.noUI
    check options.fileToOpen == "second".some

  test "invalid values and unknown options are rejected":
    for query in ["noUI=invalid", "locationLine=ten", "monitor=", "unknown=true"]:
      let options = browserAppOptions(query)
      check options.isErr
      check options.error.msg.len > 0
