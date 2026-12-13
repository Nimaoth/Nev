discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

include ../../modules/text/widget_builder_text_document
{.pop.}
{.pop.}
{.pop.}
{.pop.}

import std/unittest
import nuigi/core/vecmath as nuiMath
import text_component, text_editor_component
import nimsumtree/sumtree
import misc/jsonex
import misc/event
import text/tab_map

proc measureScrollTestText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.runeLen.int.float32 * 10.0'f32, 20.0'f32)

proc measureFontSwitchText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  let charWidth = if fontId == UiFontId(1): 10.0'f32 else: 5.0'f32
  result.size = nuiMath.vec2(text.runeLen.int.float32 * charWidth, 20)

type HorizontalTextFixture = object
  builder: UiBuilder
  editor: TextDocumentEditor
  storage: TextDocumentEditorNuiStorage
  diffStorage: TextDocumentEditorNuiStorage
  highlightNodeIndex: int

proc newHorizontalTextFixture(content: string): HorizontalTextFixture =
  result.builder = newBuilder(measureScrollTestText)
  let document = TextDocument(isInitialized: true, textComponent: newTextComponent())
  document.textComponent.buffer = initBuffer(content = content)
  let displayMap = DisplayMap.new()
  displayMap.setBuffer(document.textComponent.buffer.snapshot.clone())
  result.editor = TextDocumentEditor(document: document, displayMap: displayMap,
    platform: Platform(supportsThinCursor: true),
    config: ConfigStore.new("horizontal-test", "", nil, newJexObject()),
    textEditorComponent: newTextEditorComponent(document))
  result.editor.textEditorComponent.displayMap = displayMap
  result.editor.addComponent(result.editor.textEditorComponent)
  result.editor.decorations = newDecorationComponent(displayMap)
  result.editor.config.setTextWrapLines(false)

proc buildTestPane(fixture: var HorizontalTextFixture, editor: TextDocumentEditor,
    isDiffSide, fitContentY: bool, heightHint: float32, restoreAnchor,
    consumeVerticalRequest: bool, leader: UiAnchoredVirtualListStorage
    ): TextDocumentEditorNuiStorage =
  var b = fixture.builder.addr
  b[].nodeStorageParent()
  let rootIndex = b[].currentNodeIndex
  let storage = b[].getOrCreateTextEditorNuiStorage(b[].currentNode)
  storage.editor = editor
  if not storage.arena.isValid:
    storage.arena = initArena()
  storage.lineHeight = 20
  storage.charWidth = 10
  storage.itemHeightHint = heightHint
  storage.lineNumbers = LineNumbers.None
  storage.cursorDisplayLine = -1
  storage.whitespaceChar = "."
  storage.chunkIndex.setLen(0)
  createNuiIter(editor, storage, b[])
  storage.renderDiff = fixture.editor.diffEditor != nil and fixture.editor.diffChanges.isSome
  storage.isDiffSide = isDiffSide
  editor.updateLineCache(storage, b[])
  b[].node("horizontal-text-body"):
    discard b[].fillX()
    if fitContentY:
      discard b[].fitY()
    else:
      discard b[].fillY()
    discard b[].buildTextLinesListNui(rootIndex,
      editor.nuiDisplayLineCount(storage.renderDiff), fitContentY, leader)
    if restoreAnchor and leader == nil:
      editor.restoreScrollAnchorNui(storage)
      storage.cacheTextTrailingSpaceHeight(100)
    if consumeVerticalRequest and leader == nil:
      let tec = editor.textEditorComponent
      if tec.nuiPendingScrollTo.isSome:
        let request = tec.nuiPendingScrollTo.get
        let row = editor.displayMap.toDisplayPoint(request.point).row.int
        if storage.listStorage.scrollToItem(row, storage.listStorage.viewportHeight,
            7.5, request.center, request.centerOffscreen, rangeHeight = storage.lineHeight):
          tec.nuiPendingScrollTo = none(tuple[point: Point, center: bool, centerOffscreen: bool, snap: bool])
  if leader == nil:
    b[].node("horizontal-text-highlights"):
      fixture.highlightNodeIndex = b[].currentNodeIndex
      discard b[].noHover().deferBuild(buildTextHighlightsNui, rootIndex)
  return storage

proc renderFrame(fixture: var HorizontalTextFixture, fitContentY = false,
    heightHint = 20.0'f32, restoreAnchor = false, consumeVerticalRequest = false,
    input = default(UiInputSnapshot)) =
  var b = fixture.builder.addr
  discard b[].beginUiFrame(200, 100, input)
  b[].node("horizontal-text-root"):
    discard b[].width(200)
    if fitContentY:
      discard b[].fitY()
    else:
      discard b[].height(100)
    if fixture.editor.diffEditor != nil and fixture.editor.diffChanges.isSome:
      b[].node("text-current-pane"):
        discard b[].anchorsX(0.5, 1).finishAnchors()
        if fitContentY: discard b[].fitY()
        else: discard b[].fillY()
        fixture.storage = fixture.buildTestPane(fixture.editor, false, fitContentY,
          heightHint, restoreAnchor, consumeVerticalRequest, nil)
      b[].node("text-diff-pane"):
        discard b[].anchorsX(0, 0.5).finishAnchors()
        if fitContentY: discard b[].fitY()
        else: discard b[].fillY()
        fixture.diffStorage = fixture.buildTestPane(fixture.editor.diffEditor, true,
          fitContentY, heightHint, restoreAnchor, consumeVerticalRequest,
          fixture.storage.listStorage)
    else:
      fixture.storage = fixture.buildTestPane(fixture.editor, false, fitContentY,
        heightHint, restoreAnchor, consumeVerticalRequest, nil)
  b[].endUiFrame(buildRenderCommands = false)
proc addHeightOverlay(fixture: var HorizontalTextFixture, overlayHeight: ref float32,
    row = 7, location = overlay_map.OverlayRenderLocation.Below) =
  let renderId = fixture.editor.decorations.addCustomRenderer(
    proc(id: int64, size: vmath.Vec2, localOffset: int,
        builder: var UiBuilder): vmath.Vec2 {.gcsafe, raises: [].} =
      builder.node:
        if location == overlay_map.OverlayRenderLocation.Inline:
          discard builder.position(0, size.y).finishAnchors()
        discard builder.size(size.x, overlayHeight[])
      let height = if location == overlay_map.OverlayRenderLocation.Inline:
          size.y + overlayHeight[]
        else:
          overlayHeight[]
      return vmath.vec2(size.x, height))
  let overlays = fixture.editor.displayMap.overlay
  let overlayId = overlays.allocateId().get
  let oldSnapshot = overlays.snapshot.clone()
  let patch = overlays.snapshot.addOverlay(point(row, 0)...point(row, 0),
    " ", overlayId, renderId = renderId.int64,
    location = location)
  overlays.onUpdated.invoke((overlays, oldSnapshot, patch, @[overlayId]))

proc enableDiff(fixture: var HorizontalTextFixture, content: string) =
  let document = TextDocument(isInitialized: true, textComponent: newTextComponent())
  document.textComponent.buffer = initBuffer(content = content)
  let displayMap = DisplayMap.new()
  displayMap.setBuffer(document.buffer.snapshot.clone())
  let diffEditor = TextDocumentEditor(document: document, displayMap: displayMap,
    platform: Platform(supportsThinCursor: true),
    config: ConfigStore.new("horizontal-diff-test", "", nil, newJexObject()),
    textEditorComponent: newTextEditorComponent(document),
    diffParent: fixture.editor)
  diffEditor.textEditorComponent.displayMap = displayMap
  diffEditor.addComponent(diffEditor.textEditorComponent)
  diffEditor.decorations = newDecorationComponent(displayMap)
  diffEditor.config.setTextWrapLines(false)
  fixture.editor.diffEditor = diffEditor
  fixture.editor.diffChanges = newSeq[LineMapping]().some

proc checkDiffLists(fixture: var HorizontalTextFixture) =
  let storage = fixture.storage
  let current = storage.listStorage
  let old = fixture.diffStorage.listStorage
  check current != old
  check current.scrollOffsetY == old.scrollOffsetY
  check current.scrollOffsetX == old.scrollOffsetX
  check current.heights == old.heights
  check current.viewportHeight == old.viewportHeight
  check current.maxItemWidth == old.maxItemWidth
  let currentViewport = fixture.builder.firstChildIndex(storage.textListNodeIndex)
  let oldViewport = fixture.builder.firstChildIndex(fixture.diffStorage.textListNodeIndex)
  var currentRows: seq[int]
  var oldRows: seq[int]
  for row in fixture.builder.children(currentViewport): currentRows.add row
  for row in fixture.builder.children(oldViewport): oldRows.add row
  check currentRows.len == oldRows.len
  for i in 0..<min(currentRows.len, oldRows.len):
    let currentRow = fixture.builder.frame.nodes[currentRows[i]]
    let oldRow = fixture.builder.frame.nodes[oldRows[i]]
    check currentRow.pos == oldRow.pos
    check currentRow.size.y == oldRow.size.y

proc refreshTestWrapping(fixture: var HorizontalTextFixture, width: int) =
  let display = fixture.editor.displayMap
  display.wrapMap.wrapWidth = width
  display.wrapMap.wrappedIndent = 2
  display.wrapMap.snapshot.update(display.tabMap.snapshot.clone(), width, 2)
  display.diffMap.setInput(display.wrapMap.snapshot.clone())

proc renderedTextRowTop(fixture: HorizontalTextFixture, row: int): Option[float32] =
  let viewport = fixture.builder.firstChildIndex(fixture.storage.textListNodeIndex)
  let viewportY = fixture.builder.absoluteNodePos(viewport).y
  for entry in fixture.storage.chunkIndex:
    if entry.point.row.int == row:
      return (fixture.builder.absoluteNodePos(entry.nodeIndex).y - viewportY).some
  float32.none

suite "Text horizontal scrolling":
  test "image deletion preserves actual row positions on the first interpolated edit frame":
    for wrapped in [false, true]:
      for newlineDeletion in [false, true]:
        for diff in [false, true]:
          let content = "abcdefghijklmnopqrstuvwx\n" & "abc\n".repeat(29)
          var fixture = newHorizontalTextFixture(content)
          fixture.editor.config.setTextWrapLines(wrapped)
          if diff: fixture.enableDiff(content)
          let width = if wrapped: 10 else: 0
          fixture.refreshTestWrapping(width)
          let imageHeight = new(float32)
          imageHeight[] = 120
          fixture.addHeightOverlay(imageHeight, row = 5,
            location = overlay_map.OverlayRenderLocation.Inline)
          fixture.refreshTestWrapping(width)
          fixture.renderFrame(restoreAnchor = true)
          let list = fixture.storage.listStorage
          let targetRow = fixture.editor.displayMap.toDisplayPoint(point(5, 0)).row.int
          discard list.scrollToItemAtOffset(targetRow, 30)
          fixture.renderFrame(restoreAnchor = true)
          let tec = fixture.editor.textEditorComponent
          let anchorPoint = tec.scrollAnchor.point
          let before = fixture.renderedTextRowTop(anchorPoint.row.int)
          require before.isSome
          require before.get == -10
          let firstPosition = list.getViewportPosition()
          let deleted = if newlineDeletion: point(4, 3)...point(5, 3)
            else: point(5, 0)...point(6, 0)
          imageHeight[] = 0
          discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
          fixture.editor.document.revision.inc
          var patch = Patch[Point]()
          patch.add initEdit(deleted, deleted.a...deleted.a)
          fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
          let editVersion = fixture.editor.displayMap.version
          tec.selection = deleted.a
          tec.requestNuiScrollTo(deleted.a, centerOffscreen = true)
          # No polling or wrap refresh before this frame.
          fixture.renderFrame(restoreAnchor = true, consumeVerticalRequest = true)
          check fixture.editor.displayMap.version == editVersion
          check list.getViewportPosition() == firstPosition
          check fixture.renderedTextRowTop(anchorPoint.row.int) == before
          if diff: fixture.checkDiffLists()
          let visible = list.visibleItemRange()
          check list.itemViewportTop(visible.last) + list.itemHeight(visible.last) >= list.viewportHeight
          fixture.refreshTestWrapping(width)
          fixture.renderFrame(restoreAnchor = true)
          check fixture.renderedTextRowTop(anchorPoint.row.int) == before
          if diff: fixture.checkDiffLists()

  test "deleting the partially visible anchor image starts at its successor on the edit frame":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let imageHeight = new(float32)
    imageHeight[] = 500
    fixture.addHeightOverlay(imageHeight, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    discard list.scrollToItemAtOffset(5, -200)
    fixture.renderFrame(restoreAnchor = true)
    require list.getViewportPosition() == UiListViewportPosition(itemIndex: 5, pixelOffset: -200)
    imageHeight[] = 0
    let deleted = point(5, 0)...point(6, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, deleted.a...deleted.a)
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    fixture.renderFrame(restoreAnchor = true)
    check list.getViewportPosition() == UiListViewportPosition(itemIndex: 5, pixelOffset: 0)
    check fixture.renderedTextRowTop(5) == 0.0'f32.some
    fixture.refreshTestWrapping(0)
    fixture.renderFrame(restoreAnchor = true)
    check fixture.renderedTextRowTop(5) == 0.0'f32.some

  test "transient anchor image removal after deletion cannot permanently rebase the viewport":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let anchorImage = new(float32)
    anchorImage[] = 120
    fixture.addHeightOverlay(anchorImage, row = 3,
      location = overlay_map.OverlayRenderLocation.Inline)
    let deletedImage = new(float32)
    deletedImage[] = 120
    fixture.addHeightOverlay(deletedImage, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    discard list.scrollToItemAtOffset(5, 30)
    fixture.renderFrame(restoreAnchor = true)
    let before = list.getViewportPosition()
    require before == UiListViewportPosition(itemIndex: 3, pixelOffset: -130)
    deletedImage[] = 0
    let deleted = point(5, 0)...point(6, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, deleted.a...deleted.a)
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    fixture.renderFrame(restoreAnchor = true)
    check list.getViewportPosition() == before
    for height in [0.0'f32, 120.0'f32]:
      anchorImage[] = height
      fixture.renderFrame(restoreAnchor = true)
      check list.getViewportPosition() == before
      check fixture.editor.textEditorComponent.scrollAnchor.point == point(3, 0)
      check fixture.renderedTextRowTop(3) == (-130.0'f32).some

  test "replacing the first character of the viewport anchor retains its local inset":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    discard list.scrollToItemAtOffset(5, -10)
    fixture.renderFrame(restoreAnchor = true)
    let before = list.getViewportPosition()
    let edited = point(5, 0)...point(5, 1)
    discard fixture.editor.document.textComponent.buffer.edit([(edited, "x")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(edited, edited)
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    fixture.renderFrame(restoreAnchor = true)
    check list.getViewportPosition() == before

  test "editor and diff content use the monospace family":
    var fixture = newHorizontalTextFixture("current")
    fixture.enableDiff("previous")
    fixture.builder.themeTextStyle(UiStyleIndexDefaultText)[].fontId = UiFontId(1)
    fixture.builder.themeTextStyle(UiStyleIndexDefaultMono)[].fontId = UiFontId(2)
    fixture.builder.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize = 19
    fixture.renderFrame()
    var current, previous: bool
    for text in fixture.builder.frame.texts:
      if text.text == "current".uiString or text.text == "previous".uiString:
        check text.fontId == UiFontId(2)
        check text.fontSize == 19
        if text.text == "current".uiString: current = true
        else: previous = true
    check current
    check previous

  test "changing the monospace font invalidates cached line widths":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.builder.measureText = measureFontSwitchText
    fixture.builder.themeTextStyle(UiStyleIndexDefaultMono)[].fontId = UiFontId(1)
    fixture.renderFrame()
    check fixture.storage.listStorage.maxItemWidth == 1000
    fixture.builder.themeTextStyle(UiStyleIndexDefaultMono)[].fontId = UiFontId(2)
    fixture.renderFrame()
    check fixture.storage.listStorage.maxItemWidth == 500

  test "prepared rows are cached across frames and dropped when the content changes":
    var fixture = newHorizontalTextFixture("abc\ndef\nghi")
    fixture.renderFrame()
    let first = fixture.storage.lineCache.getOrDefault(0)
    check first != nil
    check fixture.storage.lineCache.len <= maxCachedLines
    fixture.renderFrame()
    check fixture.storage.lineCache.getOrDefault(0) == first
    fixture.storage.rainbowParens = true
    fixture.renderFrame()
    check fixture.storage.lineCache.getOrDefault(0) != first

  test "diff lists synchronize both axes from wheel input in either pane":
    var fixture = newHorizontalTextFixture(("x".repeat(100) & "\n").repeat(100))
    fixture.enableDiff("old\n".repeat(100))
    fixture.renderFrame()
    check fixture.storage.listStorage.viewportWidth == 90
    let highlights = fixture.builder.frame.nodes[fixture.highlightNodeIndex]
    check highlights.pos.x == 0
    check highlights.size.x == 90
    check highlights.size.y == 90
    for x in [25.0'f32, 125.0'f32]:
      fixture.renderFrame(input = UiInputSnapshot(mouse: nuiMath.vec2(x, 10)))
      let beforeX = fixture.storage.listStorage.scrollOffsetX
      fixture.renderFrame(input = UiInputSnapshot(mouse: nuiMath.vec2(x, 10),
        wheel: nuiMath.vec2(-1, 0)))
      check fixture.storage.listStorage.scrollOffsetX > beforeX
      fixture.checkDiffLists()
      let beforeY = fixture.storage.listStorage.scrollOffsetY
      fixture.renderFrame(input = UiInputSnapshot(mouse: nuiMath.vec2(x, 10),
        wheel: nuiMath.vec2(0, -1)))
      check fixture.storage.listStorage.scrollOffsetY > beforeY
      fixture.checkDiffLists()
      for frame in 0..<30:
        fixture.renderFrame()
        fixture.checkDiffLists()

  test "diff rows share dynamic overlay heights and shrink without losing alignment":
    for wrap in [false, true]:
      var fixture = newHorizontalTextFixture("abc\n".repeat(100))
      fixture.enableDiff(("x".repeat(100) & "\n").repeat(100))
      fixture.editor.config.setTextWrapLines(wrap)
      let overlayHeight = new(float32)
      fixture.addHeightOverlay(overlayHeight, row = 1)
      for height in [40.0'f32, 0.0'f32, 20.0'f32, 0.0'f32]:
        overlayHeight[] = height
        fixture.renderFrame()
        fixture.checkDiffLists()
        check fixture.storage.listStorage.itemHeight(1) == 20 + height
      fixture.storage.listStorage.scrollByY(160)
      fixture.storage.listStorage.scrollByX(200)
      fixture.renderFrame()
      fixture.checkDiffLists()

  test "scrollbar dragging in either diff pane updates both offsets":
    var fixture = newHorizontalTextFixture(("x".repeat(100) & "\n").repeat(100))
    fixture.enableDiff("old\n".repeat(100))
    fixture.renderFrame()
    for useOld in [false, true]:
      for horizontal in [false, true]:
        let list = if useOld: fixture.diffStorage.listStorage else: fixture.storage.listStorage
        let track = if horizontal: list.horizontalScrollbarTrackIndex else: list.scrollbarTrackIndex
        let thumb = if horizontal: list.horizontalScrollbarThumbIndex else: list.scrollbarThumbIndex
        let thumbNode = fixture.builder.frame.nodes[thumb]
        let trackPos = fixture.builder.absoluteNodePos(track)
        let mouse = trackPos + thumbNode.pos + nuiMath.vec2(2, 2)
        fixture.renderFrame(input = UiInputSnapshot(mouse: mouse))
        fixture.renderFrame(input = UiInputSnapshot(mouse: mouse,
          mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
        let before = if horizontal: list.scrollOffsetX else: list.scrollOffsetY
        let delta = if horizontal: nuiMath.vec2(10, 0) else: nuiMath.vec2(0, 10)
        fixture.renderFrame(input = UiInputSnapshot(mouse: mouse + delta,
          mouseDelta: delta, mouseDown: {MouseLeft}))
        let after = if horizontal: list.scrollOffsetX else: list.scrollOffsetY
        check after > before
        fixture.checkDiffLists()
        fixture.renderFrame(input = UiInputSnapshot(mouse: mouse + delta,
          mouseReleased: {MouseLeft}))
        fixture.checkDiffLists()

  test "diff width is shared and resets when the old document changes":
    var fixture = newHorizontalTextFixture("abc\nabc")
    fixture.enableDiff("x".repeat(100) & "\nold")
    fixture.renderFrame()
    check fixture.storage.listStorage.maxItemWidth == 1000
    fixture.storage.listStorage.scrollByX(2000)
    fixture.renderFrame()
    fixture.checkDiffLists()
    check fixture.storage.listStorage.scrollOffsetX == 910
    fixture.enableDiff("old\nold")
    fixture.renderFrame()
    fixture.checkDiffLists()
    check fixture.storage.listStorage.maxItemWidth == 30
    check fixture.storage.listStorage.scrollOffsetX == 0
    check fixture.storage.listStorage.viewportHeight == 100

  test "fit-height diff panes have separate lists with matching content heights":
    var fixture = newHorizontalTextFixture("abc\nabc")
    fixture.enableDiff("old\nold")
    fixture.renderFrame(fitContentY = true)
    fixture.checkDiffLists()
    check fixture.storage.listStorage.viewportHeight == 40
    check fixture.storage.listStorage.visibleItemRange() == (first: 0, last: 1)

  test "transient inlay removal fills the viewport on the edit frame":
    for wrap in [false, true]:
      var fixture = newHorizontalTextFixture("abc\n".repeat(100))
      fixture.editor.config.setTextWrapLines(wrap)
      let tec = fixture.editor.textEditorComponent
      tec.selection = point(8, 1)
      let overlayHeight = new(float32)
      overlayHeight[] = 20
      for row in 0..<20:
        if row mod 2 == 1:
          fixture.addHeightOverlay(overlayHeight, row)
      fixture.renderFrame(heightHint = 19, restoreAnchor = true)
      let list = fixture.storage.listStorage
      for settle in 0..<2:
        discard list.scrollToItemAtOffset(8, 39)
        fixture.renderFrame(heightHint = 19, restoreAnchor = true)
      for edit in 0..<6:
        overlayHeight[] = 0
        let p = point(8, edit + 1)
        discard fixture.editor.document.textComponent.buffer.edit([(p...p, "x")])
        fixture.editor.document.revision.inc
        fixture.editor.displayMap.setBuffer(fixture.editor.document.buffer.snapshot.clone())
        tec.selection = point(8, edit + 2)
        tec.requestNuiScrollTo(point(8, edit + 2))
        for height in [0.0'f32, 20.0'f32]:
          overlayHeight[] = height
          fixture.renderFrame(heightHint = 19, restoreAnchor = true, consumeVerticalRequest = true)
          var renderedBottom = 0.0'f32
          let viewport = fixture.builder.firstChildIndex(fixture.storage.textListNodeIndex)
          for rowIdx in fixture.builder.children(viewport):
            let node = fixture.builder.frame.nodes[rowIdx]
            renderedBottom = max(renderedBottom, node.pos.y + node.size.y)
          check renderedBottom >= list.viewportHeight

  test "delayed overlay height changes preserve the cursor without a map version change":
    for wrap in [false, true]:
      var fixture = newHorizontalTextFixture("abc\n".repeat(100))
      fixture.editor.config.setTextWrapLines(wrap)
      let tec = fixture.editor.textEditorComponent
      tec.selection = point(8, 1)
      let overlayHeight = new(float32)
      overlayHeight[] = 1
      fixture.addHeightOverlay(overlayHeight)
      fixture.renderFrame(restoreAnchor = true)
      let list = fixture.storage.listStorage
      discard list.scrollToItemAtOffset(8, 40)
      fixture.renderFrame(restoreAnchor = true)
      discard list.scrollToItemAtOffset(8, 40)
      fixture.renderFrame(restoreAnchor = true)
      let version = fixture.editor.displayMap.version
      let initialPixelOffset = tec.scrollAnchor.pixelOffset
      for edit in 0..<6:
        overlayHeight[] = 0
        tec.requestNuiScrollTo(point(8, 1))
        fixture.renderFrame(restoreAnchor = true, consumeVerticalRequest = true)
        check fixture.editor.displayMap.version == version
        check tec.scrollAnchor.pixelOffset == initialPixelOffset
        overlayHeight[] = 1
        fixture.renderFrame(restoreAnchor = true, consumeVerticalRequest = true)
        check tec.scrollAnchor.pixelOffset == initialPixelOffset

  test "editing below a partially visible tall overlay preserves the viewport":
    var fixture = newHorizontalTextFixture("abc\n".repeat(100))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    let overlayHeight = new(float32)
    overlayHeight[] = 100
    fixture.addHeightOverlay(overlayHeight, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    list.scrollToEstimatedOffset(100)
    fixture.renderFrame(restoreAnchor = true)
    for settle in 0..<3:
      discard list.scrollToItemAtOffset(8, 60)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    let initialFirst = list.visibleItemRange().first
    require initialFirst == 5
    let p = point(8, 1)
    discard fixture.editor.document.textComponent.buffer.edit([(p...p, "x")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(p...p, p...point(8, 2))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(8, 2)
    fixture.renderFrame(restoreAnchor = true)
    check list.scrollOffsetY == initialOffset
    check list.visibleItemRange().first == initialFirst

  test "deleting an image row retains measured heights of other image rows":
    var fixture = newHorizontalTextFixture("abc\n".repeat(100))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    let retainedHeight = new(float32)
    retainedHeight[] = 100
    fixture.addHeightOverlay(retainedHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    let deletedHeight = new(float32)
    deletedHeight[] = 100
    fixture.addHeightOverlay(deletedHeight, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    discard list.scrollToItemAtOffset(5, 0)
    fixture.renderFrame(restoreAnchor = true)
    for settle in 0..<3:
      discard list.scrollToItemAtOffset(8, 60)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    let deletedRowHeight = list.itemHeight(5)
    check deletedRowHeight == 120
    check list.itemHeight(1) == 120
    deletedHeight[] = 0
    let deletedRange = point(5, 0)...point(6, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deletedRange, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deletedRange, point(5, 0)...point(5, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(7, 1)
    fixture.renderFrame(restoreAnchor = true)
    # The first visible image itself was deleted: start at its successor.
    check list.getViewportPosition() == UiListViewportPosition(itemIndex: 5, pixelOffset: 0)
    check list.scrollOffsetY == initialOffset - deletedRowHeight + 20
    check list.itemHeight(1) == 120

  test "delayed wrap refresh after deleting the cursor image preserves offscreen heights":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(5, 0)
    let retainedHeight = new(float32)
    retainedHeight[] = 100
    fixture.addHeightOverlay(retainedHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    let deletedHeight = new(float32)
    deletedHeight[] = 100
    fixture.addHeightOverlay(deletedHeight, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(5, 40)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    deletedHeight[] = 0
    let deleted = point(5, 0)...point(6, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, point(5, 0)...point(5, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(5, 0)
    tec.requestNuiScrollTo(point(5, 0))
    fixture.renderFrame(restoreAnchor = true, consumeVerticalRequest = true)
    check list.scrollOffsetY == initialOffset
    let version = fixture.editor.displayMap.version
    fixture.editor.displayMap.update(0, force = true)
    require fixture.editor.displayMap.version != version
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(1) == 120
    check list.scrollOffsetY == initialOffset
    check list.itemViewportTop(5) == 40

  test "deleting the cursor newline preserves the viewport rather than following its collapse":
    var fixture = newHorizontalTextFixture("abc\n".repeat(4) & "\nabc\n" & "abc\n".repeat(24))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(5, 0)
    let retainedHeight = new(float32)
    retainedHeight[] = 100
    fixture.addHeightOverlay(retainedHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    let deletedHeight = new(float32)
    deletedHeight[] = 100
    fixture.addHeightOverlay(deletedHeight, row = 5,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(5, 30)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    deletedHeight[] = 0
    let deleted = point(4, 0)...point(5, 3)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, point(4, 0)...point(4, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(4, 0)
    tec.requestNuiScrollTo(point(4, 0), centerOffscreen = true)
    fixture.renderFrame(restoreAnchor = true, consumeVerticalRequest = true)
    check tec.scrollAnchor.point == point(3, 0)
    check tec.scrollAnchor.pixelOffset == -10
    check list.scrollOffsetY == initialOffset
    check list.itemViewportTop(4) == 10

  test "deleting a centered image measures exposed tail images before clamping the anchor":
    var fixture = newHorizontalTextFixture("abc\n".repeat(9) & "abc")
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(7, 0)
    let imageHeight = new(float32)
    imageHeight[] = 100
    for row in [1, 9]:
      fixture.addHeightOverlay(imageHeight, row = row,
        location = overlay_map.OverlayRenderLocation.Inline)
    let deletedHeight = new(float32)
    deletedHeight[] = 100
    fixture.addHeightOverlay(deletedHeight, row = 7,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(7, 30)
      fixture.renderFrame(restoreAnchor = true)
    require list.itemHeight(9) == 20
    let initialOffset = list.scrollOffsetY
    deletedHeight[] = 0
    let deleted = point(7, 0)...point(8, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, point(7, 0)...point(7, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(7, 0)
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(8) == 120
    check list.scrollOffsetY == initialOffset
    check list.itemViewportTop(7) == 30

  test "inserted lines shift offscreen image measurements without changing their heights":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    let overlayHeight = new(float32)
    overlayHeight[] = 100
    fixture.addHeightOverlay(overlayHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(8, 60)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    let start = point(0, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(start...start, "new\nnew\n")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(start...start, start...point(2, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(10, 1)
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(3) == 120
    check list.itemHeight(1) == 20
    check list.scrollOffsetY == initialOffset + 40
    check list.itemViewportTop(10) == 60

  test "editing the start of an offscreen image row retains its height estimate":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    let overlayHeight = new(float32)
    overlayHeight[] = 100
    fixture.addHeightOverlay(overlayHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(8, 60)
      fixture.renderFrame(restoreAnchor = true)
    let initialOffset = list.scrollOffsetY
    let edited = point(1, 0)...point(1, 1)
    discard fixture.editor.document.textComponent.buffer.edit([(edited, "x")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(edited, edited)
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(1) == 120
    check list.itemHeight(2) == 20
    check list.scrollOffsetY == initialOffset

  test "deletion remaps cached tail rows before the list trims its cache":
    var fixture = newHorizontalTextFixture("abc\n".repeat(19) & "abc")
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(15, 1)
    let overlayHeight = new(float32)
    overlayHeight[] = 80
    fixture.addHeightOverlay(overlayHeight, row = 19,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    discard list.scrollToItemAtOffset(19, 0)
    fixture.renderFrame(restoreAnchor = true)
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(15, 60)
      fixture.renderFrame(restoreAnchor = true)
    require list.itemHeight(19) == 100
    let initialOffset = list.scrollOffsetY
    let deleted = point(0, 0)...point(2, 0)
    discard fixture.editor.document.textComponent.buffer.edit([(deleted, "")])
    fixture.editor.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, point(0, 0)...point(0, 0))
    fixture.editor.displayMap.edit(fixture.editor.document.buffer.snapshot.clone(), patch)
    tec.selection = point(13, 1)
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(17) == 100
    check list.scrollOffsetY == initialOffset - 40
    check list.itemViewportTop(13) == 60

  test "changing tab geometry invalidates offscreen image height estimates":
    var fixture = newHorizontalTextFixture("abc\n".repeat(30))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    let overlayHeight = new(float32)
    overlayHeight[] = 100
    fixture.addHeightOverlay(overlayHeight, row = 1,
      location = overlay_map.OverlayRenderLocation.Inline)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(8, 60)
      fixture.renderFrame(restoreAnchor = true)
    require list.itemHeight(1) == 120
    fixture.editor.displayMap.setTabWidth(fixture.editor.displayMap.tabMap.snapshot.tabWidth + 1)
    fixture.renderFrame(restoreAnchor = true)
    check list.itemHeight(1) == 20
    check list.itemViewportTop(8) == 60

  test "measurement anchoring does not undo manual vertical scrolling":
    var fixture = newHorizontalTextFixture("abc\n".repeat(100))
    let tec = fixture.editor.textEditorComponent
    tec.selection = point(8, 1)
    fixture.renderFrame(restoreAnchor = true)
    let list = fixture.storage.listStorage
    for settle in 0..<2:
      discard list.scrollToItemAtOffset(8, 40)
      fixture.renderFrame(restoreAnchor = true)
    let initialPixelOffset = tec.scrollAnchor.pixelOffset
    list.scrollByY(10)
    fixture.renderFrame(restoreAnchor = true)
    check tec.scrollAnchor.pixelOffset == initialPixelOffset - 10
    fixture.renderFrame(restoreAnchor = true)
    check tec.scrollAnchor.pixelOffset == initialPixelOffset - 10

  test "typing near the cursor margin uses measured height for vertical visibility":
    for wrap in [false, true]:
      var fixture = newHorizontalTextFixture("abc\n".repeat(100))
      fixture.editor.config.setTextWrapLines(wrap)
      let tec = fixture.editor.textEditorComponent
      tec.selection = point(8, 1)
      fixture.renderFrame(heightHint = 21, restoreAnchor = true)
      let list = fixture.storage.listStorage
      discard list.scrollToItemAtOffset(8, 72)
      fixture.renderFrame(heightHint = 21, restoreAnchor = true)
      discard list.scrollToItemAtOffset(8, 72)
      fixture.renderFrame(heightHint = 21, restoreAnchor = true)
      let initialPixelOffset = tec.scrollAnchor.pixelOffset
      check list.itemViewportTop(8) == 72
      for column in 1..6:
        let p = point(8, column)
        discard fixture.editor.document.textComponent.buffer.edit([(p...p, "x")])
        fixture.editor.document.revision.inc
        fixture.editor.displayMap.setBuffer(fixture.editor.document.buffer.snapshot.clone())
        tec.selection = point(8, column + 1)
        tec.requestNuiScrollTo(point(8, column + 1))
        fixture.renderFrame(heightHint = 21, restoreAnchor = true, consumeVerticalRequest = true)
        check tec.scrollAnchor.pixelOffset == initialPixelOffset

  test "typing preserves the cursor row position when measured heights differ from hints":
    for wrap in [false, true]:
      for hint in [18.0'f32, 24.0'f32]:
        var fixture = newHorizontalTextFixture("abc\n".repeat(100))
        fixture.editor.config.setTextWrapLines(wrap)
        fixture.editor.textEditorComponent.selection = point(8, 1)
        fixture.renderFrame(heightHint = hint, restoreAnchor = true)
        let list = fixture.storage.listStorage
        list.scrollToEstimatedOffset(120)
        fixture.renderFrame(heightHint = hint, restoreAnchor = true)
        let tec = fixture.editor.textEditorComponent
        let initialPixelOffset = tec.scrollAnchor.pixelOffset
        for column in 1..6:
          let p = point(8, column)
          discard fixture.editor.document.textComponent.buffer.edit([(p...p, "x")])
          fixture.editor.document.revision.inc
          fixture.editor.displayMap.setBuffer(fixture.editor.document.buffer.snapshot.clone())
          tec.selection = point(8, column + 1)
          tec.requestNuiScrollTo(point(8, column + 1))
          fixture.renderFrame(heightHint = hint, restoreAnchor = true)
          check tec.scrollAnchor.pixelOffset == initialPixelOffset
          let viewportIndex = fixture.builder.firstChildIndex(fixture.storage.textListNodeIndex)
          let viewportY = fixture.builder.absoluteNodePos(viewportIndex).y
          for entry in fixture.storage.chunkIndex:
            check entry.posY == fixture.builder.absoluteNodePos(entry.nodeIndex).y - viewportY

  test "cursor requests scroll right and left in the same frame":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.renderFrame()
    let tec = fixture.editor.textEditorComponent
    let list = fixture.storage.listStorage
    tec.requestNuiScrollTo(point(0, 80))
    fixture.renderFrame()
    check list.scrollOffsetX == 612
    check tec.nuiPendingScrollToX.isNone
    let anchor = fixture.builder.nuiPopupAnchor(fixture.storage, point(0, 80))
    check anchor.found
    check anchor.cx == 188
    let viewportIndex = fixture.builder.firstChildIndex(fixture.storage.textListNodeIndex)
    for rowIndex in fixture.builder.children(viewportIndex):
      check fixture.builder.frame.nodes[rowIndex].pos.x == -612
    let thumb = fixture.builder.frame.nodes[list.horizontalScrollbarThumbIndex]
    check thumb.pos.x > 0
    tec.requestNuiScrollTo(point(0, 2))
    fixture.renderFrame()
    check list.scrollOffsetX == 20
    tec.requestNuiScrollTo(point(0, 0))
    fixture.renderFrame()
    check list.scrollOffsetX == 0

  test "vertical cursor reveal uses a horizontal scrollbar appearing in the same frame":
    var fixture = newHorizontalTextFixture("abc\n".repeat(9) & "x".repeat(100) & "\nabc")
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    require list.viewportHeight == 100
    discard list.scrollToItemAtOffset(5, -10)
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(9, 0))
    fixture.renderFrame(consumeVerticalRequest = true)
    check list.viewportHeight == 90
    check fixture.renderedTextRowTop(9) == 62.5'f32.some

  test "visible cursors and manual scrolling do not cause extra movement":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.renderFrame()
    let tec = fixture.editor.textEditorComponent
    let list = fixture.storage.listStorage
    list.scrollByX(400)
    fixture.renderFrame()
    tec.requestNuiScrollTo(point(0, 45))
    fixture.renderFrame()
    check list.scrollOffsetX == 400
    list.scrollByX(100)
    fixture.renderFrame()
    check list.scrollOffsetX == 500
    fixture.renderFrame()
    check list.scrollOffsetX == 500

  test "line-end cursors reserve their width without resetting measured text":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.editor.platform.supportsThinCursor = false
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(0, 100))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    check list.maxItemWidth == 1010
    check list.scrollOffsetX == 820
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(0, 1))
    fixture.renderFrame()
    check list.maxItemWidth == 1010
    check list.scrollOffsetX == 10

  test "cursor following measures UTF-8 glyphs rather than byte columns":
    var fixture = newHorizontalTextFixture("\xC3\xA9".repeat(50))
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(0, 80))
    fixture.renderFrame()
    check fixture.storage.listStorage.maxItemWidth == 500
    check fixture.storage.listStorage.scrollOffsetX == 212
    let anchor = fixture.builder.nuiPopupAnchor(fixture.storage, point(0, 80))
    check anchor.found
    check anchor.cx == 188

  test "diff cursor requests scroll the current pane by its own viewport":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.enableDiff("x".repeat(100))
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(0, 60))
    fixture.renderFrame()
    check fixture.storage.listStorage.scrollOffsetX == 512
    let anchor = fixture.builder.nuiPopupAnchor(fixture.storage, point(0, 60), 0.0'f32)
    check anchor.found
    check anchor.cx == 88

  test "first fit frame resolves cursor requests using the full viewport":
    var fixture = newHorizontalTextFixture("x".repeat(20))
    let tec = fixture.editor.textEditorComponent
    tec.requestNuiScrollTo(point(0, 20))
    fixture.renderFrame(fitContentY = true)
    let list = fixture.storage.listStorage
    check list.viewportWidth == 200
    check list.viewportHeight == 20
    check list.maxItemWidth == 202
    check list.scrollOffsetX == 2
    check tec.nuiPendingScrollToX.isNone

  test "wrapped and disabled scrolling discard cursor follow requests":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    let tec = fixture.editor.textEditorComponent
    list.scrollByX(300)
    fixture.editor.disableScrolling = true
    tec.requestNuiScrollTo(point(0, 80))
    fixture.renderFrame()
    check list.scrollOffsetX == 300
    check tec.nuiPendingScrollToX.isNone
    fixture.editor.disableScrolling = false
    fixture.editor.config.setTextWrapLines(true)
    tec.requestNuiScrollTo(point(0, 80))
    fixture.renderFrame()
    check list.scrollOffsetX == 0
    check tec.nuiPendingScrollToX.isNone
    fixture.editor.config.setTextWrapLines(false)
    fixture.renderFrame()
    check list.scrollOffsetX == 0

  test "offscreen cursor requests wait until their row is rendered":
    var fixture = newHorizontalTextFixture("abc\n".repeat(10) & "x".repeat(100))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    let tec = fixture.editor.textEditorComponent
    tec.requestNuiScrollTo(point(10, 80))
    fixture.renderFrame()
    check tec.nuiPendingScrollToX.isSome
    check list.scrollOffsetX == 0
    discard list.scrollToItem(10, list.viewportHeight, 0, false, false)
    fixture.renderFrame()
    check tec.nuiPendingScrollToX.isNone
    check list.scrollOffsetX == 612

  test "absolute-row scroll requests also follow the target column":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.editor.textEditorComponent.requestNuiScrollToY(point(0, 80), 0)
    fixture.renderFrame()
    check fixture.storage.listStorage.scrollOffsetX == 612

  test "terminal cursor following keeps the caret inside a cell-aligned viewport":
    var fixture = newHorizontalTextFixture("x".repeat(300))
    fixture.builder.backendType = UiBackendType.Terminal
    fixture.editor.textEditorComponent.requestNuiScrollTo(point(0, 300))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    let anchor = fixture.builder.nuiPopupAnchor(fixture.storage, point(0, 300))
    check anchor.found
    check list.scrollOffsetX > 0
    check list.scrollOffsetX == floor(list.scrollOffsetX)
    check anchor.cx >= 0
    check anchor.cx + 1 <= list.viewportWidth

  test "suppressed cursor requests leave horizontal position untouched":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.renderFrame()
    let tec = fixture.editor.textEditorComponent
    tec.suppressScrollRequests.inc
    tec.requestNuiScrollTo(point(0, 80))
    tec.suppressScrollRequests.dec
    fixture.renderFrame()
    check tec.nuiPendingScrollToX.isNone
    check fixture.storage.listStorage.scrollOffsetX == 0

  test "width survives vertical scrolling and resets on text revision":
    var fixture = newHorizontalTextFixture("x".repeat(100) & "\n" & "abc\n".repeat(100))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    check list.maxItemWidth == 1000
    list.scrollToEstimatedOffset(200)
    list.scrollByX(100)
    fixture.renderFrame()
    check list.maxItemWidth == 1000
    check list.scrollOffsetX == 100
    check fixture.storage.chunkIndex[0].point.row.int > 0
    fixture.editor.document.textComponent.buffer = initBuffer(content = "abc\n".repeat(101))
    fixture.editor.document.revision.inc
    fixture.editor.displayMap.setBuffer(fixture.editor.document.buffer.snapshot.clone())
    fixture.renderFrame()
    check list.maxItemWidth == 30
    check list.scrollOffsetX == 0

  test "wrapped editor never scrolls horizontally":
    var fixture = newHorizontalTextFixture("x".repeat(100))
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    list.scrollByX(100)
    fixture.editor.config.setTextWrapLines(true)
    fixture.renderFrame()
    check list.scrollOffsetX == 0
    check list.horizontalScrollbarTrackIndex == -1
    check list.viewportHeight == 100

  test "overlay rows follow final vertical bounds when horizontal bar disappears":
    var fixture = newHorizontalTextFixture("x".repeat(100) & "\n" & "abc\n".repeat(8) & "abc")
    fixture.renderFrame()
    let list = fixture.storage.listStorage
    list.scrollToEstimatedOffset(110)
    fixture.renderFrame()
    fixture.editor.document.textComponent.buffer = initBuffer(content = "abc\n".repeat(9) & "abc")
    fixture.editor.document.revision.inc
    fixture.editor.displayMap.setBuffer(fixture.editor.document.buffer.snapshot.clone())
    fixture.renderFrame()
    check list.viewportHeight == 100
    check list.scrollOffsetY == 100
    let viewportIndex = fixture.builder.firstChildIndex(fixture.storage.textListNodeIndex)
    let viewportY = fixture.builder.absoluteNodePos(viewportIndex).y
    for entry in fixture.storage.chunkIndex:
      check entry.posY == fixture.builder.absoluteNodePos(entry.nodeIndex).y - viewportY

  test "entire long lines render beyond the old chunk cutoff":
    var fixture = newHorizontalTextFixture("x ".repeat(600))
    fixture.renderFrame()
    check fixture.storage.chunkIndex.len > 500
    check fixture.storage.listStorage.maxItemWidth == 12000
    check fixture.storage.chunkIndex[^1].endPoint.column.int == 1200
    fixture.storage.listStorage.scrollByX(11000)
    fixture.renderFrame()
    check fixture.storage.listStorage.scrollOffsetX == 11000
    check fixture.storage.chunkIndex[^1].endPoint.column.int == 1200
