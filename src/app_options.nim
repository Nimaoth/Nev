import std/[options, strutils, uri]
import results

{.push gcsafe.}
{.push raises: [].}

type AppOptions* = object
  disableNimScriptPlugins*: bool
  disableOldWasmPlugins*: bool
  disableWasmPlugins*: bool
  dontRestoreOptions*: bool
  dontRestoreConfig*: bool
  skipUserSettings*: bool
  restoreLastSession*: bool
  fileToOpen*: Option[string]
  sessionOverride*: Option[string]
  settings*: seq[string]
  earlyCommands*: seq[string]
  lateCommands*: seq[string]
  monitor*: Option[int]
  noPty*: bool
  noUI*: bool
  kittyKeyboardFlags*: string
  locationLine*: Option[int]
  locationColumn*: Option[int]

var gAppOptions*: AppOptions = AppOptions()

proc getAppOptions*(): AppOptions =
  return ({.gcsafe.}: gAppOptions)

proc browserAppOptions*(query: string): Result[AppOptions, ref CatchableError] =
  var options = AppOptions(
    disableNimScriptPlugins: true,
    disableOldWasmPlugins: true,
    disableWasmPlugins: true,
  )
  let query = if query.startsWith("?"): query[1..^1] else: query
  for key, value in decodeQuery(query):
    var matched = false
    for name, field in fieldPairs(options):
      if key == name:
        matched = true
        try:
          when field is bool:
            field = if value.len == 0: true else: parseBool(value)
          elif field is Option[int]:
            field = parseInt(value).some
          elif field is Option[string]:
            field = value.some
          elif field is seq[string]:
            field.add value
          elif field is string:
            field = value
        except ValueError as e:
          let error: ref CatchableError = newException(ValueError,
            "Invalid URL option '" & key & "': " & e.msg)
          return err(error)
    if not matched:
      let error: ref CatchableError = newException(ValueError,
        "Unknown URL option '" & key & "'")
      return err(error)
  ok(options)
