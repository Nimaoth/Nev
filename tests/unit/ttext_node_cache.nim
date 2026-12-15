discard """
  action: "run"
  cmd: "nim $target -d:nuiDebug --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

include ../../modules/text/widget_builder_text_document
{.pop.}
{.pop.}
{.pop.}
{.pop.}

import std/[unittest, importutils, sequtils, json, tables, options, strutils]
import text/text_editor {.all.}
from scripting_api as api import nil
import command_service, command_component
import nuigi/core/vecmath as nuiMath
import nuigi/core/array_view
import text_component, inlay_hint_component
import completion
import misc/[id, jsonex]

proc measureCachedText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.runeLen.int.float32 * 10, 20)

proc createTextCache(context: pointer, width, height: int): UiImageId
    {.nimcall, gcsafe, raises: [].} =
  UiImageId(1)

proc freeTextCache(context: pointer, image: UiImageId) {.nimcall, gcsafe, raises: [].} =
  discard

type TextCacheFixture = object
  builder: UiBuilder
  editor: TextDocumentEditor
  rootIndex: int
  storage: TextDocumentEditorNuiStorage

proc newTextCacheFixture(content = "abc\n".repeat(100)): TextCacheFixture =
  privateAccess(TextDocumentEditor)
  result.builder = newBuilder(measureCachedText)
  result.builder.createCacheTextureFn = createTextCache
  result.builder.freeCacheTextureFn = freeTextCache
  let document = TextDocument(isInitialized: true, textComponent: newTextComponent())
  document.textComponent.buffer = initBuffer(content = content)
  let displayMap = DisplayMap.new()
  displayMap.setBuffer(document.buffer.snapshot.clone())
  let services = Services()
  services.addService(ThemeService.serviceName, ThemeService(theme: Theme()))
  let editor = TextDocumentEditor(document: document, displayMap: displayMap,
    services: services, renderHeader: false,
    platform: Platform(supportsThinCursor: true,
      charWidthImpl: proc(self: Platform): float {.gcsafe, raises: [].} = 10,
      lineHeightImpl: proc(self: Platform): float {.gcsafe, raises: [].} = 20),
    config: ConfigStore.new("cache-test", "", nil, newJexObject()),
    textEditorComponent: newTextEditorComponent(document))
  editor.textEditorComponent.displayMap = displayMap
  editor.addComponent(editor.textEditorComponent)
  editor.decorations = newDecorationComponent(displayMap)
  editor.addComponent(editor.decorations)
  editor.inlayHints = newInlayHintComponent(displayMap)
  editor.addComponent(editor.inlayHints)
  editor.config.setTextWrapLines(false)
  editor.config.setUiSyntaxHighlighting(false)
  editor.config.setUiLineNumbers(LineNumbers.None)
  result.editor = editor

proc render(f: var TextCacheFixture,
    input = UiInputSnapshot(mouse: nuiMath.vec2(250, 150)), mesh = false,
    fitContentY = false) =
  var b = f.builder.addr
  discard b[].beginUiFrame(300, 200, input)
  b[].node("test-overlays"):
    discard b[].size(300, 200)
    b[].overlays = b[].currentNode.id
  b[].node:
    if fitContentY:
      discard b[].width(200).fitY()
    else:
      discard b[].size(200, 100)
    f.rootIndex = b[].frame.nodes.len
    f.editor.createUINui(b[])
  b[].endUiFrame(buildMeshRenderCommands = mesh)
  for index in 0 ..< b[].frame.nodes.len:
    let storage = b[].nodeStorageGet(b[].frame.nodes[index].addr)
    if storage != nil and storage of TextDocumentEditorNuiStorage:
      f.storage = TextDocumentEditorNuiStorage(storage)
      break

proc cached(f: TextCacheFixture): bool =
  {CopiedFromPreviousFrame, UseCachedTexture} <=
    f.builder.frame.nodes[f.rootIndex].flags

proc popupIndex(f: TextCacheFixture): int =
  for index, node in f.builder.frame.nodes:
    if node.debugName == "text-completions-popup-overlay":
      return index
  -1

proc cursorLayerIndex(f: TextCacheFixture): int =
  for index, node in f.builder.frame.nodes:
    if node.debugName == "text-cursor-layer":
      return index
  -1

proc gutterLayerIndex(f: TextCacheFixture): int =
  for index, node in f.builder.frame.nodes:
    if node.debugName == "text-gutter-background":
      return index
  -1

proc enableCompletionPopup(f: var TextCacheFixture) =
  privateAccess(TextDocumentEditor)
  f.editor.active = true
  f.editor.showCompletions = true
  f.editor.completionsDirty = false
  f.editor.completions = @[Completion(item: CompletionItem(label: "cachedCompletion"))]
  f.editor.completionMatches = @[(index: 0, score: 0.0)]
  f.editor.completionMatchPositions[0] = @[]
  f.editor.markDirty()

suite "Text editor whole-root cache":
  test "line numbers align right and highlight every cursor line":
    var f = newTextCacheFixture("abc\n".repeat(12))
    f.editor.config.setUiLineNumbers(LineNumbers.Absolute)
    f.editor.textEditorComponent.setSelections(@[point(0, 0)...point(0, 0),
      point(10, 0)...point(10, 0)])
    f.render(fitContentY = true)
    f.storage.theme.colors["line-number-text.foreground"] = chroma.color(0.5, 0.5, 0.5)
    f.storage.theme.colors["line-number-active-text.foreground"] = chroma.color(1, 1, 1)
    f.editor.markDirty()
    f.render(fitContentY = true)
    var first, tenth, eleventh, text = -1
    for index, node in f.builder.frame.nodes:
      if node.textIndex > 0:
        let value = f.builder.nodeText(index).text
        if value == "1".uiString: first = index
        if value == "10".uiString: tenth = index
        if value == "11".uiString: eleventh = index
        if value == "abc".uiString and text < 0: text = index
    require first >= 0 and tenth >= 0 and eleventh >= 0 and text >= 0
    let right = f.builder.absoluteNodePos(first).x + f.builder.frame.nodes[first].size.x
    for index in [tenth, eleventh]:
      check f.builder.absoluteNodePos(index).x + f.builder.frame.nodes[index].size.x == right
    check f.builder.absoluteNodePos(text).x - right == f.storage.charWidth
    check f.builder.nodeText(first).textColor == rgba(1, 1, 1, 1)
    check f.builder.nodeText(tenth).textColor == rgba(0.5, 0.5, 0.5, 1)
    check f.builder.nodeText(eleventh).textColor == rgba(1, 1, 1, 1)
    f.builder.clearWidgetCaches()

  test "context line numbers align with the same right padding":
    var b = newBuilder(measureCachedText)
    let storage = TextDocumentEditorNuiStorage(lineNumbers: LineNumbers.Absolute,
      gutterWidthPx: 30, charWidth: 10, lineHeight: 20)
    discard b.beginUiFrame(100, 100)
    b.layoutVertical:
      discard b.width(30).fitY()
      b.buildTextContextGutterNui(storage, "1", 0)
      b.buildTextContextGutterNui(storage, "10", 9)
    b.endUiFrame()
    var first, tenth = -1
    for index, node in b.frame.nodes:
      if node.textIndex > 0:
        if b.nodeText(index).text == "1".uiString: first = index
        if b.nodeText(index).text == "10".uiString: tenth = index
    require first >= 0 and tenth >= 0
    let right = b.absoluteNodePos(first).x + b.frame.nodes[first].size.x
    check b.absoluteNodePos(tenth).x + b.frame.nodes[tenth].size.x == right
    check right == 20
    b.clearWidgetCaches()

  test "converted line number colors follow the cursor and reset with the theme":
    var f = newTextCacheFixture("aaa\nbbb")
    f.editor.config.setUiLineNumbers(LineNumbers.Absolute)
    f.render()
    let converted = loadFromString("""{"colors": {
      "editor.foreground": "#D8D2C6",
      "editorLineNumber.foreground": "#726C7A80",
      "editorLineNumber.activeForeground": "#B0A99F"
    }}""")
    require converted.isSome
    f.storage.theme.colors = converted.get.colors
    f.builder.syncThemeStyles(f.storage.theme)
    f.editor.markDirty()
    f.render()
    var first, second = -1
    for index, node in f.builder.frame.nodes:
      if node.textIndex > 0:
        if f.builder.nodeText(index).text == "1".uiString: first = index
        if f.builder.nodeText(index).text == "2".uiString: second = index
    require first >= 0 and second >= 0
    check f.builder.nodeText(first).textColor == rgba(176/255, 169/255, 159/255, 1)
    check f.builder.nodeText(second).textColor == rgba(114/255, 108/255, 122/255, 128/255)

    f.editor.textEditorComponent.setSelections(@[point(1, 0)...point(1, 0)])
    f.editor.markDirty()
    f.render()
    first = -1
    second = -1
    for index, node in f.builder.frame.nodes:
      if node.textIndex > 0:
        if f.builder.nodeText(index).text == "1".uiString: first = index
        if f.builder.nodeText(index).text == "2".uiString: second = index
    require first >= 0 and second >= 0
    check f.builder.nodeText(first).textColor == rgba(114/255, 108/255, 122/255, 128/255)
    check f.builder.nodeText(second).textColor == rgba(176/255, 169/255, 159/255, 1)

    f.storage.theme.colors.clear()
    f.builder.syncThemeStyles(f.storage.theme)
    f.editor.markDirty()
    f.render()
    let fallback = f.builder.themeTextStyle(UiStyleIndexDefaultText)[].textColor
    var checked = 0
    for index, node in f.builder.frame.nodes:
      if node.textIndex > 0 and f.builder.nodeText(index).text in ["1".uiString, "2".uiString]:
        check f.builder.nodeText(index).textColor == fallback
        checked.inc
    check checked == 2
    f.builder.clearWidgetCaches()

  test "gutter background follows the theme and covers number and sign columns":
    var f = newTextCacheFixture("abc")
    f.editor.config.setUiLineNumbers(LineNumbers.Absolute)
    f.editor.config.setTextSignsShow(core_settings.SignColumnShowKind.Yes)
    f.editor.config.setTextSignsMaxWidth(2)
    discard f.editor.decorations.addSign(idNone(), 0, "BP", width = 2)
    f.render()
    check f.gutterLayerIndex == -1

    f.storage.theme.colors["line-number.background"] = chroma.color(0.2, 0.4, 0.6, 0.5)
    f.editor.markDirty()
    f.render()
    let gutterIndex = f.gutterLayerIndex
    require gutterIndex >= 0
    let gutter = f.builder.frame.nodes[gutterIndex]
    check f.storage.signColumnWidthPx > 0
    check gutter.size.x == f.storage.gutterWidthPx + f.storage.signColumnWidthPx
    check gutter.size.y == f.builder.frame.nodes[gutter.parent].size.y
    check gutter.size.y > f.storage.lineHeight
    check f.builder.nodeStyle(gutterIndex)[].fillColor == rgba(0.2, 0.4, 0.6, 0.5)

    f.editor.config.setTextSignsShow(core_settings.SignColumnShowKind.Number)
    f.editor.markDirty()
    f.render()
    require f.gutterLayerIndex >= 0
    check f.builder.frame.nodes[f.gutterLayerIndex].size.x == f.storage.gutterWidthPx

    f.editor.config.setTextSignsShow(core_settings.SignColumnShowKind.Yes)
    f.editor.config.setUiLineNumbers(LineNumbers.None)
    f.editor.markDirty()
    f.render()
    require f.gutterLayerIndex >= 0
    check f.builder.frame.nodes[f.gutterLayerIndex].size.x == f.storage.signColumnWidthPx

    f.storage.theme.colors.clear()
    f.editor.markDirty()
    f.render()
    check f.gutterLayerIndex == -1
    f.builder.clearWidgetCaches()

  test "gutter background scrolls with the columns and disappears when hidden":
    var f = newTextCacheFixture("x".repeat(100))
    f.editor.config.setUiLineNumbers(LineNumbers.Absolute)
    f.render()
    f.storage.theme.colors["line-number.background"] = chroma.color(0.2, 0.4, 0.6)
    f.editor.markDirty()
    f.render()
    check f.storage.listStorage.maxItemWidth > 200
    f.storage.listStorage.scrollByX(10)
    f.editor.markDirty()
    f.render()
    let gutter = f.gutterLayerIndex
    require gutter >= 0
    check f.storage.listStorage.scrollOffsetX == 10
    check f.builder.frame.nodes[gutter].pos.x == -10
    f.editor.config.setUiLineNumbers(LineNumbers.None)
    f.editor.config.setTextSignsShow(core_settings.SignColumnShowKind.No)
    f.editor.markDirty()
    f.render()
    check f.gutterLayerIndex == -1
    f.builder.clearWidgetCaches()

  test "gutter background covers fit-height editors":
    var f = newTextCacheFixture("abc\ndef")
    f.editor.config.setUiLineNumbers(LineNumbers.Absolute)
    f.render(fitContentY = true)
    f.storage.theme.colors["line-number.background"] = chroma.color(0.2, 0.4, 0.6)
    f.editor.markDirty()
    f.render(fitContentY = true)
    let gutter = f.gutterLayerIndex
    require gutter >= 0
    check f.builder.frame.nodes[gutter].size.y >= 2 * f.storage.lineHeight
    f.builder.clearWidgetCaches()

  test "completion popup stays visible during idle and continuous off-editor hover":
    var f = newTextCacheFixture()
    f.render()
    f.render()
    check f.cached
    f.enableCompletionPopup()
    f.render()
    require f.popupIndex >= 0
    check not f.cached
    for frame in 0 ..< 12:
      let index = f.popupIndex
      require index >= 0
      let pos = f.builder.absoluteNodePos(index)
      f.render(UiInputSnapshot(mouse: pos + nuiMath.vec2(220 + frame.float32, 10),
        mouseDelta: nuiMath.vec2(1, 0)))
      check f.popupIndex >= 0
      check not f.cached
      check f.builder.wasHovered(f.popupIndex, includeChildren = true)
    for frame in 0 ..< 3:
      f.render()
      check f.popupIndex >= 0
      check not f.cached
    f.editor.showCompletions = false
    f.editor.markDirty()
    f.render()
    check f.popupIndex == -1
    f.render()
    check f.cached
    f.builder.clearWidgetCaches()

suite "Text cursor rendering":
  test "cursor moves to selection and cache resumes on the next frame":
    for mesh in [false, true]:
      var f = newTextCacheFixture()
      f.render(mesh = mesh)
      f.render(mesh = mesh)
      check f.cached
      f.editor.textEditorComponent.setSelections(@[point(0, 3)...point(0, 3)])
      f.editor.markDirty()
      f.render(mesh = mesh)
      require f.cursorLayerIndex >= 0
      let layer = f.cursorLayerIndex
      let children = f.builder.children(layer).toSeq
      require children.len == 1
      let cursor = children[0]
      check f.builder.frame.nodes[cursor].pos.x == 30
      check not f.editor.dirty
      f.render(mesh = mesh)
      check f.cached
      check not f.builder.anythingAnimating
      f.builder.clearWidgetCaches()

  test "multiple block cursors retain independent positions and inverted glyphs":
    var f = newTextCacheFixture()
    f.editor.platform.supportsThinCursor = false
    f.editor.textEditorComponent.setSelections(@[
      point(0, 0)...point(0, 0), point(1, 0)...point(1, 0)])
    f.render()
    f.editor.textEditorComponent.setSelections(@[
      point(0, 2)...point(0, 2), point(1, 1)...point(1, 1)])
    f.editor.markDirty()
    f.render()
    let layer = f.cursorLayerIndex
    let children = f.builder.children(layer).toSeq
    require children.len == 4
    check f.builder.frame.nodes[children[0]].pos.x == 20
    check f.builder.frame.nodes[children[0]].size.x == 10
    check f.builder.frame.nodes[children[2]].pos.x == 10
    for child in [children[1], children[3]]:
      check f.builder.frame.nodes[child].textIndex > 0
    f.builder.clearWidgetCaches()

  test "cursor theme overrides preserve transparency and reset on switch":
    var f = newTextCacheFixture()
    f.render()
    f.storage.theme.colors["cursor-text.foreground"] = chroma.color(0, 1, 0, 0.5)
    f.builder.syncThemeStyles(f.storage.theme)
    f.editor.textEditorComponent.setSelections(@[point(0, 3)...point(0, 3)])
    f.editor.markDirty()
    f.render()
    let cursor = f.builder.children(f.cursorLayerIndex).toSeq[0]
    check f.builder.nodeStyle(cursor)[].fillColor == rgba(0.0, 1.0, 0.0, 0.5)
    f.storage.theme.colors.clear()
    f.builder.syncThemeStyles(f.storage.theme)
    f.editor.textEditorComponent.setSelections(@[point(0, 0)...point(0, 0)])
    f.editor.markDirty()
    f.render()
    let reset = f.builder.children(f.cursorLayerIndex).toSeq[0]
    let fg = f.builder.themeTextStyle(UiStyleIndexCursorText)[].textColor
    check f.builder.nodeStyle(reset)[].fillColor == fg
    f.builder.clearWidgetCaches()

  test "converted theme gives block cursor and glyph distinct colors":
    var f = newTextCacheFixture()
    f.editor.platform.supportsThinCursor = false
    f.render()
    let converted = loadFromString("""{"colors": {
      "editor.background": "#102030",
      "editor.foreground": "#CCDDEE",
      "editorCursor.foreground": "#ABCDEF",
      "editorCursor.background": "#123456",
      "editor.lineHighlightBackground": "#ABCDEF"
    }}""")
    require converted.isSome
    f.storage.theme.colors = converted.get.colors
    f.builder.syncThemeStyles(f.storage.theme)
    f.editor.markDirty()
    f.render()
    let children = f.builder.children(f.cursorLayerIndex).toSeq
    require children.len == 2
    let cursor = f.builder.nodeStyle(children[0])[].fillColor
    let glyphNode = f.builder.frame.nodes[children[1]]
    require glyphNode.textIndex > 0
    let glyph = f.builder.frame.texts[glyphNode.textIndex.int - 1].textColor
    check cursor == f.builder.themeTextStyle(UiStyleIndexCursorText)[].textColor
    check glyph == f.builder.themeStyle(UiStyleIndexCursor)[].fillColor
    check glyph != cursor
    f.builder.clearWidgetCaches()

  test "hidden and offscreen cursors do not render":
    for hidden in [false, true]:
      var f = newTextCacheFixture()
      f.render()
      f.editor.textEditorComponent.setSelections(@[point(0, 3)...point(0, 3)])
      f.editor.markDirty()
      f.render()
      require f.builder.childCount(f.cursorLayerIndex) == 1
      if hidden:
        f.editor.cursorVisible = false
      else:
        f.editor.textEditorComponent.setSelections(@[point(99, 0)...point(99, 0)])
      f.editor.markDirty()
      f.render()
      check f.builder.childCount(f.cursorLayerIndex) == 0
      check not f.builder.anythingAnimating
      f.builder.clearWidgetCaches()

suite "Text editor whole-root cache":
  test "clean root copies rendered text and dirty rebuild refreshes chunk indices":
    var f = newTextCacheFixture()
    f.render()
    require f.storage != nil
    require f.storage.chunkIndex.len > 0
    let chunkCount = f.storage.chunkIndex.len
    f.render()
    check f.cached
    check f.storage.chunkIndex.len == chunkCount
    f.editor.markDirty()
    f.render()
    check not f.cached
    check not f.editor.dirty
    require f.storage.chunkIndex.len > 0
    for entry in f.storage.chunkIndex:
      let node = f.builder.frame.nodes[entry.nodeIndex]
      require node.textIndex > 0
      check f.builder.frame.texts[node.textIndex.int - 1].text.value.len > 0
    f.render()
    check f.cached
    f.builder.clearWidgetCaches()

  test "hover and pending scroll rebuild and smooth scrolling continues off-root":
    var f = newTextCacheFixture()
    f.render()
    f.render()
    check f.cached
    f.render(UiInputSnapshot(mouse: nuiMath.vec2(50, 25)))
    check not f.cached
    f.render(UiInputSnapshot(mouse: nuiMath.vec2(50, 25),
      wheel: nuiMath.vec2(0, -1)))
    check not f.cached
    let before = f.storage.listStorage.scrollOffsetY
    f.render()
    check not f.cached
    check f.storage.listStorage.scrollOffsetY > before
    for i in 0 ..< 60:
      f.render()
    check f.cached
    f.editor.textEditorComponent.nuiPendingScrollDeltaY = 20
    f.render()
    check not f.cached
    check f.editor.textEditorComponent.nuiPendingScrollDeltaY == 0
    f.builder.clearWidgetCaches()

suite "64-bit editor IDs":
  test "text editor JSON preserves the generation bits":
    let original = api.TextDocumentEditor(id: 4294967296'u64)
    let encoded = original.toJson()
    check encoded["id"].getBiggestInt == 4294967296'i64
    var decoded: api.TextDocumentEditor
    decoded.fromJsonHook(encoded)
    check decoded.id == original.id

  test "typed command arguments preserve distinct ID generation bits":
    let arguments = newJexArray()
    arguments.add newJexInt(4294967296'i64)
    let id = getArg[EditorIdNew](arguments, nil, 0, "editor")
    check id.uint64 == 4294967296'u64
    check newJInt(4294967296'i64).jsonTo(EditorIdNew).uint64 == id.uint64

  test "active commands receive the full editor ID as context":
    let commands = CommandServiceImpl(services: Services())
    commands.commands["text.capture-id"] = command_service.Command(
      name: "capture-id",
      active: true,
      execute: proc(args: string): string {.gcsafe, raises: [CatchableError].} = args,
    )
    let editor = TextDocumentEditor(
      id: 4294967296'u64.EditorIdNew,
      commands: commands,
      commandComponent: CommandComponent(),
    )
    let response = editor.textEditorHandleAction("capture-id", "", record = false)
    require response.isSome
    check response.get.getStr.strip == $editor.id
