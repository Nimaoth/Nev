#use vfs_service event_service config_store lisp input_handler log layout command_service

const currentSourcePath2 = currentSourcePath()
include module_base

# DLL API

# Nice wrappers

# Implementation
when implModule:
  import std/[options, strutils, os, json, strformat, math]
  import misc/[util, id, jsonex, myjsonutils, custom_async, event, gif_player]
  import document, document_editor, service, config_provider, vfs_service, event_service, log, command_service
  import platform, view_panel, layout/layout
  import nuigi/core/vecmath as nuiMath
  import nuigi/core/[arena, array_view]
  from nuigi import UiBuilder, UiImageId, UiRenderCommand, CmdImage, UiStyleIndex, UiTextStyleIndex,
    layoutHorizontalReverse, node, text, textStyleIndex, fit, fitY, fillX, fillY,
    size, anchors, pivot, offsets, finishAnchors, customRenderCommands, nodeStyle, rgba, MouseLeft,
    absoluteNodePos, currentNodeIndex, maskChildren, scrollable, TextureSamplerMode, enqueueNextFrame, `==`
  from nuigi/widgets import button

  {.push gcsafe.}
  {.push raises: [].}

  logCategory "image"

  const imageExtensions = [
    ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp", ".tga", ".ico", ".svg",
    ".avif", ".tif", ".tiff", ".hdr", ".exr", ".psd", ".qoi",
  ]

  const minZoom = 0.05'f32
  const maxZoom = 64.0'f32
  const zoomStep = 1.2'f32

  type
    ImageDocument* = ref object of Document
      services: Services
      editors: DocumentEditorService
      platform: Platform
      image*: UiImageId
      imagePremultiplied: bool
      imageWidth*: int
      imageHeight*: int
      loadError*: string
      loadTask: Future[void]
      loadGeneration: int
      player: GifPlayer
      onImageChanged: Event[void]
      fileWatchHandle: VFSWatchHandle

    ImageDocumentEditor* = ref object of DocumentEditor
      document: ImageDocument
      services: Services
      editors: DocumentEditorService
      configService: ConfigService
      eventBus: EventService
      layout: LayoutService
      loadedHandle: Id
      imageChangedHandle: Id
      lastBodySize: nuiMath.Vec2
      lastFitScale*: float32
      zoom*: float32 = 1.0
      pan*: nuiMath.Vec2
      dragging: bool

    ImageDocumentFactory* = ref object of DocumentFactory
    ImageDocumentEditorFactory* = ref object of DocumentEditorFactory

  proc isImageFile*(path: string): bool =
    let ext = path.splitFile.ext.toLowerAscii
    return ext in imageExtensions

  proc enableAutoReload(self: ImageDocument) =
    if self.fileWatchHandle.isBound and self.fileWatchHandle.path == self.filename:
      return
    self.fileWatchHandle.unwatch()
    self.fileWatchHandle = self.vfs.watch(self.filename, proc(events: seq[PathEvent]) {.gcsafe, raises: [].} =
      if not self.isInitialized:
        return
      for e in events:
        if e.action == Modify:
          log lvlInfo, &"Reloading image '{self.filename}' after on-disk change"
          self.load()
          break
    )
    self.fileWatchHandle.path = self.filename

  proc loadAsync(self: ImageDocument, filename: string, generation: int): Future[void] {.async: (raises: []).} =
    self.isLoadingAsync = true
    try:
      let data = await self.vfs.read(filename, {Binary})
      if not self.isInitialized or generation != self.loadGeneration:
        return
      if filename.splitFile.ext.toLowerAscii == ".gif" and self.platform != nil and
          self.platform.uploadImagePixelsImpl != nil:
        let player = newGifPlayer(data)
        self.player = player
        await player.decodeFrame()
        if not self.isInitialized or generation != self.loadGeneration or not player.active:
          return
        if player.decoder.error.len > 0 or player.decoder.frame == nil:
          self.loadError = "Failed to decode GIF: " & player.decoder.error
          player.stop()
          return
        let frame = player.decoder.frame
        let image = self.platform.uploadImagePixels(UiImageId(0), frame.width, frame.height, frame.data)
        if image.uint64 == 0:
          self.loadError = "Failed to upload GIF image"
          player.stop()
          return
        self.platform.destroyImage(self.image)
        self.image = image
        self.imagePremultiplied = true
        self.imageWidth = frame.width
        self.imageHeight = frame.height
        asyncSpawn player.play(
          proc(): bool {.gcsafe, raises: [].} =
            let frame = player.decoder.frame
            if frame.width != self.imageWidth or frame.height != self.imageHeight or
                self.platform.uploadImagePixels(self.image, frame.width, frame.height, frame.data).uint64 == 0:
              log lvlError, &"Failed to update GIF '{filename}'"
              return false
            true,
          proc() {.gcsafe, raises: [].} = self.onImageChanged.invoke(),
          proc(message: string) {.gcsafe, raises: [].} =
            log lvlError, &"Failed to decode GIF '{filename}': {message}"
        )
      else:
        let loaded = if self.platform != nil: self.platform.loadImage(data) else: LoadedImage()
        if self.platform != nil:
          self.platform.destroyImage(self.image)
        self.image = loaded.image
        self.imagePremultiplied = false
        self.imageWidth = loaded.width
        self.imageHeight = loaded.height
        self.loadError = if loaded.image.uint64 == 0:
            "Failed to decode image (unsupported format or corrupted file)"
          else:
            ""
    except IOError as e:
      if self.isInitialized and generation == self.loadGeneration:
        self.loadError = e.msg
    except CatchableError as e:
      if self.isInitialized and generation == self.loadGeneration:
        self.loadError = e.msg
    finally:
      if self.isInitialized and generation == self.loadGeneration:
        self.isLoadingAsync = false
        if self.isBackedByFile:
          self.enableAutoReload()
        self.onDocumentLoaded.invoke(self)

  proc imageDocumentLoad(self: Document, filename: string = "", temp: bool = false) =
    let self = self.ImageDocument
    let filename = if filename.len > 0: self.vfs.normalize(filename) else: self.filename
    if filename.len == 0:
      log lvlError, "load: Missing filename"
      return

    if not temp:
      self.filename = filename
      self.isBackedByFile = true
    self.requiresLoad = false
    self.loadError = ""

    inc self.loadGeneration
    self.player.stop()
    self.player = nil
    self.loadTask = self.loadAsync(filename, self.loadGeneration)

  proc imageDocumentDeinit(self: Document) =
    let self = self.ImageDocument
    if not self.isInitialized:
      return
    self.isInitialized = false
    inc self.loadGeneration
    self.player.stop()
    self.player = nil
    self.fileWatchHandle.unwatch()
    if self.platform != nil:
      self.platform.destroyImage(self.image)
    self.image = UiImageId(0)
    self.editors.unregisterDocument(self)

  proc newImageDocument*(services: Services, filename: string, load: bool, id = Id.none): ImageDocument =
    log lvlInfo, &"Creating new image document '{filename}'"
    new(result)
    let self = result
    if id.isSome:
      self.uniqueId = id.get
    else:
      self.uniqueId = newId()
    self.isInitialized = true
    self.services = services
    self.editors = services.getServiceChecked(DocumentEditorService)
    self.platform = services.getServiceChecked(PlatformService).platform
    self.vfs = services.getServiceChecked(VFSService).vfs
    self.filename = self.vfs.normalize(filename)
    self.isBackedByFile = load
    self.requiresLoad = load
    self.readOnly = true
    self.loadImpl = imageDocumentLoad
    self.deinitImpl = imageDocumentDeinit

    self.editors.registerDocument(self)
    self.services.getServiceChecked(EventService).emit(&"document/{self.id}/registered", $self.id)

  proc imageEditorDeinit(self: DocumentEditor) =
    let self = self.ImageDocumentEditor
    if self.document != nil:
      self.document.onDocumentLoaded.unsubscribe(self.loadedHandle)
      self.document.onImageChanged.unsubscribe(self.imageChangedHandle)
    self.editors.unregisterEditor(self)
    self.eventBus.emit(&"editor/{self.id}/destroy", $self.id)
    if self.config.isNotNil:
      self.configService.removeStore(self.config)
    self[] = default(typeof(self[]))

  proc resetZoom*(self: ImageDocumentEditor) =
    if self == nil:
      return
    self.zoom = 1.0
    self.pan = nuiMath.vec2(0, 0)
    self.dragging = false
    self.markDirty()

  proc zoomBy*(self: ImageDocumentEditor, factor: float32) =
    ## Zoom about the body center, keeping the centered point stable.
    if self == nil:
      return
    let old = self.zoom
    self.zoom = min(max(self.zoom * factor, minZoom), maxZoom)
    if old > 0:
      self.pan = self.pan * (self.zoom / old)
    self.markDirty()

  proc zoomIn*(self: ImageDocumentEditor, factor: float32 = zoomStep) =
    self.zoomBy(factor)

  proc zoomOut*(self: ImageDocumentEditor, factor: float32 = zoomStep) =
    self.zoomBy(1.0'f32 / factor)

  proc zoomFit*(self: ImageDocumentEditor) =
    ## Zoom so the whole image fits the editor body (aspect preserved).
    if self == nil:
      return
    self.zoom = 1.0
    self.pan = nuiMath.vec2(0, 0)
    self.dragging = false
    self.markDirty()

  proc zoomActual*(self: ImageDocumentEditor) =
    ## Zoom so the image renders at its original pixel resolution (1:1).
    if self == nil:
      return
    if self.lastFitScale > 0:
      self.zoom = min(max(1.0'f32 / self.lastFitScale, minZoom), maxZoom)
    self.pan = nuiMath.vec2(0, 0)
    self.dragging = false
    self.markDirty()

  proc zoomAt(self: ImageDocumentEditor, factor: float32, mouseRel, avail: nuiMath.Vec2) =
    ## Zoom keeping the image point under `mouseRel` (body-content coords) fixed.
    let center = avail * 0.5'f32
    let old = self.zoom
    if old <= 0:
      return
    let u = (mouseRel - center - self.pan) / old
    self.zoom = min(max(self.zoom * factor, minZoom), maxZoom)
    self.pan = mouseRel - center - u * self.zoom
    self.markDirty()

  proc fromJsonExHook*(t: var ImageDocumentEditor, jsonNode: JsonNodeEx) {.raises: [ValueError].} =
    if getServices().getService(DocumentEditorService).getSome(editors):
      var id = EditorIdNew(0)
      if jsonNode.kind == JInt:
        id = jsonNode.getBiggestInt().EditorIdNew
      elif jsonNode.kind == JObject and jsonNode.hasKey("id"):
        id = jsonNode["id"].getBiggestInt().EditorIdNew
      else:
        raise newException(ValueError, "Invalid editor id: " & $jsonNode)
      if editors.getEditor(id).getSome(editor):
        if editor of ImageDocumentEditor:
          t = editor.ImageDocumentEditor
          return
    raise newException(ValueError, "Invalid editor id: " & $jsonNode)

  proc imageEditorRenderNui(self: ImageDocumentEditor, nui: var UiBuilder) =
    {.cast(gcsafe).}:
      self.resetDirty()
      let doc = self.document
      var panelOptions = ViewPanelOptions()
      if self.renderHeader and self.layout != nil:
        panelOptions = panelOptions.withViewActions(self.layout, self.layout.getViewForEditor(self).get(nil))
      nui.viewPanel("image-root", self.active, self.renderHeader, self.config, panelOptions):
        # Header – mirrors the text editor header (file/dir left, status right)
        let (directory, filename) = if doc != nil: doc.localizedPath.splitPath else: ("", "untitled")
        let leftText = " image - " & filename & " - " & directory & " "
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text(leftText)
        # Spacer pushes right side to the end
        nui.layoutHorizontalReverse:
          discard nui.fillX().fitY()
          var rightText = "-readonly- "
          if doc != nil:
            if doc.requiresLoad or doc.isLoadingAsync:
              rightText.add "loading... "
            elif doc.loadError.len > 0:
              rightText.add "error "
            elif doc.image.uint64 != 0:
              rightText.add $doc.imageWidth & "x" & $doc.imageHeight & " "
              if self.zoom != 1.0:
                rightText.add $round(self.zoom * 100).int & "% "
          nui.node:
            discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text(rightText)
      do:
        # Hover-only header action buttons: fit-to-view and 1:1 original resolution.
        if nui.button("Fit"):
          nui.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.zoomFit())
        if nui.button("1:1"):
          nui.enqueueNextFrame(proc() {.closure, gcsafe, raises: [].} = self.zoomActual())
      do:
        # Clip zoomed/panned image to the body so it can't spill over the header.
        discard nui.maskChildren().scrollable()
        if doc == nil or doc.requiresLoad or doc.isLoadingAsync:
          nui.node:
            discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text("Loading image...")
        elif doc.loadError.len > 0:
          nui.node:
            discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text("Failed to load image: " & doc.loadError)
        elif doc.image.uint64 == 0:
          nui.node:
            discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text("[Image rendering not supported on this platform]")
        else:
          doc.player.markVisible()
          # Fit the image into the body, preserving its aspect ratio. The body
          # size is only known after layout, so on the first frame (or after a
          # resize) request one more frame with the updated size.
          let style = nui.nodeStyle(nui.currentNode)
          let avail = nuiMath.vec2(
            max(0.0'f32, nui.currentNode.size.x - style.paddingX * 2),
            max(0.0'f32, nui.currentNode.size.y - style.paddingY * 2))
          if avail != self.lastBodySize:
            self.lastBodySize = avail
            self.markDirty()
          if avail.x > 0 and avail.y > 0 and doc.imageWidth > 0 and doc.imageHeight > 0:
            let fitScale = min(avail.x / doc.imageWidth.float32, avail.y / doc.imageHeight.float32)
            self.lastFitScale = fitScale

            # Controls: wheel zooms about the mouse, left-drag pans, double-click resets.
            let input = nui.frameCtx.input
            let origin = nui.absoluteNodePos(nui.currentNodeIndex) +
              nuiMath.vec2(style.paddingX, style.paddingY)
            let mouseRel = input.mouse - origin
            let inside = mouseRel.x >= 0 and mouseRel.y >= 0 and
              mouseRel.x <= avail.x and mouseRel.y <= avail.y
            if inside:
              if nui.previousOutput.scrolledId == nui.currentNode.id and input.wheel.y != 0:
                self.zoomAt(pow(zoomStep, input.wheel.y), mouseRel, avail)
              if MouseLeft in input.mousePressed:
                if input.mouseClickCount >= 2:
                  self.resetZoom()
                else:
                  self.dragging = true
              if self.dragging:
                if MouseLeft in input.mouseDown:
                  if input.mouseDelta.x != 0 or input.mouseDelta.y != 0:
                    self.pan = self.pan + input.mouseDelta
                    self.markDirty()
                else:
                  self.dragging = false
            else:
              self.dragging = false

            let scale = fitScale * self.zoom
            let w = max(1.0'f32, doc.imageWidth.float32 * scale)
            let h = max(1.0'f32, doc.imageHeight.float32 * scale)
            nui.node("image-body"):
              discard nui.size(w, h).anchors(0.5, 0.5, 0.5, 0.5).pivot(0.5, 0.5)
                .offsets(self.pan, self.pan).finishAnchors()
              # Commands must live in the frame arena; they are consumed after
              # the whole UI build finished.
              var commands = nui.frame.arena[].allocArray(1, UiRenderCommand)
              commands[0] = UiRenderCommand(
                kind: CmdImage,
                imageId: doc.image,
                pos: nuiMath.vec2(0, 0),
                size: nuiMath.vec2(w, h),
                uv1: nuiMath.vec2(1, 1),
                color: rgba(1, 1, 1, 1),
                samplerMode: TextureSamplerMode.Nearest,
                premultipliedAlpha: doc.imagePremultiplied,
              )
              discard nui.customRenderCommands(commands)

  proc newImageDocumentEditor*(document: ImageDocument, services: Services): ImageDocumentEditor =
    new(result)
    let self = result
    self.init()
    self.namespace = "editor.image"
    self.services = services
    self.editors = services.getServiceChecked(DocumentEditorService)
    self.configService = services.getServiceChecked(ConfigService)
    self.eventBus = services.getServiceChecked(EventService)
    self.layout = services.getService(LayoutService).get(nil)
    self.document = document
    self.currentDocument = document
    self.lastBodySize = nuiMath.vec2(-1, -1)

    self.loadedHandle = document.onDocumentLoaded.subscribe proc(doc: Document) {.gcsafe, raises: [].} =
      self.markDirty()
    self.imageChangedHandle = document.onImageChanged.subscribe proc() {.gcsafe, raises: [].} =
      self.markDirty()

    self.getStateImpl = proc(self: DocumentEditor): JsonNode {.gcsafe, raises: [].} =
      let self = self.ImageDocumentEditor
      %*{"zoom": self.zoom, "pan": [self.pan.x, self.pan.y]}
    self.restoreStateImpl = proc(self: DocumentEditor, state: JsonNode) {.gcsafe, raises: [].} =
      let self = self.ImageDocumentEditor
      if state.kind != JObject:
        return
      try:
        if state.hasKey("zoom"):
          self.zoom = min(max(state["zoom"].jsonTo(float32), minZoom), maxZoom)
        if state.hasKey("pan") and state["pan"].kind == JArray and state["pan"].elems.len == 2:
          self.pan = nuiMath.vec2(state["pan"][0].jsonTo(float32), state["pan"][1].jsonTo(float32))
        self.markDirty()
      except CatchableError:
        discard
    self.handleActionImpl = proc(self: DocumentEditor, action: string, arg: string, record: bool): Option[JsonNode] {.gcsafe, raises: [].} =
      let self = self.ImageDocumentEditor
      case action
      of "reset-zoom":
        self.resetZoom()
      of "zoom-fit":
        self.zoomFit()
      of "zoom-actual":
        self.zoomActual()
      of "zoom-in":
        self.zoomIn()
      of "zoom-out":
        self.zoomOut()
      else:
        return JsonNode.none
      return some(%*{"zoom": self.zoom})
    self.deinitImpl = imageEditorDeinit
    self.renderNuiImpl = proc(self: DocumentEditor, nui: var UiBuilder) {.gcsafe, raises: [].} =
      self.ImageDocumentEditor.imageEditorRenderNui(nui)

    self.editors.registerEditor(self)
    self.config = self.configService.addStore("editor/" & $self.id, &"settings://editor/{self.id}")
    self.eventBus.emit(&"editor/{self.id}/registered", $self.id)

    if document.requiresLoad:
      document.load()

  proc canOpenFile*(self: ImageDocumentFactory, path: string): bool =
    return isImageFile(path)

  proc createDocument*(self: ImageDocumentFactory, services: Services, path: string, load: bool, options: JsonNodeEx = nil, id = Id.none): Document =
    let document = newImageDocument(services, path, load, id)
    if options != nil and options.kind == JObject:
      try:
        if options.hasKey("usage"):
          document.usage = options["usage"].jsonTo(string)
      except CatchableError:
        discard # todo
    return document

  proc canEditDocument*(self: ImageDocumentEditorFactory, document: Document, options: JsonNodeEx = nil): bool =
    return document of ImageDocument

  proc createEditor*(self: ImageDocumentEditorFactory, services: Services, document: Document, options: JsonNodeEx = nil): DocumentEditor =
    let editor = newImageDocumentEditor(document.ImageDocument, services)
    if options != nil and options.kind == JObject:
      try:
        if options.hasKey("usage"):
          editor.usage = options["usage"].jsonTo(string)
      except CatchableError:
        discard # todo
    return editor

  include generated/image_commands

  proc init_module_image*() {.cdecl, exportc, dynlib.} =
    let editors = getServiceChecked(DocumentEditorService)
    log lvlInfo, "Register image editor and document factories"
    # The text document factory accepts any file, so the image factory needs a
    # higher priority to be preferred for image files (factories are sorted by
    # descending priority in DocumentEditorService).
    editors.addDocumentFactory(ImageDocumentFactory(
      kind: "image",
      priority: 100,
      canOpenFileImpl: proc(self: DocumentFactory, path: string): bool {.gcsafe, raises: [].} = canOpenFile(self.ImageDocumentFactory, path),
      createDocumentImpl: proc(self: DocumentFactory, services: Services, path: string, load: bool, options: JsonNodeEx = nil, id = Id.none): Document {.gcsafe, raises: [].} = createDocument(self.ImageDocumentFactory, services, path, load, options, id),
    ))
    editors.addDocumentEditorFactory(ImageDocumentEditorFactory(
      canEditDocumentImpl: proc(self: DocumentEditorFactory, document: Document, options: JsonNodeEx = nil): bool {.gcsafe, raises: [].} = canEditDocument(self.ImageDocumentEditorFactory, document, options),
      createEditorImpl: proc(self: DocumentEditorFactory, services: Services, document: Document, options: JsonNodeEx = nil): DocumentEditor {.gcsafe, raises: [].} = createEditor(self.ImageDocumentEditorFactory, services, document, options),
    ))

    registerCommands(getServiceChecked(CommandService))
    getServiceChecked(EventService).emit("image-factory/registered", "")
