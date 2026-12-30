#use config_store
import std/[tables, strutils]
import misc/jsonex
import service
import nuigi
import nuigi/widgets/textfield
import config_store

const currentSourcePath2 = currentSourcePath()
include module_base

## Registry of the widgets the settings editor uses to show and edit the value of a setting.
##
## A renderer is registered for
## - an exact key (`lsp.typescript.command`),
## - a prefix (`debugger.*`, every setting below `debugger`),
## - a `SettingKind` (all settings of that kind), or
## - a whole subtree (`registerSettingSubtreeRenderer("lsp", ...)`): the editor shows a single row for `lsp`
##   instead of the settings below it, and the renderer edits the entire value.
## The most specific registration wins: exact key, longest prefix, kind, then the built-in text field.
## A renderer builds the node(s) of the value cell and reports changes through the context, which takes care of
## the scope selected in the editor.
##
## `searchText` adds strings which the fuzzy search matches in addition to the name, key and docs.

{.push gcsafe.}
{.push raises: [].}

const
  SettingValueFieldWidth* = 250.0'f32 ## Width of text fields, fits the fixed value column of the editor.
  FallbackSettingRenderer* = 0 ## Handle of the built-in text field.

type
  SettingRendererHandle* = int

  SettingActions* = ref object
    ## Implemented by the editor, called by renderers.
    commit*: proc(key: string, value: JsonNodeEx) {.gcsafe, raises: [].}
    reset*: proc(key: string) {.gcsafe, raises: [].}
    fail*: proc(key: string, message: string) {.gcsafe, raises: [].}

  SettingEditState* = ref object
    ## State of the edit fields, owned by the editor and passed to every renderer.
    buffers*: Table[string, string] ## Text of the edit fields by setting key
    synced*: Table[string, string] ## Value the buffer was initialized from
    inputNodes*: seq[UiNodeId] ## Text fields made with `settingTextField`, they get all input while focused.

  SettingRenderContext* = object
    key*: string
    name*: string
    desc*: ptr SettingDescription ## Valid while rendering.
    text*: string ## Effective value as text, unquoted for strings. JSON for objects and arrays.
    ownText*: string ## Value in the scope selected in the editor as JSON, empty if that scope doesn't set it.
    isSet*: bool ## The scope selected in the editor sets the setting.
    actions*: SettingActions
    state*: SettingEditState

  SettingRenderer* = proc(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].}
  SettingSearchText* = proc(desc: SettingDescription): seq[string] {.gcsafe, raises: [].}

  SettingRendererMode = enum
    Exact, Prefix, ByKind, Subtree, GroupRow

  SettingRendererEntry = object
    mode: SettingRendererMode
    pattern: string
    kind: SettingKind
    renderer: SettingRenderer ## nil for removed entries
    searchText: SettingSearchText

  SettingRenderers* = ref object of DynamicService
    entries: seq[SettingRendererEntry] ## The index is the handle, 0 is the fallback.

func serviceName*(_: typedesc[SettingRenderers]): string = "SettingRenderers"

proc commit*(ctx: SettingRenderContext, value: JsonNodeEx) =
  ctx.actions.commit(ctx.key, value)

proc reset*(ctx: SettingRenderContext) =
  ctx.actions.reset(ctx.key)

proc fail*(ctx: SettingRenderContext, message: string) =
  ctx.actions.fail(ctx.key, message)

# DLL API
{.push modrtl, gcsafe, raises: [].}
proc registerSettingRenderer*(self: SettingRenderers, pattern: string, renderer: SettingRenderer,
  searchText: SettingSearchText): SettingRendererHandle
proc registerSettingKindRenderer*(self: SettingRenderers, kind: SettingKind, renderer: SettingRenderer,
  searchText: SettingSearchText): SettingRendererHandle
proc registerSettingSubtreeRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer,
  searchText: SettingSearchText): SettingRendererHandle
proc unregisterSettingRenderer*(self: SettingRenderers, handle: SettingRendererHandle)
proc resolveSettingRenderer*(self: SettingRenderers, key: string, kind: SettingKind): SettingRendererHandle
proc findSettingSubtreeRenderer*(self: SettingRenderers, key: string): SettingRendererHandle
  ## Handle of the renderer which takes over the subtree at `key`, or 0 (`FallbackSettingRenderer`).
  ## A subtree registered as `prefix.*` takes over every direct child of `prefix`, each as its own subtree.
proc settingSubtreeKeys*(self: SettingRenderers): seq[string]
  ## Keys of the subtrees registered without a wildcard, the editor lists them even if nothing sets them.
proc registerSettingGroupRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer,
  searchText: SettingSearchText): SettingRendererHandle
  ## Shows `renderer` in the value cell of the group row of `key` (the group of settings below it stays), e.g. to
  ## add entries to an object whose entries each have their own renderer.
proc findSettingGroupRenderer*(self: SettingRenderers, key: string): SettingRendererHandle
proc getSettingRenderer*(self: SettingRenderers, handle: SettingRendererHandle): SettingRenderer
proc settingSearchText*(self: SettingRenderers, handle: SettingRendererHandle, desc: SettingDescription): string
{.pop.}

proc settingTextField*(b: var UiBuilder, state: SettingEditState, text: var string, hint: string,
    minWidth, maxWidth: float32): bool =
  ## Text field which the editor knows about, so it can route all input to it while it has focus.
  ## Renderers must use this instead of `textField`.
  let index = b.nodes.len
  result = b.textField(text, hint, minWidth = minWidth, maxWidth = maxWidth)
  if index < b.nodes.len:
    let id = b.nodes[index].id
    if id notin state.inputNodes:
      state.inputNodes.add id

proc registerSettingRenderer*(self: SettingRenderers, pattern: string, renderer: SettingRenderer): SettingRendererHandle =
  self.registerSettingRenderer(pattern, renderer, nil)

proc registerSettingKindRenderer*(self: SettingRenderers, kind: SettingKind, renderer: SettingRenderer): SettingRendererHandle =
  self.registerSettingKindRenderer(kind, renderer, nil)

proc registerSettingSubtreeRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer): SettingRendererHandle =
  self.registerSettingSubtreeRenderer(key, renderer, nil)

proc registerSettingGroupRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer): SettingRendererHandle =
  self.registerSettingGroupRenderer(key, renderer, nil)

# Implementation
when implModule:
  import std/[options]
  import results
  import misc/[custom_async, custom_logger]
  from nuigi/widgets import checkbox, dropdown
  import nuigi/widgets/textfield

  logCategory "setting-renderers"

  proc add(self: SettingRenderers, entry: SettingRendererEntry): SettingRendererHandle =
    self.entries.add entry
    return self.entries.high

  proc registerSettingRenderer*(self: SettingRenderers, pattern: string, renderer: SettingRenderer,
      searchText: SettingSearchText): SettingRendererHandle =
    if pattern.endsWith(".*"):
      return self.add SettingRendererEntry(mode: Prefix, pattern: pattern[0 ..< ^1], renderer: renderer, searchText: searchText)
    return self.add SettingRendererEntry(mode: Exact, pattern: pattern, renderer: renderer, searchText: searchText)

  proc registerSettingKindRenderer*(self: SettingRenderers, kind: SettingKind, renderer: SettingRenderer,
      searchText: SettingSearchText): SettingRendererHandle =
    return self.add SettingRendererEntry(mode: ByKind, kind: kind, renderer: renderer, searchText: searchText)

  proc registerSettingSubtreeRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer,
      searchText: SettingSearchText): SettingRendererHandle =
    return self.add SettingRendererEntry(mode: Subtree, pattern: key, renderer: renderer, searchText: searchText)

  proc registerSettingGroupRenderer*(self: SettingRenderers, key: string, renderer: SettingRenderer,
      searchText: SettingSearchText): SettingRendererHandle =
    return self.add SettingRendererEntry(mode: GroupRow, pattern: key, renderer: renderer, searchText: searchText)

  proc findSettingGroupRenderer*(self: SettingRenderers, key: string): SettingRendererHandle =
    for i in 1 ..< self.entries.len:
      let entry = self.entries[i].addr
      if entry.renderer != nil and entry.mode == GroupRow and entry.pattern == key:
        result = i

  proc unregisterSettingRenderer*(self: SettingRenderers, handle: SettingRendererHandle) =
    if handle > FallbackSettingRenderer and handle < self.entries.len:
      self.entries[handle].renderer = nil

  proc resolveSettingRenderer*(self: SettingRenderers, key: string, kind: SettingKind): SettingRendererHandle =
    var exact = FallbackSettingRenderer
    var prefix = FallbackSettingRenderer
    var prefixLen = 0
    var byKind = FallbackSettingRenderer
    for i in 1 ..< self.entries.len:
      let entry = self.entries[i].addr
      if entry.renderer == nil:
        continue
      case entry.mode
      of Exact:
        if entry.pattern == key:
          exact = i
      of Prefix:
        if key.startsWith(entry.pattern) and entry.pattern.len >= prefixLen:
          prefix = i
          prefixLen = entry.pattern.len
      of ByKind:
        if entry.kind == kind:
          byKind = i
      of Subtree, GroupRow:
        discard
    if exact != FallbackSettingRenderer:
      return exact
    if prefix != FallbackSettingRenderer:
      return prefix
    return byKind

  proc findSettingSubtreeRenderer*(self: SettingRenderers, key: string): SettingRendererHandle =
    for i in 1 ..< self.entries.len:
      let entry = self.entries[i].addr
      if entry.renderer == nil or entry.mode != Subtree:
        continue
      if entry.pattern == key:
        result = i
      elif entry.pattern.endsWith(".*"):
        let prefix = entry.pattern[0 ..< ^1]
        if key.startsWith(prefix) and key.len > prefix.len and '.' notin key[prefix.len .. ^1]:
          result = i

  proc settingSubtreeKeys*(self: SettingRenderers): seq[string] =
    for entry in self.entries:
      if entry.renderer != nil and entry.mode == Subtree and not entry.pattern.endsWith(".*"):
        result.add entry.pattern

  proc getSettingRenderer*(self: SettingRenderers, handle: SettingRendererHandle): SettingRenderer =
    if handle in 0 ..< self.entries.len and self.entries[handle].renderer != nil:
      return self.entries[handle].renderer
    return self.entries[FallbackSettingRenderer].renderer

  proc settingSearchText*(self: SettingRenderers, handle: SettingRendererHandle, desc: SettingDescription): string =
    if handle in 0 ..< self.entries.len and self.entries[handle].renderer != nil and
        self.entries[handle].searchText != nil:
      return self.entries[handle].searchText(desc).join(" ")

  proc parseInput(desc: SettingDescription, text: string, outValue: var JsonNodeEx, error: var string): bool =
    case desc.kind
    of SettingKind.Int:
      try:
        outValue = newJexInt(parseBiggestInt(text.strip()))
        return true
      except ValueError:
        error = "Expected an integer"
    of SettingKind.Float:
      try:
        outValue = newJexFloat(parseFloat(text.strip()))
        return true
      except ValueError:
        error = "Expected a number"
    of SettingKind.String:
      outValue = newJexString(text)
      return true
    else:
      try:
        outValue = text.parseJsonex()
        return true
      except CatchableError as e:
        if desc.kind == SettingKind.Regex:
          outValue = newJexString(text)
          return true
        error = "Invalid JSON: " & e.msg
    return false

  proc textFieldRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    let key = ctx.key
    if key notin ctx.state.buffers or ctx.state.synced.getOrDefault(key) != ctx.text:
      ctx.state.buffers[key] = ctx.text
      ctx.state.synced[key] = ctx.text
    var buffer = ctx.state.buffers[key]
    let terminal = b.backendType == UiBackendType.Terminal
    let submitted = b.settingTextField(ctx.state, buffer, ctx.name, minWidth = if terminal: 0.0'f32 else: SettingValueFieldWidth,
      maxWidth = if terminal: 28.0'f32 else: SettingValueFieldWidth)
    ctx.state.buffers[key] = buffer
    if not submitted:
      return
    if buffer.len == 0 and ctx.desc.optional:
      ctx.reset()
      return
    var parsed: JsonNodeEx
    var error = ""
    if ctx.desc[].parseInput(buffer, parsed, error):
      ctx.commit(parsed)
    else:
      ctx.fail(error)

  proc boolRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    if ctx.desc.list:
      textFieldRenderer(b, ctx)
      return
    var checked = ctx.text == "true"
    if b.checkbox("", checked):
      ctx.commit(newJexBool(checked))

  proc enumRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    if ctx.desc.list:
      textFieldRenderer(b, ctx)
      return
    var selected = ctx.desc.enumValues.find(ctx.text)
    if b.dropdown(ctx.desc.enumValues, selected, "Select"):
      if selected in 0 ..< ctx.desc.enumValues.len:
        ctx.commit(newJexString(ctx.desc.enumValues[selected]))

  proc registerBuiltinRenderers(self: SettingRenderers) =
    # The first entry is the fallback, it can't be removed or replaced.
    self.entries.add SettingRendererEntry(mode: ByKind, kind: SettingKind.Json, renderer: textFieldRenderer)
    discard self.registerSettingKindRenderer(SettingKind.Bool, boolRenderer, nil)
    discard self.registerSettingKindRenderer(SettingKind.Enum, enumRenderer,
      proc(desc: SettingDescription): seq[string] {.gcsafe, raises: [].} = desc.enumValues)

  proc init_module_setting_renderers*() {.cdecl, exportc, dynlib.} =
    getServices().addService(SettingRenderers(
      initImpl: proc(self: Service): Future[Result[void, ref CatchableError]] {.gcsafe, async: (raises: []).} =
        self.SettingRenderers.registerBuiltinRenderers()
        return ok()
    ))
