discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

import std/[base64, unittest, threadpool, options]
import nimsumtree/rope
import misc/[gif, image_decoder, rope_regex, custom_async]
include ../../modules/markdown_component
import text/display_map
import misc/generational_seq

type MarkdownImageFixture = object
  markdown: MarkdownComponent
  decorations: DecorationComponent
  text: TextComponent
  document: Document
  display: DisplayMap

proc newMarkdownImageFixture(): MarkdownImageFixture =
  result.document = newDocument()
  result.document.filename = "images.md"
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
    result.markdown.images[resolved] = MarkdownImage(path: resolved, active: true,
      loaded: true, image: UiImageId(i + 1), width: 10, height: 10)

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
    check survivingImage.active and survivingImage.loaded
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
