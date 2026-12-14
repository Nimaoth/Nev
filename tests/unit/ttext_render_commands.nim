discard """
  action: "run"
  cmd: "nim $target --app:console --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

include ../../modules/text/widget_builder_text_document
{.pop.}
{.pop.}
{.pop.}
{.pop.}

import std/[unittest, sequtils]
import nuigi/core/vecmath as nuiMath
import nuigi/core/array_view
import text_component, text_editor_component
import misc/[event, jsonex]

proc measureCommandText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.runeLen.int.float32 * fontSize, fontSize * 2)
  result.ascent = fontSize

proc measureStyledCommandText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags, layout: UiTextLayoutOptions,
    runs: openArray[UiTextStyleRun], sizeScale: float32): UiTextArrangement {.raises: [].} =
  for i in 0 ..< text.len:
    var size = fontSize
    for run in runs:
      if i >= run.start.int and i < (run.start + run.length).int and
          UiTextStyleField.FontSize in run.fields:
        size = run.fontSize * sizeScale
        break
    result.size.x += size
  result.size.y = fontSize * 2

type CommandFixture = object
  builder: UiBuilder
  editor: TextDocumentEditor
  storage: TextDocumentEditorNuiStorage

proc newCommandFixture(content: string, split = false): CommandFixture =
  result.builder = newBuilder(measureCommandText)
  let document = TextDocument(isInitialized: true, textComponent: newTextComponent())
  document.textComponent.buffer = initBuffer(content = content)
  let displayMap = DisplayMap.new()
  displayMap.setBuffer(document.buffer.snapshot.clone())
  result.editor = TextDocumentEditor(document: document, displayMap: displayMap,
    config: ConfigStore.new("render-command-test", "", nil, newJexObject()),
    decorations: newDecorationComponent(displayMap))
  result.storage = TextDocumentEditorNuiStorage(editor: result.editor,
    arena: initArena(), lineHeight: 20, charWidth: 10, itemHeightHint: 20,
    cursorDisplayLine: -1, lineNumbers: LineNumbers.None,
    displayLineCount: result.editor.numDisplayLines)
  if split:
    let overlay = displayMap.overlay
    let id = overlay.allocateId().get
    let old = overlay.snapshot.clone()
    let patch = overlay.snapshot.addOverlay(point(0, 1)...point(0, 1), "XY", id)
    overlay.onUpdated.invoke((overlay, old, patch, @[id]))

proc render(f: var CommandFixture, mesh = false) =
  discard f.builder.beginUiFrame(300, 200)
  createNuiIter(f.editor, f.storage, f.builder)
  f.storage.textIter.seekLine(0)
  discard f.storage.textIter.next()
  f.storage.chunkIndex.setLen(0)
  f.builder.node:
    discard f.builder.size(300, 200)
    var height = 20.0'f32
    f.builder.buildInteractiveTextLineNui(0, f.storage, f.editor, height)
  f.builder.endUiFrame(buildMeshRenderCommands = mesh)

suite "Text line rendering":
  test "block cursor follows styled glyph widths, including at the end of a line":
    for merged in [false, true]:
      for column in 0..2:
        var f = newCommandFixture("ab")
        f.editor.platform = Platform(supportsThinCursor: false)
        f.editor.textEditorComponent = newTextEditorComponent(f.editor.document)
        f.editor.textEditorComponent.displayMap = f.editor.displayMap
        f.editor.textEditorComponent.setSelections(@[point(0, column)...point(0, column)])
        if merged:
          f.builder.measureStyledText = measureStyledCommandText
        f.builder.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize = 10
        var row = PrecomputedRow(realLine: 0, text: "ab")
        for i in 0..1:
          row.chunks.add PrecomputedChunk(
            point: point(0, i), endPoint: point(0, i + 1),
            displayPoint: displayPoint(0, i), displayEndPoint: displayPoint(0, i + 1),
            len: 1, textOffset: i, textLen: 1, fontScale: if i == 0: 1.0 else: 2.0)
        row.finalizeRow(merged, 10)
        discard f.builder.beginUiFrame(300, 200)
        var cursorLayer = -1
        f.builder.node:
          discard f.builder.size(300, 200)
          f.builder.nodeStorageParent()
          let rootIndex = f.builder.currentNodeIndex
          let storage = f.builder.getOrCreateTextEditorNuiStorage(f.builder.currentNode)
          storage.editor = f.editor
          storage.theme = Theme()
          storage.charWidth = 10
          storage.lineHeight = 20
          storage.lineNumbers = LineNumbers.None
          storage.cursorDisplayLine = -1
          var height = 20.0'f32
          f.builder.buildInteractiveTextLineNui(0, storage, f.editor, height, row.addr)
          let anchor = f.builder.nuiPopupAnchor(storage, point(0, column), measureBlockWidth = true)
          check anchor.found
          check anchor.blockWidth == (if column == 0: 10 else: 20)
          f.builder.node:
            cursorLayer = f.builder.currentNodeIndex
            discard f.builder.deferBuild(buildTextCursorNui, rootIndex)
        f.builder.endUiFrame()
        let children = f.builder.children(cursorLayer).toSeq
        require children.len == 2
        check f.builder.frame.nodes[children[0]].size.x == (if column == 0: 10 else: 20)
        if column < 2:
          let glyph = f.builder.frame.nodes[children[1]]
          require glyph.textIndex > 0
          check f.builder.frame.texts[glyph.textIndex.int - 1].fontSize ==
            (if column == 0: 10 else: 20)

  test "merged runs break where the inline diff highlight changes":
    var row = PrecomputedRow(realLine: 0, text: "abcdef")
    for i, kind in [dhNone, dhNone, dhChanged, dhChanged, dhNone, dhNone]:
      row.chunks.add PrecomputedChunk(len: 1, textOffset: i, textLen: 1, diffHighlight: kind)
    row.finalizeRow(true, 10.0'f32)
    check row.segments.mapIt((it.kind, it.diffHighlight, it.textStart, it.textLen)) == @[
      (fskRun, dhNone, 0, 2), (fskRun, dhChanged, 2, 2), (fskRun, dhNone, 4, 2)]
    check row.segments[1].styleRuns.len == 2
    row.segments.setLen(0)
    row.finalizeRow(false, 10.0'f32)
    check row.segments.len == 6

  test "multiple chunks retain independent text nodes and bounds":
    for mesh in [false, true]:
      var f = newCommandFixture("abc", split = true)
      f.render(mesh)
      require f.storage.chunkIndex.len >= 3
      var nodes: seq[int]
      var x = 0.0'f32
      for i, entry in f.storage.chunkIndex:
        check entry.nodeIndex notin nodes
        nodes.add entry.nodeIndex
        let node = f.builder.frame.nodes[entry.nodeIndex]
        check entry.posX == x
        check node.size.x > 0
        require node.textIndex > 0
        let text = f.builder.frame.texts[node.textIndex.int - 1]
        check text.text.value.len > 0
        f.builder.frameCtx.input.mouse =
          f.builder.absoluteNodePos(entry.nodeIndex) + nuiMath.vec2(node.size.x / 2, 5)
        check f.builder.nuiMouseChunkIndex(f.storage) == i
        let anchor = f.builder.nuiPopupAnchor(f.storage, entry.point)
        check anchor.found
        x += node.size.x
      if not mesh:
        check f.builder.frameOutput.commands.countIt(
          it.kind == CmdText and it.nodeIndex.int in nodes) == nodes.len

  test "highlights measure individual chunks and terminal repaint stays selective":
    var f = newCommandFixture("abc", split = true)
    f.render()
    let color = chroma.color(0, 0, 1, 1)
    f.builder.appendTextHighlightNui(f.storage,
      ((0, 2), (0, 3)), color, false)
    require f.storage.highlightCommands.len == 2
    for i in 0 ..< 2:
      let entry = f.storage.chunkIndex[i + 1]
      let width = f.builder.frame.nodes[entry.nodeIndex].size.x
      check f.storage.highlightCommands[i].pos.x == entry.posX + width / 2
      check f.storage.highlightCommands[i].size.x == width / 2
    f.storage.highlightCommands.setLen(0)
    f.builder.backendType = UiBackendType.Terminal
    f.builder.appendTextHighlightNui(f.storage,
      ((0, 2), (0, 3)), color, false)
    require f.storage.highlightCommands.len == 4
    for i in 0 ..< 2:
      check f.storage.highlightCommands[i + 2].kind == CmdText
      check f.storage.highlightCommands[i + 2].textIndex ==
        f.builder.frame.nodes[f.storage.chunkIndex[i + 1].nodeIndex].textIndex

  test "inline custom widgets keep their measured space between chunk nodes":
    var f = newCommandFixture("abc")
    let renderer = proc(id: int64, size: vmath.Vec2, localOffset: int,
        builder: var UiBuilder): vmath.Vec2 {.gcsafe, raises: [].} =
      builder.node:
        discard builder.size(size.x + 30, 60)
      vmath.vec2(size.x + 30, 60)
    let renderId = f.editor.decorations.addCustomRenderer(renderer)
    let overlay = f.editor.displayMap.overlay
    let id = overlay.allocateId().get
    let old = overlay.snapshot.clone()
    let patch = overlay.snapshot.addOverlay(point(0, 1)...point(0, 1),
      "XY", id, renderId = renderId.int64,
      location = overlay_map.OverlayRenderLocation.Inline)
    overlay.onUpdated.invoke((overlay, old, patch, @[id]))
    f.render()
    require f.storage.chunkIndex.len == 3
    let entries = f.storage.chunkIndex
    check entries[2].posX == entries[1].posX +
      f.builder.frame.nodes[entries[1].nodeIndex].size.x + 30
    let row = f.builder.frame.nodes[entries[0].nodeIndex].parent
    check f.builder.frame.nodes[row].size.y == 60

  test "empty lines keep an indexed placeholder text node":
    var f = newCommandFixture("")
    f.render()
    require f.storage.chunkIndex.len == 1
    let entry = f.storage.chunkIndex[0]
    let node = f.builder.frame.nodes[entry.nodeIndex]
    require node.textIndex > 0
    check f.builder.frame.texts[node.textIndex.int - 1].text.value == " "
    check entry.point == entry.endPoint


  test "context chunk styles sizes and underlines survive rendering":
    var b = newBuilder(measureCommandText)
    discard b.beginUiFrame(200, 100)
    b.node:
      let color = rgba(1, 0, 0, 1)
      let underline = rgba(0, 1, 0, 1)
      b.buildTextContextChunksNui([
        TextContextChunk(text: "ab", color: color, fontSize: 24,
          textFlags: {UiTextFlag.Bold, UiTextFlag.Italic, UiTextFlag.Underline},
          underlineColor: underline)])
      let node = b.frame.nodes[b.lastNodeIndex]
      let text = b.frame.texts[node.textIndex.int - 1]
      check text.text.value == "ab"
      check text.fontSize == 24
      check text.textFlags == {UiTextFlag.Bold, UiTextFlag.Italic, UiTextFlag.Underline}
      check text.textColor == color
      check text.underlineColor == underline
      check node.size.x == 48
      check node.size.y == 48
    b.endUiFrame()

  test "context text retains independent chunk measurements":
    var b = newBuilder(measureCommandText)
    discard b.beginUiFrame(200, 100)
    b.layoutHorizontal:
      discard b.size(200, 100)
      let owner = b.currentNodeIndex
      b.buildTextContextChunksNui([
        TextContextChunk(text: "ab", fontSize: 16, color: rgba(1, 0, 0, 1)),
        TextContextChunk(text: "cd", fontSize: 24, color: rgba(0, 1, 0, 1))])
      let chunks = b.children(owner).toSeq
      require chunks.len == 2
      check b.frame.nodes[chunks[0]].size == nuiMath.vec2(32, 32)
      check b.frame.nodes[chunks[1]].size == nuiMath.vec2(48, 48)
    b.endUiFrame()
