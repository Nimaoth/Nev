import std/[locks, options]
import vmath, chroma
import misc/[event, timer, custom_async, render_command]
import vfs, app_options, scripting_api, pixie, misc/input_api, service
import nuigi

export input_api, event

func backendSpacing*(builder: UiBuilder, graphicalValue: float32,
    terminalValue = 0.0'f32): float32 {.inline.} =
  if builder.backendType == UiBackendType.Terminal:
    terminalValue
  else:
    graphicalValue

proc backendPadding*(builder: var UiBuilder, graphicalValue: float32,
    terminalValue = 0.0'f32): var UiBuilder {.discardable, inline.} =
  discard builder.padding(builder.backendSpacing(graphicalValue, terminalValue))
  builder

proc backendPaddingX*(builder: var UiBuilder, graphicalValue: float32,
    terminalValue = 0.0'f32): var UiBuilder {.discardable, inline.} =
  discard builder.paddingX(builder.backendSpacing(graphicalValue, terminalValue))
  builder

proc backendPaddingY*(builder: var UiBuilder, graphicalValue: float32,
    terminalValue = 0.0'f32): var UiBuilder {.discardable, inline.} =
  discard builder.paddingY(builder.backendSpacing(graphicalValue, terminalValue))
  builder

proc backendGap*(builder: var UiBuilder, graphicalValue: float32,
    terminalValue = 0.0'f32): var UiBuilder {.discardable, inline.} =
  discard builder.gap(builder.backendSpacing(graphicalValue, terminalValue))
  builder

proc backendBorderWidth*(builder: var UiBuilder, graphicalValue: float32,
    terminalValue = 1.0'f32): var UiBuilder {.discardable, inline.} =
  discard builder.borderWidth(builder.backendSpacing(graphicalValue, terminalValue))
  builder

type
  RequestRenderImpl* = proc(self: Platform, redrawEverything: bool) {.gcsafe, raises: [].}
  RenderImpl* = proc(self: Platform, rerender: bool) {.gcsafe, raises: [].}
  SizeChangedImpl* = proc(self: Platform): bool {.gcsafe, raises: [].}
  SizeImpl* = proc(self: Platform): Vec2 {.gcsafe, raises: [].}
  InitImpl* = proc(self: Platform, options: AppOptions) {.raises: [].}
  DeinitImpl* = proc(self: Platform) {.raises: [].}
  ProcessEventsImpl* = proc(self: Platform): int {.gcsafe, raises: [].}
  FontSizeSetImpl* = proc(self: Platform, fontSize: float) {.gcsafe, raises: [].}
  LineDistanceSetImpl* = proc(self: Platform, lineDistance: float) {.gcsafe, raises: [].}
  SetFontImpl* = proc(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string, fallbackFonts: seq[string]) {.gcsafe, raises: [].}
  SetUiFontImpl* = proc(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string) {.gcsafe, raises: [].}
  GetFontInfoImpl* = proc(self: Platform, fontSize: float, flags: UINodeFlags): ptr FontInfo {.gcsafe, raises: [].}
  FontSizeImpl* = proc(self: Platform): float {.gcsafe, raises: [].}
  LineDistanceImpl* = proc(self: Platform): float {.gcsafe, raises: [].}
  LineHeightImpl* = proc(self: Platform): float {.gcsafe, raises: [].}
  CharWidthImpl* = proc(self: Platform): float {.gcsafe, raises: [].}
  CharGapImpl* = proc(self: Platform): float {.gcsafe, raises: [].}
  MeasureTextImpl* = proc(self: Platform, text: string): Vec2 {.gcsafe, raises: [].}
  PreventDefaultImpl* = proc(self: Platform) {.gcsafe, raises: [].}
  GetStatisticsStringImpl* = proc(self: Platform): string {.gcsafe, raises: [].}
  LayoutTextImpl* = proc(self: Platform, text: string): seq[Rect] {.gcsafe, raises: [].}
  SetVsyncImpl* = proc(self: Platform, enabled: bool) {.gcsafe, raises: [].}
  SetFontHintingImpl* = proc(self: Platform, hinting: string) {.gcsafe, raises: [].}
  MoveToMonitorImpl* = proc(self: Platform, index: int) {.gcsafe, raises: [].}
  FocusWindowImpl* = proc(self: Platform) {.gcsafe, raises: [].}
  RequestAttentionImpl* = proc(self: Platform) {.gcsafe, raises: [].}
  SetClipboardTextImpl* = proc(self: Platform, str: string) {.gcsafe, raises: [].}
  GetClipboardTextImpl* = proc(self: Platform): Future[Option[string]] {.gcsafe, async: (raises: []).}
  GetClipboardImageImpl* = proc(self: Platform): tuple[mimeType, data: string] {.gcsafe, raises: [].}
  SetTitleImpl* = proc(self: Platform, title: string) {.gcsafe, raises: [].}
  ShouldRenderImpl* = proc(self: Platform): bool {.gcsafe, raises: [].}
  BeginNuiFrameImpl* = proc(self: Platform) {.gcsafe, raises: [].}
  EndNuiFrameImpl* = proc(self: Platform) {.gcsafe, raises: [].}
  BuildSettingsImpl* = proc(self: Platform, builder: var UiBuilder) {.gcsafe, raises: [].}

  LoadedImage* = object
    ## A decoded image uploaded to the platform. `image` is a `UiImageId` that
    ## can be used in `CmdImage` render commands; 0 means loading failed.
    image*: UiImageId
    width*: int
    height*: int

  LoadImageImpl* = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].}
  UploadImagePixelsImpl* = proc(self: Platform, image: UiImageId, width, height: int,
    pixels: openArray[chroma.ColorRGBX]): UiImageId {.gcsafe, raises: [].}
  DestroyImageImpl* = proc(self: Platform, image: UiImageId) {.gcsafe, raises: [].}

  Platform* = ref object of RootObj
    nui*: UiBuilder
    redrawEverything*: bool
    requestedRender*: bool
    showDrawnNodes*: bool = false
    supportsThinCursor*: bool
    focused*: bool
    deltaTime*: float
    frameTimer*: Timer
    eventCounter*: int
    onResize*: Event[void]
    onKeyPress*: Event[tuple[input: int64, modifiers: Modifiers]]
    onKeyRelease*: Event[tuple[input: int64, modifiers: Modifiers]]
    onRune*: Event[tuple[input: int64, modifiers: Modifiers]]
    onModifiersChanged*: Event[tuple[old: Modifiers, new: Modifiers]]
    onMousePress*: Event[tuple[button: MouseButton, modifiers: Modifiers, pos: Vec2]]
    onMouseRelease*: Event[tuple[button: MouseButton, modifiers: Modifiers, pos: Vec2]]
    onMouseMove*: Event[tuple[pos: Vec2, delta: Vec2, modifiers: Modifiers, buttons: set[MouseButton]]]
    onScroll*: Event[tuple[pos: Vec2, scroll: Vec2, modifiers: Modifiers]]
    onCloseRequested*: Event[void]
    onDropFile*: Event[tuple[path: string, content: string]]
    onFocusChanged*: Event[bool]
    onPreRender*: Event[Platform]
    logNextFrameTime*: bool
    lastEventTime*: Timer
    vfs*: VFS
    backend*: Backend
    currentModifiers*: Modifiers

    requestRenderImpl*: RequestRenderImpl
    renderImpl*: RenderImpl
    sizeChangedImpl*: SizeChangedImpl
    sizeImpl*: SizeImpl
    initImpl*: InitImpl
    deinitImpl*: DeinitImpl
    processEventsImpl*: ProcessEventsImpl
    fontSizeSetImpl*: FontSizeSetImpl
    lineDistanceSetImpl*: LineDistanceSetImpl
    setFontImpl*: SetFontImpl
    setUiFontImpl*: SetUiFontImpl
    getFontInfoImpl*: GetFontInfoImpl
    fontSizeImpl*: FontSizeImpl
    lineDistanceImpl*: LineDistanceImpl
    lineHeightImpl*: LineHeightImpl
    charWidthImpl*: CharWidthImpl
    charGapImpl*: CharGapImpl
    preventDefaultImpl*: PreventDefaultImpl
    getStatisticsStringImpl*: GetStatisticsStringImpl
    setVsyncImpl*: SetVsyncImpl
    setFontHintingImpl*: SetFontHintingImpl
    moveToMonitorImpl*: MoveToMonitorImpl
    focusWindowImpl*: FocusWindowImpl
    requestAttentionImpl*: RequestAttentionImpl
    setClipboardTextImpl*: SetClipboardTextImpl
    getClipboardTextImpl*: GetClipboardTextImpl
    getClipboardImageImpl*: GetClipboardImageImpl
    setTitleImpl*: SetTitleImpl
    shouldRenderImpl*: ShouldRenderImpl
    beginNuiFrameImpl*: BeginNuiFrameImpl
    endNuiFrameImpl*: EndNuiFrameImpl
    buildSettingsImpl*: BuildSettingsImpl
    loadImageImpl*: LoadImageImpl
    uploadImagePixelsImpl*: UploadImagePixelsImpl
    destroyImageImpl*: DestroyImageImpl

  PlatformService* = ref object of Service
    platform*: Platform
    platformSetFuture: Future[void]

func serviceName*(_: typedesc[PlatformService]): string = "PlatformService"

addBuiltinService(PlatformService)

method init*(self: PlatformService): Future[Result[void, ref CatchableError]] {.async: (raises: []).} =
  self.platformSetFuture = newFuture[void]()
  try:
    await self.platformSetFuture
  except CatchableError as e:
    result.err(e)
  return ok()

proc setPlatform*(self: PlatformService, platform: Platform) =
  assert self.platform.isNil
  self.platform = platform
  self.platformSetFuture.complete()

proc requestRender*(self: Platform, redrawEverything = false) =
  if self.requestRenderImpl != nil:
    self.requestRenderImpl(self, redrawEverything)
  else:
    self.requestedRender = true
    self.redrawEverything = self.redrawEverything or redrawEverything

proc render*(self: Platform, rerender: bool) =
  if self.renderImpl != nil:
    self.renderImpl(self, rerender)

proc sizeChanged*(self: Platform): bool =
  if self.sizeChangedImpl != nil:
    return self.sizeChangedImpl(self)

proc size*(self: Platform): Vec2 =
  if self.sizeImpl != nil:
    return self.sizeImpl(self)

proc init*(self: Platform, options: AppOptions) =
  if self.initImpl != nil:
    self.initImpl(self, options)

proc deinit*(self: Platform) =
  if self.deinitImpl != nil:
    self.deinitImpl(self)

proc processEvents*(self: Platform): int =
  if self.processEventsImpl != nil:
    return self.processEventsImpl(self)

proc `fontSize=`*(self: Platform, fontSize: float) =
  if self.fontSizeSetImpl != nil:
    self.fontSizeSetImpl(self, fontSize)

proc `lineDistance=`*(self: Platform, lineDistance: float) =
  if self.lineDistanceSetImpl != nil:
    self.lineDistanceSetImpl(self, lineDistance)

proc setFont*(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string, fallbackFonts: seq[string]) =
  if self.setFontImpl != nil:
    self.setFontImpl(self, fontRegular, fontBold, fontItalic, fontBoldItalic, fallbackFonts)

proc setUiFont*(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string) =
  if self.setUiFontImpl != nil:
    self.setUiFontImpl(self, fontRegular, fontBold, fontItalic, fontBoldItalic)

proc getFontInfo*(self: Platform, fontSize: float, flags: UINodeFlags): ptr FontInfo =
  if self.getFontInfoImpl != nil:
    return self.getFontInfoImpl(self, fontSize, flags)

proc fontSize*(self: Platform): float =
  if self.fontSizeImpl != nil:
    return self.fontSizeImpl(self)

proc lineDistance*(self: Platform): float =
  if self.lineDistanceImpl != nil:
    return self.lineDistanceImpl(self)

proc lineHeight*(self: Platform): float =
  if self.lineHeightImpl != nil:
    return self.lineHeightImpl(self)

proc charWidth*(self: Platform): float =
  if self.charWidthImpl != nil:
    return self.charWidthImpl(self)

proc charGap*(self: Platform): float =
  if self.charGapImpl != nil:
    return self.charGapImpl(self)

proc preventDefault*(self: Platform) =
  if self.preventDefaultImpl != nil:
    self.preventDefaultImpl(self)

proc getStatisticsString*(self: Platform): string =
  if self.getStatisticsStringImpl != nil:
    return self.getStatisticsStringImpl(self)

proc setVsync*(self: Platform, enabled: bool) =
  if self.setVsyncImpl != nil:
    self.setVsyncImpl(self, enabled)

proc setFontHinting*(self: Platform, hinting: string) =
  if self.setFontHintingImpl != nil:
    self.setFontHintingImpl(self, hinting)

proc moveToMonitor*(self: Platform, index: int) =
  if self.moveToMonitorImpl != nil:
    self.moveToMonitorImpl(self, index)

proc focusWindow*(self: Platform) =
  if self.focusWindowImpl != nil:
    self.focusWindowImpl(self)

proc requestAttention*(self: Platform) =
  ## Signals that the window needs interaction (e.g. flashes the taskbar button) until it is focused.
  if self.requestAttentionImpl != nil:
    self.requestAttentionImpl(self)

proc setClipboardText*(self: Platform, str: string) =
  if self.setClipboardTextImpl != nil:
    self.setClipboardTextImpl(self, str)

proc getClipboardText*(self: Platform): Future[Option[string]] {.async.} =
  if self.getClipboardTextImpl != nil:
    return self.getClipboardTextImpl(self).await
  return string.none

proc getClipboardImage*(self: Platform): tuple[mimeType, data: string] =
  ## Encoded image (PNG, JPEG, GIF or BMP) on the clipboard; empty if there is none.
  if self.getClipboardImageImpl != nil:
    return self.getClipboardImageImpl(self)

proc setTitle*(self: Platform, title: string) =
  if self.setTitleImpl != nil:
    self.setTitleImpl(self, title)

proc shouldRender*(self: Platform): bool =
  if self.shouldRenderImpl != nil:
    return self.shouldRenderImpl(self)
  false

proc controlsRenderScheduling*(self: Platform): bool =
  self.shouldRenderImpl != nil

proc beginNuiFrame*(self: Platform) =
  if self.beginNuiFrameImpl != nil:
    self.beginNuiFrameImpl(self)

proc endNuiFrame*(self: Platform) =
  if self.endNuiFrameImpl != nil:
    self.endNuiFrameImpl(self)

proc loadImage*(self: Platform, data: string): LoadedImage =
  ## Decode an image file's bytes and upload it as a texture usable in `CmdImage`.
  ## Must be called on the main thread. Returns a zero `image` if unsupported/failed.
  if self.loadImageImpl != nil:
    return self.loadImageImpl(self, data)
  return LoadedImage()

proc uploadImagePixels*(self: Platform, image: UiImageId, width, height: int,
    pixels: openArray[chroma.ColorRGBX]): UiImageId =
  ## Upload premultiplied RGBA pixels on the main thread. A nonzero image is
  ## updated in place and must have the same dimensions.
  if self.uploadImagePixelsImpl != nil:
    return self.uploadImagePixelsImpl(self, image, width, height, pixels)
  UiImageId(0)

proc destroyImage*(self: Platform, image: UiImageId) =
  if self.destroyImageImpl != nil and image.uint64 != 0:
    self.destroyImageImpl(self, image)

include misc/dynlib_export

var texturesToUpload {.apprtlvar.}: seq[tuple[id: TextureId, width: int, height: int, data: seq[chroma.ColorRGBX], dynamic: bool]]
var texturesToDelete {.apprtlvar.}: seq[TextureId]
var texturesLock* {.apprtlvar.}: Lock
var reserveTextureImpl* {.apprtlvar.}: proc(): TextureId {.gcsafe, raises: [].}

when implModule:
  texturesLock.initLock()

proc takeTexturesToUpload*(): seq[tuple[id: TextureId, width: int, height: int, data: seq[chroma.ColorRGBX], dynamic: bool]] =
  {.gcsafe.}:
    withLock(texturesLock):
      swap(result, texturesToUpload)

proc takeTexturesToDelete*(): seq[TextureId] =
  {.gcsafe.}:
    withLock(texturesLock):
      swap(result, texturesToDelete)

proc createTexture*(width: int, height: int, data: sink seq[chroma.ColorRGBX], dynamic: bool = false): TextureId =
  {.gcsafe.}:
    withLock(texturesLock):
      if reserveTextureImpl == nil:
        return 0.TextureId
      let id = reserveTextureImpl()
      texturesToUpload.add((id, width, height, data, dynamic))
      return id

proc updateTexture*(id: TextureId, width: int, height: int, data: sink seq[chroma.ColorRGBX]) =
  {.gcsafe.}:
    withLock(texturesLock):
      texturesToUpload.add((id, width, height, data, true))

proc deleteTexture*(id: TextureId) =
  {.gcsafe.}:
    withLock(texturesLock):
      if reserveTextureImpl == nil:
        return
      texturesToDelete.add(id)

proc totalLineHeight*(self: Platform): float = self.lineHeight + self.lineDistance

proc totalBounds*(bounds: openArray[Rect]): Vec2 {.raises: [].} =
  for i in 0 ..< bounds.len:
    let rect = bounds[i]
    result.x = max(result.x, rect.x + rect.w)
    result.y = max(result.y, rect.y + rect.h)

proc setMods*(self: Platform, newMods: Modifiers) =
  let oldMods = self.currentModifiers
  self.currentModifiers = newMods
  if oldMods != newMods:
    self.onModifiersChanged.invoke (oldMods, newMods)
