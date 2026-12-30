import std/[json, options, tables, strutils, strformat]
import results
import misc/[jsonex, jsonex_edit, custom_async, custom_logger]
import vfs, config_store

export jsonex_edit.KeyMode

{.push gcsafe.}
{.push raises: [].}

logCategory "settings-edit"

## Changes settings in config files on disk. The file is edited in place (see `jsonex_edit`), so comments and
## formatting are preserved, and the result is checked: nothing but the edited setting may change.

proc sameValue(a, b: JsonNodeEx, compareExtend = true): bool =
  if a.isNil or b.isNil:
    return a.isNil and b.isNil
  if a.kind != b.kind or (compareExtend and a.extend != b.extend):
    return false
  case a.kind
  of JsonexNodeKind.JObject:
    if a.fields.len != b.fields.len:
      return false
    for key, value in a.fields.pairs:
      if key notin b.fields or not sameValue(value, b.fields[key], compareExtend):
        return false
    return true
  of JsonexNodeKind.JArray:
    if a.elems.len != b.elems.len:
      return false
    for i in 0..a.elems.high:
      if not sameValue(a.elems[i], b.elems[i], compareExtend):
        return false
    return true
  else:
    return a == b

proc evaluate(text: string): JsonNodeEx {.raises: [CatchableError].} =
  ConfigStore.new("verify", "", nil, text.parseJsonex()).settings

proc lookup(root: JsonNodeEx, path: seq[string]): JsonNodeEx =
  result = root
  for name in path:
    if result.isNil or result.kind != JsonexNodeKind.JObject:
      return nil
    result = result.fields.getOrDefault(name)

proc onlyChanged(a, b: JsonNodeEx, path: seq[string], depth: int): bool =
  ## True if `a` and `b` are equal apart from the setting at `path` and the objects leading to it.
  let aFields = if a.isNil or a.kind != JsonexNodeKind.JObject: newJexObject() else: a
  let bFields = if b.isNil or b.kind != JsonexNodeKind.JObject: newJexObject() else: b
  for key in aFields.fields.keys:
    if key notin bFields.fields and key != path[depth]:
      return false
  for key, bValue in bFields.fields.pairs:
    let aValue = aFields.fields.getOrDefault(key)
    if key == path[depth]:
      if depth < path.high and not onlyChanged(aValue, bValue, path, depth + 1):
        return false
    elif not sameValue(aValue, bValue):
      return false
  return true

proc setSettingText*(text: string, key: string, value: JsonNodeEx, mode = KeyMode.Unchanged): Result[string, string] =
  ## Sets `key` (dotted path) in the config file `text`.
  let path = key.split('.')
  let newText = ?setSetting(text, path, value, mode)
  try:
    let before = evaluate(text)
    let after = evaluate(newText)
    if not onlyChanged(before, after, path, 0):
      return err(&"Refusing to edit '{key}': the edit would change other settings")
    let written = after.lookup(path)
    if written.isNil or not sameValue(written, value, compareExtend = false):
      return err(&"Refusing to edit '{key}': the file doesn't contain the new value afterwards")
    if mode != KeyMode.Unchanged and written.extend != (mode == KeyMode.Extend):
      return err(&"Refusing to edit '{key}': the extend mode didn't change")
  except CatchableError as e:
    return err("Failed to check the edit: " & e.msg)
  ok(newText)

proc setKeyModeText*(text: string, key: string, mode: KeyMode): Result[string, string] =
  ## Switches `key` (dotted path) in the config file `text` between extending and overriding the parent layer.
  let path = key.split('.')
  let newText = ?setKeyMode(text, path, mode)
  if newText == text:
    return ok(text)
  try:
    let before = evaluate(text)
    let after = evaluate(newText)
    if not onlyChanged(before, after, path, 0):
      return err(&"Refusing to edit '{key}': the edit would change other settings")
    let old = before.lookup(path)
    let written = after.lookup(path)
    if old.isNil or written.isNil or not sameValue(old, written, compareExtend = false):
      return err(&"Refusing to edit '{key}': the value changed")
    if written.extend != (mode == KeyMode.Extend):
      return err(&"Refusing to edit '{key}': the extend mode didn't change")
  except CatchableError as e:
    return err("Failed to check the edit: " & e.msg)
  ok(newText)

proc removeSettingText*(text: string, key: string): Result[string, string] =
  ## Removes `key` (dotted path) from the config file `text`.
  let path = key.split('.')
  let newText = ?removeSetting(text, path)
  try:
    if not onlyChanged(evaluate(text), evaluate(newText), path, 0):
      return err(&"Refusing to remove '{key}': the edit would change other settings")
  except CatchableError as e:
    return err("Failed to check the edit: " & e.msg)
  ok(newText)

var fileLocks: Table[string, AsyncLock]

proc lockFor(filename: string): AsyncLock =
  {.cast(gcsafe).}:
    if filename notin fileLocks:
      fileLocks[filename] = newAsyncLock()
    return fileLocks[filename]

proc editSettingsFile(vfs: VFS, filename: string, store: ConfigStore,
    edit: proc(text: string): Result[string, string] {.gcsafe, raises: [].}): Future[Result[void, string]] {.async: (raises: []).} =
  if filename.len == 0 or filename.startsWith("settings://"):
    return err("The settings store isn't backed by a file")

  # Edits of one file run one after another, each one reads the result of the previous one.
  let lock = lockFor(filename)
  try:
    await lock.acquire()
  except CancelledError:
    return err("Cancelled")
  defer:
    try:
      lock.release()
    except AsyncLockError:
      discard

  # Always edit what is on disk, not the (possibly outdated) text the store was loaded from.
  var text = "{\n}\n"
  if (await vfs.getFileKind(filename)).isSome:
    try:
      text = await vfs.read(filename)
    except IOError as e:
      return err(&"Failed to read '{filename}': {e.msg}")

  let newText = edit(text)
  if newText.isErr:
    return err(newText.error)
  if newText.get == text:
    return ok()

  try:
    await vfs.write(filename, newText.get)
  except IOError as e:
    return err(&"Failed to write '{filename}': {e.msg}")

  if store.isNil:
    # The file didn't have a store yet, the file watcher loads it.
    return ok()

  try:
    store.setSettings(newText.get.parseJsonex())
    store.originalText = newText.get
  except CatchableError as e:
    return err(&"Failed to reload '{filename}': {e.msg}")
  ok()

proc writeSettingToFile*(vfs: VFS, filename: string, store: ConfigStore, key: string, value: JsonNodeEx,
    mode = KeyMode.Unchanged): Future[Result[void, string]] {.async: (raises: []).} =
  ## Sets `key` in the config file `filename`, which is created if it doesn't exist. `store` is the store
  ## loaded from that file, if there is one, and is updated.
  let r = await editSettingsFile(vfs, filename, store, proc(text: string): Result[string, string] =
    setSettingText(text, key, value, mode))
  if r.isErr:
    log lvlError, &"Failed to write setting '{key}': {r.error}"
  return r

proc setKeyModeInFile*(vfs: VFS, filename: string, store: ConfigStore, key: string, mode: KeyMode): Future[Result[void, string]] {.async: (raises: []).} =
  ## Switches `key` in the config file `filename` between extending and overriding the parent layer, the value
  ## stays as it is. `store` is the store loaded from that file, if there is one, and is updated.
  let r = await editSettingsFile(vfs, filename, store, proc(text: string): Result[string, string] =
    setKeyModeText(text, key, mode))
  if r.isErr:
    log lvlError, &"Failed to change the mode of setting '{key}': {r.error}"
  return r

proc removeSettingFromFile*(vfs: VFS, filename: string, store: ConfigStore, key: string): Future[Result[void, string]] {.async: (raises: []).} =
  ## Removes `key` from the config file `filename` and updates `store` if there is one.
  let r = await editSettingsFile(vfs, filename, store, proc(text: string): Result[string, string] =
    removeSettingText(text, key))
  if r.isErr:
    log lvlError, &"Failed to remove setting '{key}': {r.error}"
  return r

proc writeSetting*(vfs: VFS, store: ConfigStore, key: string, value: JsonNodeEx,
    mode = KeyMode.Unchanged): Future[Result[void, string]] {.async: (raises: []).} =
  ## Sets `key` in the config file of `store` and updates the store.
  if store.isNil:
    return err("The settings store isn't backed by a file")
  return await writeSettingToFile(vfs, store.filename, store, key, value, mode)

proc removeSetting*(vfs: VFS, store: ConfigStore, key: string): Future[Result[void, string]] {.async: (raises: []).} =
  ## Removes `key` from the config file of `store` and updates the store.
  if store.isNil:
    return err("The settings store isn't backed by a file")
  return await removeSettingFromFile(vfs, store.filename, store, key)
