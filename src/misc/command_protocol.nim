import std/[json, strutils, sequtils]

{.push gcsafe.}
{.push raises: [].}

const MaxCommandBytes* = 1024 * 1024

proc commandFrame*(payload: string): string {.raises: [ValueError].} =
  if payload.len == 0 or payload.len > MaxCommandBytes:
    raise newException(ValueError, "Command frame must contain 1..1048576 bytes")
  result = newString(4)
  for i in 0..3:
    result[i] = char((payload.len shr ((3 - i) * 8)) and 255)
  result.add payload

proc commandFrameSize*(header: string): int {.raises: [ValueError].} =
  if header.len != 4:
    raise newException(ValueError, "Expected a four-byte command frame header")
  var size = 0'u32
  for c in header:
    size = (size shl 8) or uint32(ord(c))
  if size == 0 or size > uint32(MaxCommandBytes):
    raise newException(ValueError, "Command frame must contain 1..1048576 bytes")
  int(size)

proc commandResponse*(payload: string,
    execute: proc(command, args: string): string {.gcsafe, raises: [CatchableError].},
    token: string = ""): string =
  try:
    let request = parseJson(payload)
    if request.kind != JObject or not request.hasKey("version") or
        request["version"].kind != JInt or request["version"].getInt != 1 or
        not request.hasKey("command") or request["command"].kind != JString or
        not request.hasKey("args") or request["args"].kind != JArray:
      raise newException(ValueError, "Expected {version: 1, command: string, args: array}")
    if token.len > 0 and (not request.hasKey("token") or
        request["token"].kind != JString or request["token"].getStr != token):
      raise newException(ValueError, "Invalid command-server token")
    let command = request["command"].getStr
    if command.len == 0 or command.anyIt(it in {' ', '\t', '\r', '\n'}):
      raise newException(ValueError, "Expected a command name without whitespace")
    var args: seq[string]
    for arg in request["args"]:
      args.add $arg
    let output = execute(command, args.join(" "))
    # Generated command wrappers return errors rather than raising them.
    if output.startsWith("Failed to execute command "):
      return $(%*{"version": 1, "ok": false, "error": output})
    return $(%*{"version": 1, "ok": true, "result": output})
  except CatchableError as e:
    return $(%*{"version": 1, "ok": false, "error": e.msg})
