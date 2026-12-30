import std/[streams, lexbase, strutils, options, sequtils, algorithm, tables]
import results
import parsejsonex, jsonex, lisp

{.push gcsafe.}
{.push raises: [].}

## Scans a jsonex document (JSON with comments, trailing commas and lisp values) and records the byte span of
## every key and value, without building a `JsonNodeEx`. Used to edit config files in place: only the bytes of
## the edited entry change, so comments and formatting everywhere else are preserved.

type
  JexSpan* = object
    a*: int ## First byte.
    b*: int ## One past the last byte.

  JexValue* = ref object
    span*: JexSpan
    kind*: JsonexNodeKind
    entries*: seq[JexEntry] ## Objects only, in file order.
    items*: seq[JexValue] ## Arrays only.
    closeAt*: int ## Position of the closing `}` / `]`, objects and arrays only.

  JexEntry* = object
    key*: string ## Decoded key including `+` / `*` prefixes and dots.
    keySpan*: JexSpan ## Includes the quotes.
    value*: JexValue
    commaAt*: int ## Position of the comma following the entry, -1 if there is none.

proc tokSpan(p: JsonexParser): JexSpan =
  JexSpan(a: p.offsetBase + p.tokenStartPos, b: p.offsetBase + p.bufpos)

proc scanValue(p: var JsonexParser, depth: int): JexValue {.raises: [CatchableError].} =
  if depth > 1000:
    raiseParseErr(p, "value")
  result = JexValue(span: p.tokSpan)
  case p.tok
  of tkString:
    result.kind = JsonexNodeKind.JString
    discard getTok(p)
  of tkInt:
    result.kind = JsonexNodeKind.JInt
    discard getTok(p)
  of tkFloat:
    result.kind = JsonexNodeKind.JFloat
    discard getTok(p)
  of tkTrue, tkFalse:
    result.kind = JsonexNodeKind.JBool
    discard getTok(p)
  of tkNull:
    result.kind = JsonexNodeKind.JNull
    discard getTok(p)
  of tkParenLe:
    result.kind = JsonexNodeKind.JLispVal
    let (_, len) = parseLispSingle(p.buf.toOpenArray(p.bufpos - 1, p.buf.high))
    p.bufpos += len - 1
    result.span.b = p.offsetBase + p.bufpos
    discard getTok(p)
  of tkCurlyLe:
    result.kind = JsonexNodeKind.JObject
    discard getTok(p)
    while p.tok != tkCurlyRi:
      if p.tok != tkString:
        raiseParseErr(p, "string literal as key")
      var entry = JexEntry(key: p.a, keySpan: p.tokSpan, commaAt: -1)
      discard getTok(p)
      eat(p, tkColon)
      entry.value = scanValue(p, depth + 1)
      if p.tok == tkComma:
        entry.commaAt = p.tokSpan.a
        result.entries.add entry
        discard getTok(p)
      else:
        result.entries.add entry
        break
    result.closeAt = p.tokSpan.a
    result.span.b = p.tokSpan.b
    eat(p, tkCurlyRi)
  of tkBracketLe:
    result.kind = JsonexNodeKind.JArray
    discard getTok(p)
    while p.tok != tkBracketRi:
      result.items.add scanValue(p, depth + 1)
      if p.tok != tkComma:
        break
      discard getTok(p)
    result.closeAt = p.tokSpan.a
    result.span.b = p.tokSpan.b
    eat(p, tkBracketRi)
  of tkError, tkCurlyRi, tkBracketRi, tkColon, tkComma, tkEof:
    raiseParseErr(p, "value")

proc scanJsonex*(text: string): JexValue {.raises: [CatchableError].} =
  ## Raises if `text` isn't valid jsonex.
  var p: JsonexParser
  p.open(newStringStream(text), "", bufferSize = max(8192, text.len + 16))
  try:
    discard getTok(p)
    result = scanValue(p, 0)
    eat(p, tkEof)
  finally:
    p.close()

## Editing
##
## Settings are addressed by a path of names, e.g. `@["ui", "toast", "style"]`. A key in the file can cover
## several segments (`"ui.toast.style"`), can have `+` / `*` prefixes per segment and can be nested in objects
## (`"ui": {"toast": {"style": ..}}`). All of these forms address the same setting.

type
  KeyMode* = enum
    Unchanged
    Extend ## `+` prefix: extend the value of the parent layer.
    Override ## No prefix: replace the value of the parent layer.

  SettingLocation* = object
    keySpan*: JexSpan
    valueSpan*: JexSpan
    prefix*: char ## Prefix of the last key segment: `+`, `*` or `\0`.
    duplicates*: int ## Number of earlier entries for the same setting, the last entry is the effective one.

  KeySegment = object
    name: string
    prefix: char
    a: int ## Slice of the key covering prefix and name.
    b: int

  Found = object
    host: JexValue
    index: int
    depth: int ## Number of path segments consumed by the ancestors of the entry.

  Edit = tuple[a, b: int, repl: string]

proc slice(text: string, s: JexSpan): string = text[s.a ..< s.b]

proc findSep(key: string, start: int): int =
  result = key.find('.', start)
  while result != -1 and result + 1 <= key.high and key[result + 1] == '.':
    result = key.find('.', result + 2)

proc splitKey(key: string): seq[KeySegment] =
  var prevI = 0
  var i = key.findSep(0)
  while true:
    let e = if i == -1: key.len else: i
    var segment = KeySegment(a: prevI, b: e)
    var nameStart = prevI
    if nameStart < e and key[nameStart] in {'+', '*'}:
      segment.prefix = key[nameStart]
      inc nameStart
    segment.name = key[nameStart ..< e].replace("..", ".")
    result.add segment
    if i == -1:
      break
    prevI = i + 1
    i = key.findSep(prevI)

proc matchesPath(text: string, e: JexEntry, path: seq[string], depth: int): int =
  ## Returns the number of path segments covered by the key of `e` starting at `depth`, or 0 if the key doesn't
  ## match. Keys containing escape sequences are never matched.
  if text.find('\\', e.keySpan.a, e.keySpan.b - 1) >= 0:
    return 0
  let segments = splitKey(e.key)
  if segments.len > path.len - depth:
    return 0
  for k, s in segments:
    if s.name != path[depth + k]:
      return 0
  return segments.len

proc findExact(text: string, host: JexValue, path: seq[string], depth: int, found: var seq[Found]) =
  for i, e in host.entries:
    let n = text.matchesPath(e, path, depth)
    if n == 0:
      continue
    if n == path.len - depth:
      found.add Found(host: host, index: i, depth: depth)
    elif e.value.kind == JsonexNodeKind.JObject:
      text.findExact(e.value, path, depth + n, found)

proc findHost(text: string, host: JexValue, path: seq[string], depth: int, best: var tuple[host: JexValue, depth: int]) =
  for e in host.entries:
    let n = text.matchesPath(e, path, depth)
    if n == 0 or n >= path.len - depth or e.value.kind != JsonexNodeKind.JObject:
      continue
    if depth + n >= best.depth:
      best = (e.value, depth + n)
    text.findHost(e.value, path, depth + n, best)

proc lineStart(text: string, pos: int): int =
  result = pos
  while result > 0 and text[result - 1] notin {'\n', '\r'}:
    dec result

proc lineEnd(text: string, pos: int): int =
  result = pos
  while result < text.len and text[result] notin {'\n', '\r'}:
    inc result

proc indentOf(text: string, pos: int): string =
  var i = text.lineStart(pos)
  while i < text.len and text[i] in {' ', '\t'}:
    result.add text[i]
    inc i

proc isBlank(text: string, a, b: int): bool =
  for i in a ..< b:
    if text[i] notin {' ', '\t', '\r', '\n'}:
      return false
  return true

proc skipEol(text: string, pos: int): int =
  result = pos
  if result < text.len and text[result] == '\r':
    inc result
  if result < text.len and text[result] == '\n':
    inc result

proc applyEdits(text: string, edits: seq[Edit]): string =
  result = text
  for e in edits.sortedByIt(-it.a):
    result = result[0 ..< e.a] & e.repl & result[e.b .. ^1]

proc formatValue(value: JsonNodeEx, indent, unit, eol: string): string =
  ## Single line for scalars and short lists of scalars, otherwise multiple lines indented by `unit`. All lines
  ## but the first are prefixed with `indent`.
  if value.kind notin {JsonexNodeKind.JObject, JsonexNodeKind.JArray}:
    result.toUgly(value)
    return

  let isEmpty = if value.kind == JsonexNodeKind.JObject: value.fields.len == 0 else: value.elems.len == 0
  if isEmpty:
    result.toUgly(value)
    return

  if value.kind == JsonexNodeKind.JArray and value.elems.allIt(it.kind notin {JsonexNodeKind.JObject, JsonexNodeKind.JArray}):
    let items = value.elems.mapIt((var s = ""; s.toUgly(it); s))
    let single = "[" & items.join(", ") & "]"
    if single.len <= 80:
      return single

  let lines = value.pretty(1).split('\n')
  for i, line in lines:
    if i > 0:
      result.add eol
      result.add indent
    var k = 0
    while k < line.len and line[k] == ' ':
      inc k
    result.add unit.repeat(k)
    result.add line[k .. ^1]

proc detectUnit(text: string, root: JexValue): string =
  if root.entries.len > 0:
    let indent = text.indentOf(root.entries[0].keySpan.a)
    if indent.len > 0:
      return indent
  return "    "

proc keyText(path: seq[string], lastPrefix: char): string =
  for i, name in path:
    if i > 0:
      result.add '.'
    if i == path.high and lastPrefix != '\0':
      result.add lastPrefix
    result.add escapeJsonexUnquoted(name, escapePeriod = true)

proc locateSetting*(text: string, path: seq[string]): Result[Option[SettingLocation], string] =
  ## Finds the effective entry (the last one) of a setting. `ok(none)` if the setting isn't in the text.
  if path.len == 0:
    return err("Empty setting path")
  let root = try:
    scanJsonex(text)
  except CatchableError as e:
    return err("Failed to parse: " & e.msg)
  if root.kind != JsonexNodeKind.JObject:
    return err("Top level value is not an object")

  var found: seq[Found]
  text.findExact(root, path, 0, found)
  if found.len == 0:
    return ok(SettingLocation.none)
  let f = found[^1]
  let e = f.host.entries[f.index]
  let segments = splitKey(e.key)
  ok(SettingLocation(keySpan: e.keySpan, valueSpan: e.value.span, prefix: segments[^1].prefix,
    duplicates: found.len - 1).some)

proc setSetting*(text: string, path: seq[string], value: JsonNodeEx, mode: KeyMode = Unchanged): Result[string, string] =
  ## Sets the value of a setting, replacing the effective entry or adding a new one. Everything else in `text` stays
  ## as it is. A new entry is added to the deepest existing object along the path, or the top level object.
  ## New entries use a `+` key for arrays and objects by default so they extend the parent layer.
  if path.len == 0:
    return err("Empty setting path")
  if value.isNil:
    return err("No value")
  let root = try:
    scanJsonex(text)
  except CatchableError as e:
    return err("Failed to parse: " & e.msg)
  if root.kind != JsonexNodeKind.JObject:
    return err("Top level value is not an object")

  let eol = if "\r\n" in text: "\r\n" else: "\n"
  let unit = text.detectUnit(root)
  var edits: seq[Edit]

  var found: seq[Found]
  text.findExact(root, path, 0, found)

  if found.len > 0:
    let f = found[^1]
    let e = f.host.entries[f.index]
    let indent = text.indentOf(e.keySpan.a)
    edits.add (e.value.span.a, e.value.span.b, formatValue(value, indent, unit, eol))

    if mode != Unchanged and text.find('\\', e.keySpan.a, e.keySpan.b - 1) < 0:
      let last = splitKey(e.key)[^1]
      let at = e.keySpan.a + 1 + last.a
      let wanted = if mode == Extend: "+" else: ""
      if (last.prefix == '+') != (mode == Extend):
        let current = if last.prefix != '\0': 1 else: 0
        edits.add (at, at + current, wanted)
  else:
    var best = (host: root, depth: 0)
    text.findHost(root, path, 0, best)
    let host = best.host

    let prefix = case mode
      of Extend: '+'
      of Override: '\0'
      of Unchanged:
        if value.kind in {JsonexNodeKind.JObject, JsonexNodeKind.JArray}: '+' else: '\0'
    let hostIndent = text.indentOf(host.span.a)

    template entryText(indent: string): string =
      "\"" & keyText(path[best.depth .. ^1], prefix) & "\": " & formatValue(value, indent, unit, eol)

    if host.entries.len == 0:
      let childIndent = hostIndent & unit
      if text.isBlank(host.span.a + 1, host.closeAt):
        edits.add (host.span.a + 1, host.closeAt, eol & childIndent & entryText(childIndent) & eol & hostIndent)
      elif text.isBlank(text.lineStart(host.closeAt), host.closeAt):
        let at = text.lineStart(host.closeAt)
        edits.add (at, at, childIndent & entryText(childIndent) & eol)
      else:
        edits.add (host.closeAt, host.closeAt, entryText(hostIndent))
    else:
      let last = host.entries[^1]
      let afterLast = if last.commaAt >= 0: last.commaAt + 1 else: last.value.span.b
      let trailingComma = last.commaAt >= 0
      if text.find({'\n', '\r'}, afterLast, host.closeAt - 1) < 0:
        let entry = entryText(hostIndent)
        if trailingComma:
          edits.add (afterLast, afterLast, " " & entry & ",")
        else:
          edits.add (afterLast, afterLast, ", " & entry)
      else:
        let childIndent = text.indentOf(last.keySpan.a)
        let at = text.lineEnd(afterLast)
        let newEntry = eol & childIndent & entryText(childIndent) & (if trailingComma: "," else: "")
        if not trailingComma and at == last.value.span.b:
          edits.add (at, at, "," & newEntry)
        else:
          if not trailingComma:
            edits.add (last.value.span.b, last.value.span.b, ",")
          edits.add (at, at, newEntry)

  let newText = text.applyEdits(edits)
  try:
    discard scanJsonex(newText)
  except CatchableError as e:
    return err("Edit produced invalid text: " & e.msg)
  ok(newText)

proc setKeyMode*(text: string, path: seq[string], mode: KeyMode): Result[string, string] =
  ## Switches the effective entry of a setting between extending (`+` key) and overriding (plain key) the parent
  ## layer. Only the prefix of the key changes, not the value. `ok(text)` unchanged if the setting isn't in the
  ## text or already has the wanted mode.
  if path.len == 0:
    return err("Empty setting path")
  if mode == Unchanged:
    return ok(text)
  let root = try:
    scanJsonex(text)
  except CatchableError as e:
    return err("Failed to parse: " & e.msg)
  if root.kind != JsonexNodeKind.JObject:
    return err("Top level value is not an object")

  var found: seq[Found]
  text.findExact(root, path, 0, found)
  if found.len == 0:
    return ok(text)
  let e = found[^1].host.entries[found[^1].index]
  if text.find('\\', e.keySpan.a, e.keySpan.b - 1) >= 0:
    return err("The key contains escapes")
  let last = splitKey(e.key)[^1]
  if (last.prefix == '+') == (mode == Extend):
    return ok(text)
  let at = e.keySpan.a + 1 + last.a
  let current = if last.prefix != '\0': 1 else: 0
  let newText = text.applyEdits(@[(at, at + current, if mode == Extend: "+" else: "")])
  try:
    discard scanJsonex(newText)
  except CatchableError as e:
    return err("Edit produced invalid text: " & e.msg)
  ok(newText)

proc removeSetting*(text: string, path: seq[string]): Result[string, string] =
  ## Removes the effective entry of a setting. `ok(text)` unchanged if the setting isn't in the text.
  if path.len == 0:
    return err("Empty setting path")
  let root = try:
    scanJsonex(text)
  except CatchableError as e:
    return err("Failed to parse: " & e.msg)
  if root.kind != JsonexNodeKind.JObject:
    return err("Top level value is not an object")

  var found: seq[Found]
  text.findExact(root, path, 0, found)
  if found.len == 0:
    return ok(text)

  let f = found[^1]
  let host = f.host
  let e = host.entries[f.index]
  let start = e.keySpan.a
  let finish = if e.commaAt >= 0: e.commaAt + 1 else: e.value.span.b
  var edits: seq[Edit]

  let lineA = text.lineStart(start)
  let lineB = text.lineEnd(finish)
  let rest = text[finish ..< lineB].strip()
  let wholeLine = text.isBlank(lineA, start) and (rest.len == 0 or rest.startsWith("//")) and lineB <= host.closeAt

  let hasPrev = f.index > 0
  let prevComma = if hasPrev: host.entries[f.index - 1].commaAt else: -1
  if wholeLine:
    if e.commaAt < 0 and prevComma >= 0:
      # The removed entry was the last one, don't leave a dangling comma behind.
      edits.add (prevComma, prevComma + 1, "")
    edits.add (lineA, text.skipEol(lineB), "")
  elif e.commaAt >= 0:
    var b = finish
    while b < text.len and text[b] in {' ', '\t'}:
      inc b
    edits.add (start, b, "")
  elif prevComma >= 0:
    edits.add (prevComma, finish, "")
  else:
    edits.add (start, finish, "")

  let newText = text.applyEdits(edits)
  try:
    discard scanJsonex(newText)
  except CatchableError as ex:
    return err("Edit produced invalid text: " & ex.msg)
  ok(newText)
