discard """
  action: "run"
  cmd: "nim $target -d:nuiDebug --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

import std/[base64, unittest, threadpool, options]
import nimsumtree/rope
import misc/[gif, image_decoder, rope_regex, custom_async]
import image, vfs_service
import markdown_renderer
import nuigi
include ../../modules/markdown_component
import text/display_map
import misc/generational_seq

type MarkdownImageFixture = object
  markdown: MarkdownComponent
  decorations: DecorationComponent
  text: TextComponent
  document: Document
  display: DisplayMap

proc newMarkdownImageFixture(filename = "images.md"): MarkdownImageFixture =
  result.document = newDocument()
  result.document.filename = filename
  result.document.vfs = newVFSInMemory()
  result.text = newTextComponent()
  result.text.buffer = initBuffer(content = "![one](a.png)\nblank\n![two](b.png)")
  result.document.addComponent(result.text)
  result.display = DisplayMap.new()
  result.display.setBuffer(result.text.buffer.snapshot.clone())
  result.decorations = newDecorationComponent(result.display)
  let editor = DocumentEditor(currentDocument: result.document)
  editor.addComponent(result.decorations)
  editor.addComponent(newConfigComponent(ConfigStore.new("markdown-images", "", nil, newJexObject())))
  let edit = newTextEditorComponent(result.document)
  edit.displayMap = result.display
  editor.addComponent(edit)
  let display = result.display
  discard display.overlay.onUpdated.subscribe proc(args: auto) {.gcsafe, raises: [].} =
    edit.onOverlaysChanged.invoke((args.ids,))
  result.markdown = newMarkdownComponent(editor)
  editor.addComponent(result.markdown)
  for i, path in ["a.png", "b.png"]:
    let resolved = result.document.resolveImagePath(path, @[])
    let platform = gServices.getServiceChecked(PlatformService).platform
    let upload = platform.uploadImagePixelsImpl
    platform.uploadImagePixelsImpl = nil
    let image = acquireImage(result.document.vfs, resolved)
    platform.uploadImagePixelsImpl = upload
    image.loaded = true
    image.image = UiImageId(i + 1)
    image.width = 10
    image.height = 10
    result.markdown.images[resolved] = image

proc imageRendererIds(fixture: MarkdownImageFixture): HashSet[int64] =
  for chunk in fixture.display.overlay.snapshot.map.items(()):
    if chunk.kind == OverlayMapChunkKind.String and chunk.id == fixture.markdown.imageOverlayId.get:
      result.incl(chunk.renderId)

proc imageRenderersValid(fixture: MarkdownImageFixture): bool =
  for id in fixture.imageRendererIds():
    if not fixture.decorations.customOverlayRenderers.contains(CustomRendererId(id)):
      return false
  true

proc waitForImageOverlays(fixture: MarkdownImageFixture, count: int) =
  for i in 0 ..< 1000:
    if fixture.imageRendererIds().len == count and
        fixture.markdown.imageRenderers.len == count:
      return
    waitFor sleepAsync(1.milliseconds)
  raise newException(AssertionDefect, "Markdown image overlays did not settle")

proc decodeOnWorker(decoder: ptr ImageDecoder): int {.gcsafe, raises: [].} =
  decodeNextImageFrame(decoder)
  getThreadId()

suite "GIF decoder":
  test "decodes and loops a frame":
    let data = decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==")
    let dimensions = decodeGifDimensions(data)
    check dimensions.width == 1
    check dimensions.height == 1
    var count = 0
    for (image, delay) in decodeGif(data, loop = true):
      check image.width == 1
      check image.height == 1
      check delay == 0
      inc count
      if count == 2:
        break
    check count == 2

  test "worker decodes successive GIF frames and loops":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
    let mainThread = getThreadId()
    for i in 0 .. 2:
      let worker = spawn decodeOnWorker(decoder.addr)
      check ^worker != mainThread
      check decoder.error == ""
      require decoder.frame != nil
      let pixel = decoder.frame.data[0]
      if i mod 2 == 0:
        check pixel.r == 255 and pixel.b == 0
        check abs(decoder.delay - 0.05) < 0.001
      else:
        check pixel.r == 0 and pixel.b == 255
        check abs(decoder.delay - 0.1) < 0.001

  test "invalid image reports a decode error":
    var decoder = ImageDecoder(animated: true, data: "not a GIF")
    let worker = spawn decodeOnWorker(decoder.addr)
    discard ^worker
    check decoder.frame == nil
    check decoder.error.len > 0

  test "truncated LZW data reports an error":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"))
    decodeNextImageFrame(decoder.addr)
    check decoder.frame == nil
    check decoder.error.len > 0

  test "background disposal displays the frame before clearing it":
    var data = decode("R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7")
    data[11] = '\x01'
    data[22] = '\x08'
    var decoder = ImageDecoder(animated: true, data: data)
    decodeNextImageFrame(decoder.addr)
    check decoder.error == ""
    require decoder.frame != nil
    check decoder.frame.data[0].r == 255 and decoder.frame.data[0].b == 0
    decodeNextImageFrame(decoder.addr)
    check decoder.error == ""
    require decoder.frame != nil
    check decoder.frame.data[0].r == 0 and decoder.frame.data[0].b == 255

  test "restore-previous disposal preserves the canvas for later frames":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAgABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAACAAEAAAICBAoAIfkEDAUAAAAsAAAAAAEAAQAAAgJMAQAh+QQABQAAACwBAAAAAQABAAACAkwBADs="))
    for i in 0 .. 2:
      decodeNextImageFrame(decoder.addr)
      check decoder.error == ""
      require decoder.frame != nil
      if i == 2:
        check decoder.frame.data[0].r == 255
        check decoder.frame.data[1].b == 255

suite "Markdown image links":
  test "accepts supported image paths and rejects other links":
    check markdownImagePath("[one](a.PNG)") == some("a.PNG")
    check markdownImagePath("[two](dir/b.gif)") == some("dir/b.gif")
    check markdownImagePath("[x](c.bmp)") == some("c.bmp")
    check markdownImagePath("[x](a.txt)").isNone

  test "accepts HTTPS queries and fragments without changing the URL":
    check markdownImagePath("![x](https://example.com/a.PNG?v=2#preview)") ==
      some("https://example.com/a.PNG?v=2#preview")
    check markdownImagePath("![x](https://example.com/a.gif?token=x/)") ==
      some("https://example.com/a.gif?token=x/")
    check markdownImagePath("[x](https://example.com/a.txt?file=.png)").isNone
    let document = newDocument()
    document.filename = "local://docs/test.md"
    document.vfs = newVFSInMemory()
    check document.resolveImagePath("https://example.com/a.png?token=x/", @[]) ==
      "https://example.com/a.png?token=x/"
    check document.resolveImagePath("images/a.png", @[@["images/", "https://example.com/"]]) ==
      "https://example.com/a.png"

  test "searches rope snapshots with byte-accurate ranges":
    let content = Rope.new("é ![one](a.PNG)\n![two](dir/b.gif) [x](a.txt)")
    let ranges = waitFor findAllAsync(content.slice(int), "\\[.*?\\]\\(.*?\\)")
    require ranges.len == 3
    check ranges[0].a.row == 0 and ranges[0].a.column == 4
    check markdownImagePath($content[ranges[0]]) == some("a.PNG")
    check ranges[1].a.row == 1 and ranges[1].a.column == 1
    check markdownImagePath($content[ranges[1]]) == some("dir/b.gif")
    check markdownImagePath($content[ranges[2]]).isNone

proc checkImageDeletionRefresh() =
  for deleteImage in [false, true]:
    let fixture = newMarkdownImageFixture()
    defer: componentDeinitialize(fixture.markdown)
    waitFor fixture.markdown.refreshImages()
    fixture.waitForImageOverlays(2)
    let path = fixture.document.resolveImagePath("b.png", @[])
    let survivingImage = fixture.markdown.images[path]
    let deleted = if deleteImage: point(0, 0)...point(1, 0)
      else: point(1, 0)...point(2, 0)
    discard fixture.text.buffer.edit([(deleted, "")])
    fixture.document.revision.inc
    var patch = Patch[Point]()
    patch.add initEdit(deleted, deleted.a...deleted.a)
    fixture.display.edit(fixture.text.buffer.snapshot.clone(), patch)
    let expectedCount = if deleteImage: 1 else: 2
    check fixture.imageRendererIds().len == expectedCount
    check fixture.imageRenderersValid()
    let flickered = new(bool)
    discard fixture.display.overlay.onUpdated.subscribe proc(args: auto) {.gcsafe, raises: [].} =
      if fixture.imageRendererIds().len != expectedCount or not fixture.imageRenderersValid():
        flickered[] = true
    waitFor fixture.markdown.refreshImages()
    check fixture.imageRendererIds().len == expectedCount
    check fixture.imageRenderersValid()
    fixture.waitForImageOverlays(expectedCount)
    check not flickered[]
    check fixture.markdown.images[path] == survivingImage
    check survivingImage.loaded
    check survivingImage.image.uint64 == 2

proc checkSupersededImageRefresh() =
  let fixture = newMarkdownImageFixture()
  defer: componentDeinitialize(fixture.markdown)
  waitFor fixture.markdown.refreshImages()
  fixture.waitForImageOverlays(2)
  let oldRenderers = fixture.imageRendererIds()
  let image = fixture.markdown.images[fixture.document.resolveImagePath("b.png", @[])]
  let intermediate = fixture.decorations.addCustomRenderer(createImageRenderer(image, 12))
  let latest = fixture.decorations.addCustomRenderer(createImageRenderer(image, 13))
  fixture.markdown.imageRenderers.add(intermediate)
  fixture.markdown.imageRenderers.add(latest)
  let p = point(2, 1)
  let invalidRenderer = new(bool)
  discard fixture.display.overlay.onUpdated.subscribe proc(args: auto) {.gcsafe, raises: [].} =
    if not fixture.imageRenderersValid():
      invalidRenderer[] = true
  fixture.markdown.replaceImageOverlays(fixture.decorations,
    @[(p...p, "*", "comment", Bias.Right, intermediate.int64, OverlayRenderLocation.Inline)])
  fixture.markdown.replaceImageOverlays(fixture.decorations,
    @[(p...p, "*", "comment", Bias.Right, latest.int64, OverlayRenderLocation.Inline)])
  check fixture.imageRendererIds() == oldRenderers
  check fixture.decorations.customOverlayRenderers.contains(intermediate)
  check fixture.decorations.customOverlayRenderers.contains(latest)
  fixture.waitForImageOverlays(1)
  check not invalidRenderer[]
  check fixture.imageRendererIds() == toHashSet([latest.int64])
  check not fixture.decorations.customOverlayRenderers.contains(intermediate)
  for id in oldRenderers:
    check not fixture.decorations.customOverlayRenderers.contains(CustomRendererId(id))
  fixture.markdown.replaceImageOverlays(fixture.decorations, @[])
  fixture.waitForImageOverlays(0)
  check not fixture.decorations.customOverlayRenderers.contains(latest)

suite "Markdown image refresh":
  var previousServices: Services
  setup:
    previousServices = gServices
    gServices = Services()
    let platformService = PlatformService()
    gServices.addService(platformService)
    platformService.setPlatform(Platform(backend: Backend.Gui,
      uploadImagePixelsImpl: proc(self: Platform, image: UiImageId, width, height: int,
          pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
        raise newException(AssertionDefect, "Cached images must not be uploaded again")))
    gServices.waitForServices()
  teardown:
    gServices = previousServices

  test "deleting an image or ordinary line never clears surviving image overlays":
    checkImageDeletionRefresh()

  test "superseded replacements retain in-flight renderers and retire them after installation":
    checkSupersededImageRefresh()

  test "renderer borrows component images without reloading or destroying their textures":
    let fixture = newMarkdownImageFixture("docs/images.md")
    defer: componentDeinitialize(fixture.markdown)
    const markdownInjections = staticRead("../../languages/markdown/queries/injections.scm")
    waitFor fixture.document.vfs.write("app://languages/markdown/queries/injections.scm", markdownInjections)
    gServices.addService(VFSService(vfs: fixture.document.vfs))
    gServices.waitForServices()
    init_module_markdown_renderer()
    defer: clearMarkdownCache()
    let destroyed = new(seq[uint64])
    let platform = gServices.getServiceChecked(PlatformService).platform
    platform.destroyImageImpl = proc(self: Platform, image: UiImageId) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        destroyed[].add image.uint64
    proc measure(text: openArray[char], fontId: UiFontId, fontSize, maxWidth: float32,
        flags: UiTextFlags): UiTextArrangement {.gcsafe, raises: [].} =
      result.size = nuiMath.vec2(text.len.float32 * 8, 20)
    var builder = newBuilder(measure)
    var found = false
    for i in 0 ..< 1000:
      discard builder.beginUiFrame(400, 400, UiInputSnapshot())
      builder.node:
        discard builder.width(400).fitY()
        builder.renderMarkdown("![one](a.png)", basePath = "docs")
      builder.endUiFrame()
      for node in builder.frame.nodes:
        if node.debugName == "markdown-image":
          found = true
      if found:
        break
      waitFor sleepAsync(1.milliseconds)
    require found
    fixture.markdown.discardImages()
    check 1'u64 notin destroyed[]
    check 2'u64 in destroyed[]
    clearMarkdownCache()
    check 1'u64 in destroyed[]

  test "concurrent image requests share loading and cache clearing preserves borrowers":
    let files = newVFSInMemory()
    waitFor files.write("shared.gif", decode(
      "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAICRAEAOw=="))
    let uploaded = new(int)
    let destroyed = new(seq[uint64])
    let platform = gServices.getServiceChecked(PlatformService).platform
    platform.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
        pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        inc uploaded[]
        return UiImageId(100 + uploaded[])
    platform.destroyImageImpl = proc(self: Platform, image: UiImageId) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        destroyed[].add image.uint64
    let first = acquireImage(files, "shared.gif")
    let second = acquireImage(files, "shared.gif")
    check first == second
    for i in 0 ..< 1000:
      if first.loaded:
        break
      waitFor sleepAsync(1.milliseconds)
    require first.loaded
    check uploaded[] == 1
    image_cache.clearImageCache()
    for i in 0 ..< 1000:
      if first.loaded:
        break
      waitFor sleepAsync(1.milliseconds)
    require first.loaded
    check uploaded[] == 2
    check second.image.uint64 == 102
    first.releaseImage()
    check destroyed[] == @[101'u64]
    second.releaseImage()
    check destroyed[] == @[101'u64, 102'u64]
    let cancelled = acquireImage(files, "shared.gif")
    cancelled.releaseImage()
    let beforeCancelWait = uploaded[]
    waitFor sleepAsync(50.milliseconds)
    check uploaded[] == beforeCancelWait

  test "Markdown GIF playback updates the existing texture and stops when discarded":
    let fixture = newMarkdownImageFixture()
    defer: componentDeinitialize(fixture.markdown)
    fixture.markdown.imageUpdateTask.deinit()
    fixture.markdown.imageUpdateTask = nil
    let path = "animated.gif"
    waitFor fixture.document.vfs.write(path, decode(
      "R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
    let uploads = new(seq[ColorRGBX])
    let platform = gServices.getServiceChecked(PlatformService).platform
    platform.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
        pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        uploads[].add(pixels[0])
        return if image.uint64 == 0: UiImageId(99) else: image
    let image = acquireImage(fixture.document.vfs, path)
    fixture.markdown.images[path] = image
    for i in 0 ..< 100:
      if image.loaded:
        break
      waitFor sleepAsync(10.milliseconds)
    require image.loaded
    check image.image.uint64 == 99
    check uploads[][0].r == 255
    image.markVisible()
    for i in 0 ..< 100:
      if uploads[].len >= 2:
        break
      waitFor sleepAsync(10.milliseconds)
    require uploads[].len >= 2
    check uploads[][1].b == 255
    fixture.markdown.discardImages()
    let count = uploads[].len
    waitFor sleepAsync(100.milliseconds)
    check uploads[].len == count

proc checkImageEditorGifPlayback() =
  let previousServices = gServices
  gServices = Services()
  defer: gServices = previousServices
  gServices.addBuiltinServices()
  let platform = Platform()
  gServices.getServiceChecked(PlatformService).setPlatform(platform)
  init_module_command_service()
  init_module_vfs_service()
  init_module_event_service()
  gServices.waitForServices()
  init_module_image()
  let editors = gServices.getServiceChecked(DocumentEditorService)
  let vfs = gServices.getServiceChecked(VFSService).vfs
  vfs.mount("gif-test://", newVFSInMemory())
  let gif = decode("R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7")
  waitFor vfs.write("gif-test://animation.gif", gif)
  waitFor vfs.write("gif-test://invalid.gif", "invalid GIF")
  waitFor vfs.write("gif-test://static.png", "static")
  type Uploads = ref object
    colors: seq[ColorRGBX]
    destroyed: seq[uint64]
    nextId: uint64
  let uploads = Uploads(nextId: 40)
  platform.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
      pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
    uploads.colors.add(pixels[0])
    if image.uint64 != 0:
      return image
    inc uploads.nextId
    UiImageId(uploads.nextId)
  platform.destroyImageImpl = proc(self: Platform, image: UiImageId) {.gcsafe, raises: [].} =
    uploads.destroyed.add(image.uint64)
  platform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
    LoadedImage(image: UiImageId(80), width: 10, height: 20)
  proc waitForLoad(doc: ImageDocument) =
    for i in 0 ..< 1000:
      if not doc.requiresLoad and not doc.isLoadingAsync:
        return
      waitFor sleepAsync(1.milliseconds)
    raise newException(AssertionDefect, "Image load did not finish")
  proc measure(text: openArray[char], fontId: UiFontId, fontSize, maxWidth: float32,
      flags: UiTextFlags): UiTextArrangement {.raises: [].} =
    result.size = nuiMath.vec2(text.len.float32 * 8, 20)
  proc render(editor: DocumentEditor, builder: var UiBuilder) =
    discard builder.beginUiFrame(800, 600, UiInputSnapshot())
    editor.renderNui(builder)
    builder.endUiFrame(buildMeshRenderCommands = true)

  let doc = editors.openDocument("gif-test://animation.gif").get().ImageDocument
  let editor = editors.createEditorForDocument(doc).get()
  doc.waitForLoad()
  require doc.loadError == ""
  require uploads.colors.len == 1
  check uploads.colors[0].r == 255
  check doc.image.uint64 == 41
  waitFor sleepAsync(150.milliseconds)
  check uploads.colors.len == 1
  var builder = newBuilder(measure)
  editor.render(builder)
  editor.render(builder)
  var rendered = false
  for cmd in builder.frameOutput.commands:
    if cmd.kind == CmdImage and cmd.imageId.uint64 == 41:
      rendered = true
      check cmd.premultipliedAlpha
  check rendered
  for i in 0 ..< 100:
    if uploads.colors.len >= 3:
      break
    waitFor sleepAsync(10.milliseconds)
  require uploads.colors.len >= 3
  check uploads.colors[1].b == 255
  check uploads.colors[2].r == 255
  check doc.image.uint64 == 41
  waitFor sleepAsync(800.milliseconds)
  let pausedCount = uploads.colors.len
  waitFor sleepAsync(300.milliseconds)
  check uploads.colors.len == pausedCount
  doc.load()
  doc.waitForLoad()
  check doc.image.uint64 == 42
  check 41'u64 in uploads.destroyed
  editor.render(builder)
  editors.closeEditor(editor)
  check 42'u64 in uploads.destroyed
  let closeCount = uploads.colors.len
  waitFor sleepAsync(300.milliseconds)
  check uploads.colors.len == closeCount

  let invalid = editors.openDocument("gif-test://invalid.gif").get().ImageDocument
  let invalidEditor = editors.createEditorForDocument(invalid).get()
  invalid.waitForLoad()
  check invalid.loadError.contains("Failed to decode GIF")
  editors.closeEditor(invalidEditor)

  let superseded = editors.createDocument("image", "gif-test://animation.gif", load = false).ImageDocument
  let supersededEditor = editors.createEditorForDocument(superseded).get()
  superseded.load()
  let before = uploads.colors.len
  superseded.load("gif-test://static.png")
  superseded.waitForLoad()
  waitFor sleepAsync(150.milliseconds)
  check superseded.image.uint64 == 80
  check superseded.imageWidth == 10 and superseded.imageHeight == 20
  check uploads.colors.len == before
  editors.closeEditor(supersededEditor)

suite "Image editor GIF playback":
  test "plays visible frames and handles reload, close, errors, and superseded loads":
    checkImageEditorGifPlayback()
