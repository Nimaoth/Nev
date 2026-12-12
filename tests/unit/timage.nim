discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

import std/[unittest, options, tables, json, strutils]
import image
import document_editor, document, service, vfs_service, platform, vfs
import input_handler/input_handler
import misc/[id, jsonex, custom_async]
import event_service, command_service
import nuigi
import nuigi/core/vecmath as nuiMath
import nuigi/widgets/dynamic_virtuallist

gServices = Services()
gServices.addBuiltinServices()
gServices.getServiceChecked(PlatformService).setPlatform(Platform())
init_module_command_service()
init_module_vfs_service()
init_module_event_service()
gServices.waitForServices()
init_module_image()

type FakeTextDocument = ref object of Document

let editors = gServices.getServiceChecked(DocumentEditorService)
let testVfs = gServices.getServiceChecked(VFSService).vfs
let testPlatform = gServices.getServiceChecked(PlatformService).platform

testVfs.mount("ed://", newVFSInMemory())
waitFor testVfs.write("ed://test.png", "fake image bytes")

# Mimics TextDocumentFactory: accepts any file, default priority 0.
editors.addDocumentFactory(DocumentFactory(
  kind: "text",
  canOpenFileImpl: proc(self: DocumentFactory, path: string): bool {.gcsafe, raises: [].} = true,
  createDocumentImpl: proc(self: DocumentFactory, services: Services, path: string, load: bool,
      options: JsonNodeEx = nil, id = Id.none): Document {.gcsafe, raises: [].} =
    let doc = FakeTextDocument(filename: path)
    doc.deinitImpl = proc(self: Document) {.gcsafe, raises: [].} = discard
    services.getServiceChecked(DocumentEditorService).registerDocument(doc)
    doc,
))

proc measureText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.len.float32 * 8, 20)

proc hasTextContaining(builder: UiBuilder, text: string): bool =
  for i in 0 ..< builder.frame.nodes.len:
    if ($builder.nodeText(i).text).contains(text):
      return true
  false

proc renderEditor(editor: DocumentEditor, builder: var UiBuilder) =
  discard builder.beginUiFrame(800, 600, UiInputSnapshot())
  editor.renderNui(builder)
  builder.endUiFrame(buildMeshRenderCommands = true)

proc waitForLoad(doc: ImageDocument) =
  var tries = 0
  while (doc.requiresLoad or doc.isLoadingAsync) and tries < 1000:
    waitFor sleepAsync(1.milliseconds)
    inc tries
  check not doc.requiresLoad
  check not doc.isLoadingAsync

suite "Image document/editor factories":
  test "image factory is preferred over the catch-all text factory for image files":
    for path in ["test.png", "photo.JPG", "dir/icon.svg", "a/b/c.webp"]:
      let doc = editors.openDocument(path).get()
      check doc of ImageDocument
      let editor = editors.createEditorForDocument(doc).get()
      check editor of ImageDocumentEditor
      check editor.currentDocument == doc
      editors.closeEditor(editor)

  test "text factory still handles non-image files":
    let doc = editors.openDocument("test.nim").get()
    check doc of FakeTextDocument
    check not (doc of ImageDocument)

  test "explicit text kind bypasses the image factory":
    let doc = editors.createDocument("text", "test.png", load = false)
    check doc of FakeTextDocument

  test "explicit image kind creates an image document":
    let doc = editors.createDocument("image", "test.png", load = false)
    check doc of ImageDocument

suite "Document factory queries":
  test "image files are matched by a non-text factory (highest priority first)":
    let factories = editors.getDocumentFactoriesForFile("photo.png")
    check factories.len == 2
    check factories[0].kind == "image"
    check factories[1].kind == "text"
    # The previewer treats a file as non-text if any non-text factory can open it.
    var anyNonText = false
    for factory in factories:
      if factory.kind != "text":
        anyNonText = true
    check anyNonText

  test "text files are only matched by the text factory":
    let factories = editors.getDocumentFactoriesForFile("code.nim")
    check factories.len == 1
    check factories[0].kind == "text"
    var anyNonText = false
    for factory in factories:
      if factory.kind != "text":
        anyNonText = true
    check not anyNonText

suite "Image loading and rendering":
  test "image is loaded asynchronously and rendered as CmdImage":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(42), width: 100, height: 50)
    let doc = editors.openDocument("ed://test.png").get().ImageDocument
    let editor = editors.createEditorForDocument(doc).get()
    waitForLoad(doc)
    check doc.image.uint64 == 42
    check doc.imageWidth == 100
    check doc.imageHeight == 50
    check doc.loadError.len == 0

    var builder = newBuilder(measureText)
    # First frame learns the body size, second frame renders the image.
    editor.renderEditor(builder)
    editor.renderEditor(builder)
    var found = false
    for cmd in builder.frameOutput.commands:
      if cmd.kind == CmdImage and cmd.imageId.uint64 == 42:
        found = true
        # 100x50 image fit into the body preserves the 2:1 aspect ratio.
        check abs(cmd.size.x - cmd.size.y * 2) < 0.01'f32
        check cmd.samplerMode == TextureSamplerMode.Nearest
    check found
    check builder.hasTextContaining("test.png")
    check builder.hasTextContaining("100x50")
    editors.closeEditor(editor)
    testPlatform.loadImageImpl = nil

  test "decode failure shows an error":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage()
    let doc = editors.openDocument("ed://test.png").get().ImageDocument
    let editor = editors.createEditorForDocument(doc).get()
    waitForLoad(doc)
    check doc.image.uint64 == 0
    check doc.loadError.len > 0
    var builder = newBuilder(measureText)
    editor.renderEditor(builder)
    check builder.hasTextContaining("Failed to load image")
    editors.closeEditor(editor)
    testPlatform.loadImageImpl = nil

  test "missing file shows an error":
    let doc = editors.openDocument("ed://missing.png").get().ImageDocument
    let editor = editors.createEditorForDocument(doc).get()
    waitForLoad(doc)
    check doc.image.uint64 == 0
    check doc.loadError.len > 0
    editors.closeEditor(editor)

  test "platform without image support shows a placeholder":
    let doc = editors.createDocument("image", "ed://test.png", load = false).ImageDocument
    let editor = editors.createEditorForDocument(doc).get()
    var builder = newBuilder(measureText)
    editor.renderEditor(builder)
    check builder.hasTextContaining("not supported on this platform")
    editors.closeEditor(editor)

proc renderInput(editor: DocumentEditor, builder: var UiBuilder, input: UiInputSnapshot,
    overlay: bool = false): UiDynamicVirtualListStorage {.discardable.} =
  discard builder.beginUiFrame(800, 600, input)
  editor.renderNui(builder)
  if overlay:
    builder.node("scrollable-overlay"):
      discard builder.position(250, 200).size(300, 200).padding(0)
      result = builder.dynamicVirtualList(100, 20,
        proc(b: var UiBuilder, index: int, userData: int) {.gcsafe, raises: [].} =
          discard b.fillX().height(20).text($index))
  builder.endUiFrame(buildMeshRenderCommands = true)

suite "Image zoom/pan controls":
  test "wheel scrolls an overlaid list without zooming the image":
    let doc = editors.createDocument("image", "ed://test.png", load = false).ImageDocument
    doc.image = UiImageId(42)
    doc.imageWidth = 1280
    doc.imageHeight = 720
    let ed = editors.createEditorForDocument(doc).get().ImageDocumentEditor
    var builder = newBuilder(measureText)
    let mouse = nuiMath.vec2(400, 300)
    discard ed.renderInput(builder, UiInputSnapshot(mouse: mouse), overlay = true)
    discard ed.renderInput(builder, UiInputSnapshot(mouse: mouse), overlay = true)
    let list = ed.renderInput(builder,
      UiInputSnapshot(mouse: mouse, wheel: nuiMath.vec2(0, -1)), overlay = true)
    discard ed.renderInput(builder, UiInputSnapshot(mouse: mouse), overlay = true)
    check list.scrollOffsetY > 0
    check ed.zoom == 1.0'f32

    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(100, 100),
      wheel: nuiMath.vec2(0, 1)), overlay = true)
    check ed.zoom > 1.0'f32
    editors.closeEditor(ed)

  test "wheel zooms, left-drag pans, reset restores fit":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(42), width: 1280, height: 720)
    let doc = editors.openDocument("ed://test.png").get().ImageDocument
    let ed = editors.createEditorForDocument(doc).get().ImageDocumentEditor
    waitForLoad(doc)
    var builder = newBuilder(measureText)
    ed.renderEditor(builder)
    ed.renderEditor(builder)
    check ed.zoom == 1.0'f32

    # Wheel up over the body zooms in.
    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(400, 300), wheel: nuiMath.vec2(0, 1)))
    check ed.zoom > 1.0'f32
    # Wheel down zooms back out.
    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(400, 300), wheel: nuiMath.vec2(0, -1)))
    check abs(ed.zoom - 1.0'f32) < 0.001'f32

    ed.resetZoom()
    # Left press then drag pans by the mouse delta.
    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(400, 300),
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(410, 305),
      mouseDelta: nuiMath.vec2(10, 5), mouseDown: {MouseLeft}))
    check ed.pan.x == 10.0'f32
    check ed.pan.y == 5.0'f32
    ed.renderInput(builder, UiInputSnapshot(mouse: nuiMath.vec2(410, 305), mouseReleased: {MouseLeft}))

    # Reset via the editor action restores fit and clears pan.
    discard ed.handleAction("reset-zoom", "", false)
    check ed.zoom == 1.0'f32
    check ed.pan.x == 0.0'f32
    check ed.pan.y == 0.0'f32

    # Zoom actions about the center keep pan at zero.
    discard ed.handleAction("zoom-in", "", false)
    check ed.zoom > 1.0'f32
    check ed.pan.x == 0.0'f32

    # 1:1 renders at original pixel resolution; fit returns to whole-image fit.
    ed.zoomActual()
    check ed.lastFitScale > 0.0'f32
    check abs(ed.zoom - 1.0'f32 / ed.lastFitScale) < 0.001'f32
    ed.renderEditor(builder)
    var actualW = 0.0'f32
    for cmd in builder.frameOutput.commands:
      if cmd.kind == CmdImage and cmd.imageId.uint64 == 42:
        actualW = cmd.size.x
    check abs(actualW - 1280.0'f32) < 0.5'f32
    ed.zoomFit()
    check ed.zoom == 1.0'f32
    check ed.pan.x == 0.0'f32
    editors.closeEditor(ed)
    testPlatform.loadImageImpl = nil

suite "Image auto reload":
  test "reloads when the file changes on disk":
    let path = "temp://timage-reload-test.png"
    waitFor testVfs.write(path, "v1")
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(if data == "v1": 11 else: 22), width: 10, height: 10)
    let doc = editors.openDocument(path).get().ImageDocument
    let ed = editors.createEditorForDocument(doc).get()
    waitForLoad(doc)
    check doc.image.uint64 == 11
    waitFor testVfs.write(path, "v2")
    var tries = 0
    while doc.image.uint64 != 22 and tries < 5000:
      waitFor sleepAsync(1.milliseconds)
      inc tries
    check doc.image.uint64 == 22
    editors.closeEditor(ed)
    testPlatform.loadImageImpl = nil
