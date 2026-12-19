#use theme command_service session status_line
import platform
import compilation_config

const currentSourcePath2 = currentSourcePath()
include module_base

proc newSdlPlatform*(): Platform {.rtl, raises: [].}

when implModule:
  import std/[options, strformat, strutils, unicode, tables, hashes, os, math, json]
  import session
  import vmath as nevMath except Vec2, vec2, IVec2, ivec2, Vec3, Vec4, Mat4
  import chroma
  from pixie import decodeImage, Image
  import nuigi/core/vecmath as nuiMath
  import misc/[custom_logger, util, event, timer, custom_async, custom_unicode, process_memory]
  from misc/render_command import FontInfo, UINodeFlag, UINodeFlags, contains, `==`
  import app_options, vfs, vfs_service, service, command_service, status_line
  import nimsumtree/arc
  from std/times import now, format, getTime, toUnix
  import ./sdl_capture

  import nuigi/backend/sdl3/sdl3
  import nuigi
  import nuigi/core/[array_view, arena]
  import nuigi/text/fonts
  import nuigi/rendering/mesh
  import nuigi/rendering/render2d
  import nuigi/rendering/sdl3_svg
  import nuigi/widgets, nuigi/widgets/[windows, plot]
  import nuigi/debug/[debug_panel, profiler, profiler_ui, frame_dump]
  import nuigi/styling/theme_editor
  import nuigi/demo/demo_window

  when defined(emscripten):
    proc browserComposeCustomBlendMode(srcColorFactor, dstColorFactor: BlendFactor,
        colorOperation: BlendOperation, srcAlphaFactor, dstAlphaFactor: BlendFactor,
        alphaOperation: BlendOperation): BlendMode {.importc: "SDL_ComposeCustomBlendMode".}

  when defined(windows):
    proc DwmSetWindowAttribute(
      hwnd: pointer,
      attribute: uint32,
      value: pointer,
      valueSize: uint32
    ): int32 {.stdcall, dynlib: "dwmapi", importc.}

    const dwmwaCaptionColor = 35'u32

  include nuigi/util/compat2

  {.push gcsafe.}
  {.push raises: [].}

  logCategory "sdl-platform"

  const PlotHistoryLen = 256
  const defaultAntialiasMeshWidth = 1.0'f32

  type
    SdlInputAccum = object
      frameIndex: uint64
      mouse: nuiMath.Vec2
      mouseDelta: nuiMath.Vec2
      wheel: nuiMath.Vec2
      mouseDown: UiMouseButtons
      mousePressed: UiMouseButtons
      mouseClickCount: uint8
      mouseReleased: UiMouseButtons
      keysDown: UiKeys
      keysPressed: UiKeys
      keysReleased: UiKeys
      keysRepeated: UiKeys
      modsDown: UiModifiers
      textInput: string
      externalDragActive: bool
      externalDropped: bool
      droppedFiles: seq[string]
      droppedTexts: seq[string]

    SdlSettings = object
      msaaSelected*: int
      sampleCount*: GPUSampleCount
      fontSelected*: int
      antialiasMeshWidth*: float32
      renderOnDemand*: bool
      showDemoWindow*: bool
      showDebugPanel*: bool
      showDebugPanel2*: bool
      showThemeEditor*: bool
      showProfiler*: bool

    SdlPlatform* = ref object of Platform
      window: Window
      when defined(emscripten):
        renderer: Renderer
        uiTexture: Texture
        previousUiTexture: Texture
        previousUiReady: bool
        uiTextureWidth, uiTextureHeight: cint
        fontTexture: Texture
        clips: seq[Rect]
      gpu: GPUDevice
      windowClaimed: bool
      render2D: Render2D
      cacheMsaa: Table[uint64, GPUTexture]
      cacheSampleCount: GPUSampleCount
      cacheLcdEnabled: bool
        ## LCD state the widget caches were painted with; a change clears them.
      lastTitleBarColor: uint32
      hasLastTitleBarColor: bool
      running*: bool
      winW*: cint
      winH*: cint
      vsync*: bool
      fontSizeVal*: float
      lineDistanceVal*: float
      lineHeightVal*: float
      charWidthVal*: float
      charGapVal*: float
      fontInfoVal: FontInfo
      currentMouseButtons*: set[MouseButton]

      fontRegular: string
      fontBold: string
      fontItalic: string
      fontBoldItalic: string
      uiFontRegular: string
      uiFontBold: string
      uiFontItalic: string
      uiFontBoldItalic: string
      fallbackFonts*: seq[string]
      fontRegularId: FontId
      fontBoldId: FontId
      fontItalicId: FontId
      fontBoldItalicId: FontId
      uiFontRegularId: FontId
      fontInfoCache: Table[(UINodeFlags, float32), FontInfo]
      typefaces: Table[string, FontId]
      lastFontSize: float

      # Nuigi state – all demo globals moved onto the platform (nui now stored in Platform base)
      nuiInitialized: bool
      fontRender: FontRender
      svgRender: SdlSvgRender
      # Render2D owns the font atlas texture and the main UI frame target
      # (render2D.target); the UI is presented to the swapchain from there.
      debugPanel: DebugPanel
      debugPanel2: DebugPanel
      themeEditor: ThemeEditor
      inputAccum: SdlInputAccum
      deferredEvents: seq[sdl3.Event]
      pendingDropFiles: seq[string] ## Dropped files not yet claimed by a UI drop target.
      hadInput: bool
      redrawingUi: bool
      fps: float
      plotHistory: array[3, array[PlotHistoryLen, float32]]
      plotWrite: int
      plotCount: int
      memoryHistory: array[PlotHistoryLen, float32]
      memoryWrite, memoryCount: int
      memoryTimer: Timer
      memoryTimerStarted, memoryUnavailable: bool
      fpsVal: float
      frameVal: float
      processingVal: float
      settings: SdlSettings
      customMaterial: MaterialId
      # Pending printable key press, mirroring gui_platform.lastEvent.
      # SDL emits KEY_DOWN followed by TEXT_INPUT for printable characters
      # (e.g. '{' via AltGr+7 on German layouts arrives as KEY_DOWN '7'
      # with Ctrl+Alt plus TEXT_INPUT "{"). We defer dispatching printable
      # KEY_DOWN until we know no TEXT_INPUT follows, otherwise the same
      # keystroke would be handled twice (once as Ctrl+Alt+7, once as "{").
      pendingKeyPress: Option[(int64, Modifiers)]

      # Screen capture (see sdl_capture.nim and sdl_platform.commands.lisp)
      pendingScreenshots: seq[string]
      recording: bool
      recordingDir: string
      recordingFrame: int
      recordingTimer: Timer
      recordingMaxSeconds: float
      recordingMaxFrames: int
      recordingDropped: int
      recordingIndex: string
      captureDir: string  ## NEV_SDL_DEBUG_DIR
      captureDebugFrames: bool  ## Write screen.png/layout.txt every frame (NEV_SDL_DEBUG_FRAMES != 0)
      ignoreMouse: bool  ## Drop all mouse events (NEV_SDL_IGNORE_MOUSE=1), e.g. while running scenarios
      captureFrame: int

  # Active platform for callbacks that cannot capture (measureText etc.) – stored as pointer to stay gcsafe
  var gActiveNuiPlatform: SdlPlatform = nil

  proc activePlatform(): SdlPlatform {.inline, gcsafe.} =
    gcsafeb:
      gActiveNuiPlatform

  proc setActivePlatform(self: SdlPlatform) {.inline, gcsafe.} =
    gcsafeb:
      gActiveNuiPlatform = self

  func toUiColor(c: chroma.Color): UiColor =
    rgba(c.r.float32, c.g.float32, c.b.float32, c.a.float32)

  when defined(windows):
    proc updateTitleBarColor(self: SdlPlatform, color: UiColor) {.gcsafe, raises: [].} =
      let r = (max(0.0'f32, min(1.0'f32, color.r)) * 255).uint32
      let g = (max(0.0'f32, min(1.0'f32, color.g)) * 255).uint32
      let b = (max(0.0'f32, min(1.0'f32, color.b)) * 255).uint32
      let colorRef = r or (g shl 8) or (b shl 16)
      if self.hasLastTitleBarColor and self.lastTitleBarColor == colorRef:
        return

      let properties = self.window.getWindowProperties()
      let hwnd = sdl3.getPointerProperty(properties, sdl3.PROP_WINDOW_WIN32_HWND_POINTER, nil)
      if hwnd == nil:
        log lvlWarn, "SDL window does not expose its Win32 HWND; cannot set title bar color"
        self.lastTitleBarColor = colorRef
        self.hasLastTitleBarColor = true
        return

      var value = colorRef
      let result = DwmSetWindowAttribute(hwnd, dwmwaCaptionColor, addr value, sizeof(value).uint32)
      if result < 0:
        log lvlWarn, "DwmSetWindowAttribute failed to set title bar color: HRESULT ", result
      self.lastTitleBarColor = colorRef
      self.hasLastTitleBarColor = true

  # ---------- font helpers (mirrors gui_platform) ----------
  proc getFontIdForFlags(self: SdlPlatform, flags: UINodeFlags): FontId {.gcsafe, raises: [].} =
    if TextItalic in flags and TextBold in flags:
      if self.fontBoldItalicId >= 0: return self.fontBoldItalicId
      if self.fontBoldId >= 0: return self.fontBoldId
      if self.fontItalicId >= 0: return self.fontItalicId
    elif TextItalic in flags:
      if self.fontItalicId >= 0: return self.fontItalicId
    elif TextBold in flags:
      if self.fontBoldId >= 0: return self.fontBoldId
    if self.fontRegularId >= 0: return self.fontRegularId
    return 0

  proc getTextBoundsSdl(self: SdlPlatform, text: string, fontSize: float = -1, flags: UINodeFlags = 0.UINodeFlags): nevMath.Vec2 {.gcsafe, raises: [].} =
    try:
      let size = if fontSize < 0: self.fontSizeVal else: fontSize
      let fid = self.getFontIdForFlags(flags)
      let arr = self.fontRender.arrangeText(text.toOpenArray(0, text.high), size.float32, fid, -1.0'f32)
      return nevMath.vec2(arr.size.x, arr.size.y)
    except:
      return nevMath.vec2(text.len.float32 * 8, 18)

  proc updateCharWidth(self: SdlPlatform) {.gcsafe, raises: [].} =
    try:
      # Mirrors gui_platform.updateCharWidth: measure "#_" repeated
      let bounds = self.getTextBoundsSdl(repeat("#_", 50))
      let boundsSingle = self.getTextBoundsSdl("#_")
      var cw = 8.0
      var gap = 0.0
      var lh = 18.0
      if bounds.x > 0:
        cw = bounds.x / 100.0
        gap = (bounds.x / 100.0) - boundsSingle.x / 2.0
        lh = bounds.y
        if lh <= 0:
          lh = self.fontSizeVal * 1.2
      else:
        # fallback using font metrics directly
        let fid = self.getFontIdForFlags(0.UINodeFlags)
        let arr = self.fontRender.arrangeText("M".toOpenArray(0, 0), self.fontSizeVal.float32, fid, -1.0'f32)
        let ascent = arr.ascent.float
        let descent = arr.descent.float
        lh = max(1.0, (ascent - descent))
        cw = max(4.0, self.fontSizeVal * 0.6)
        gap = 0
      self.charWidthVal = cw
      self.charGapVal = gap
      self.lineHeightVal = lh
    except:
      discard

  proc clearFontCaches(self: SdlPlatform) {.gcsafe, raises: [].} =
    self.fontInfoCache.clear()

  proc syncFontStyles(self: SdlPlatform) {.gcsafe, raises: [].} =
    if not self.nuiInitialized:
      return
    if self.uiFontRegularId >= 0:
      for i in 0 ..< self.nui.themeTextStyles.len:
        if i != UiStyleIndexDefaultMono.int - 1:
          self.nui.themeTextStyles[i].fontId = self.uiFontRegularId
    if self.fontRegularId >= 0:
      self.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontId = self.fontRegularId
    self.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize = self.fontSizeVal.float32

  proc assignFont(self: SdlPlatform, path: string, fid: FontId) {.gcsafe, raises: [].} =
    if path == self.fontRegular: self.fontRegularId = fid
    if path == self.fontBold: self.fontBoldId = fid
    if path == self.fontItalic: self.fontItalicId = fid
    if path == self.fontBoldItalic: self.fontBoldItalicId = fid
    if path == self.uiFontRegular: self.uiFontRegularId = fid
    self.syncFontStyles()

  proc tryAddFontFromPath(self: SdlPlatform, path: string): FontId {.gcsafe, raises: [].} =
    if path.len == 0:
      return -1
    if path in self.typefaces:
      return self.typefaces[path]
    # Try direct filesystem path (for non-VFS paths like C:/WINDOWS/Fonts/...)
    # For app:// paths we need to defer to async VFS path, but try localize fallback
    try:
      if not path.startsWith("app://"):
        if fileExists(path):
          let fid = self.fontRender.addFontFace(path)
          if fid >= 0:
            self.typefaces[path] = fid
            return fid
      else:
        # Try to localize via VFS if already mounted
        if not self.vfs.isNil:
          let local = self.vfs.localize(path)
          if local != path and fileExists(local):
            let fid = self.fontRender.addFontFace(local)
            if fid >= 0:
              self.typefaces[path] = fid
              return fid
          # Also try relative fonts/ fallback (e.g. app://fonts/... -> fonts/...)
          let rel = path.replace("app://", "")
          if fileExists(rel):
            let fid = self.fontRender.addFontFace(rel)
            if fid >= 0:
              self.typefaces[path] = fid
              return fid
          if fileExists("fonts/" & rel.splitPath.tail):
            let fid = self.fontRender.addFontFace("fonts/" & rel.splitPath.tail)
            if fid >= 0:
              self.typefaces[path] = fid
              return fid
    except:
      discard
    return -1

  proc loadFontAsync(self: SdlPlatform, path: string): Future[void] {.async: (raises: []).} =
    if path.len == 0:
      return
    if path in self.typefaces:
      self.assignFont(path, self.typefaces[path])
      return
    try:
      # Prefer VFS read for app:// paths, fallback to sync path
      if path.startsWith("app://"):
        let data = await self.vfs.read(path, {Binary})
        let fid = self.fontRender.addFontFace(path, data)
        if fid >= 0:
          self.typefaces[path] = fid
          self.assignFont(path, fid)
          self.clearFontCaches()
          self.updateCharWidth()
          self.requestedRender = true
          self.redrawEverything = true
          log lvlInfo, &"Loaded VFS font '{path}' -> id {fid}"
        else:
          log lvlError, &"Failed to add VFS font '{path}'"
      else:
        let fid = self.tryAddFontFromPath(path)
        if fid >= 0:
          self.assignFont(path, fid)
          self.clearFontCaches()
          self.updateCharWidth()
          self.requestedRender = true
          self.redrawEverything = true
          log lvlInfo, &"Loaded font '{path}' -> id {fid}"
        else:
          log lvlError, &"Failed to load font '{path}'"
    except CatchableError as e:
      log lvlError, &"Failed to load font '{path}': {e.msg}"
    except:
      log lvlError, &"Failed to load font '{path}': {getCurrentExceptionMsg()}"

  proc getFontInfoImplSdl(self: SdlPlatform, fontSize: float, flags: UINodeFlags): ptr FontInfo {.gcsafe, raises: [].} =
    let key = (flags, fontSize.float32)
    if key in self.fontInfoCache:
      return self.fontInfoCache[key].addr
    # compute metrics for this font size/flags using FontRender
    var lineHeight = 0.0
    var ascent = 0.0
    var scale = 1.0
    var lineGap = self.lineDistanceVal
    try:
      let fid = self.getFontIdForFlags(flags)
      # ensure pixel size is set by arranging a dummy text (triggers ftSetupSize internally)
      let arr = self.fontRender.arrangeText("M".toOpenArray(0, 0), fontSize.float32, fid, -1.0'f32)
      ascent = arr.ascent.float
      let descent = arr.descent.float
      lineHeight = max(1.0, (ascent - descent).float)
      # scale similar to gui: fontSize / typeface.scale ; for SDL we treat scale as 1 and use lineHeight derived from Freetype metrics
      scale = 1.0
    except:
      lineHeight = max(1.0, fontSize * 1.2)
      ascent = fontSize * 0.8
      scale = 1.0
    let capturedFontSize = fontSize
    proc advance(r: Rune): float {.gcsafe, raises: [].} =
      return capturedFontSize * 0.6
    self.fontInfoCache[key] = FontInfo(
      ascent: ascent,
      lineHeight: lineHeight,
      lineGap: lineGap,
      scale: scale,
      advance: advance,
    )
    return self.fontInfoCache[key].addr

  # ---------- helpers for fonts / plot ----------
  proc uiSdlArrangeText(text: openArray[char], fontId: FontId, fontSize: float32, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if activePlatform() != nil:
        return activePlatform().fontRender.arrangeText(text, fontSize, fontId, maxWidth, textFlags)
    var fr: FontRender
    return fr.arrangeText(text, fontSize, fontId, maxWidth)

  proc uiSdlArrangeTextLayout(text: openArray[char], fontId: FontId, fontSize: float32,
      maxWidth: float32, textFlags: UiTextFlags,
      layout: UiTextLayoutOptions): UiTextArrangement {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if activePlatform() != nil:
        return activePlatform().fontRender.arrangeText(text, fontSize, fontId, maxWidth,
          textFlags, layout)
    var fr: FontRender
    return fr.arrangeText(text, fontSize, fontId, maxWidth, textFlags, layout)

  proc uiSdlArrangeStyledText(text: openArray[char], fontId: FontId, fontSize: float32,
      maxWidth: float32, textFlags: UiTextFlags, layout: UiTextLayoutOptions,
      runs: openArray[UiTextStyleRun], sizeScale: float32): UiTextArrangement {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if activePlatform() != nil:
        return activePlatform().fontRender.arrangeStyledText(text, fontSize, fontId, maxWidth,
          textFlags, layout, runs, sizeScale)
    var fr: FontRender
    return fr.arrangeStyledText(text, fontSize, fontId, maxWidth, textFlags, layout, runs, sizeScale)

  proc uiSdlBuildTextMesh(arrangement: UiTextArrangement, pos, screenOffset: nuiMath.Vec2,
      color: UiColor, transform: UiAffine2, mode: UiTextRenderMode, snap: UiTextSnap):
      tuple[data: nil ptr UncheckedArray[UiVertex], count: int, mode: UiTextRenderMode] {.gcsafe, raises: [].} =
    # The requested mode is passed through and the effective mode returned,
    # per the UiBuildTextMeshFn contract. buildTextMesh falls back to Gray for
    # transformed placement, color glyphs, or when LcdSubpixel is disabled;
    # the GPU renderer composites LCD meshes with its LCD blend pipelines.
    {.cast(gcsafe).}:
      if activePlatform() != nil:
        let mesh = activePlatform().fontRender.buildTextMesh(arrangement, pos, screenOffset, color, transform, mode, snap)
        return (cast[nil ptr UncheckedArray[UiVertex]](mesh.data), mesh.count, mesh.mode)
    return (nil, 0, UiTextRenderMode.Gray)

  proc themeEditorListFonts(): seq[(string, UiFontId)] {.raises: [], gcsafe.} =
    gcsafeb:
      if activePlatform() == nil:
        return @[]
      let faces = activePlatform().fontRender.listFontFaces()
      var resultSeq: seq[(string, UiFontId)] = @[]
      resultSeq.setLen(faces.len)
      for i in 0 ..< faces.len:
        resultSeq[i] = (faces[i][0], UiFontId(faces[i][1]))
      return resultSeq

  proc themeEditorResolveFont(name: string): UiFontId {.raises: [], gcsafe.} =
    gcsafeb:
      if activePlatform() == nil:
        return 0'i16
      return max(0'i16, activePlatform().fontRender.findFont(name))

  proc plotHistoryFn(x: float32, userData: int): float32 {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if activePlatform() == nil:
        return 0
      let self = activePlatform()
      let count = if userData == 3: self.memoryCount else: self.plotCount
      let i = clamp(x, 0, count.float32 - 1).int32
      if i < 0 or i >= count:
        return 0.0'f32
      if userData == 3:
        let actualIdx = (self.memoryWrite + (PlotHistoryLen - count) + i) mod PlotHistoryLen
        return self.memoryHistory[actualIdx]
      let actualIdx = (self.plotWrite + (PlotHistoryLen - count) + i) mod PlotHistoryLen
      return self.plotHistory[userData][actualIdx]

  func toUiMouseButton(button: uint8): UiMouseButton =
    case button
    of 1: MouseLeft
    of 2: MouseMiddle
    of 3: MouseRight
    else: MouseLeft

  func toUiModifiers(m: Keymod): UiModifiers =
    let mm = m.uint32
    result = {}
    if (mm and KMOD_SHIFT) != 0: result.incl ModShift
    if (mm and KMOD_CTRL) != 0: result.incl ModControl
    if (mm and KMOD_ALT) != 0: result.incl ModAlt
    if (mm and KMOD_GUI) != 0: result.incl ModSuper

  func toUiKey(key: Keycode): tuple[found: bool, uiKey: UiKey] =
    case key
    of uint32(SDLK_A)..uint32(SDLK_Z):
      (true, UiKey(ord(KeyA) + int(key - uint32(SDLK_A))))
    of uint32(SDLK_0)..uint32(SDLK_9):
      (true, UiKey(ord(Key0) + int(key - uint32(SDLK_0))))
    of uint32(SDLK_SPACE): (true, KeySpace)
    of uint32(SDLK_RETURN): (true, KeyEnter)
    of uint32(SDLK_ESCAPE): (true, KeyEscape)
    of uint32(SDLK_BACKSPACE): (true, KeyBackspace)
    of uint32(SDLK_TAB): (true, KeyTab)
    of uint32(SDLK_LEFT): (true, KeyLeft)
    of uint32(SDLK_RIGHT): (true, KeyRight)
    of uint32(SDLK_UP): (true, KeyUp)
    of uint32(SDLK_DOWN): (true, KeyDown)
    of uint32(SDLK_F1)..uint32(SDLK_F12):
      (true, UiKey(ord(KeyF1) + int(key - uint32(SDLK_F1))))
    of uint32(SDLK_DELETE): (true, KeyDelete)
    of uint32(SDLK_HOME): (true, KeyHome)
    of uint32(SDLK_END): (true, KeyEnd)
    of uint32(SDLK_PAGEUP): (true, KeyPageUp)
    of uint32(SDLK_PAGEDOWN): (true, KeyPageDown)
    of uint32(SDLK_LSHIFT): (true, KeyShiftLeft)
    of uint32(SDLK_RSHIFT): (true, KeyShiftRight)
    of uint32(SDLK_LCTRL): (true, KeyControlLeft)
    of uint32(SDLK_RCTRL): (true, KeyControlRight)
    of uint32(SDLK_LALT): (true, KeyAltLeft)
    of uint32(SDLK_RALT): (true, KeyAltRight)
    of uint32(SDLK_LGUI): (true, KeySuperLeft)
    of uint32(SDLK_RGUI): (true, KeySuperRight)
    of uint32(SDLK_CAPSLOCK): (true, KeyCapsLock)
    of uint32(SDLK_SCROLLLOCK): (true, KeyScrollLock)
    of uint32(SDLK_NUMLOCKCLEAR): (true, KeyNumLock)
    of uint32(SDLK_INSERT): (true, KeyInsert)
    of uint32(SDLK_PAUSE): (true, KeyPause)
    of uint32(SDLK_MENU): (true, KeyMenu)
    of uint32(SDLK_SEMICOLON): (true, KeySemicolon)
    of uint32(SDLK_APOSTROPHE): (true, KeyApostrophe)
    of uint32(SDLK_COMMA): (true, KeyComma)
    of uint32(SDLK_MINUS): (true, KeyMinus)
    of uint32(SDLK_PERIOD): (true, KeyPeriod)
    of uint32(SDLK_SLASH): (true, KeySlash)
    of uint32(SDLK_BACKSLASH): (true, KeyBackslash)
    of uint32(SDLK_LEFTBRACKET): (true, KeyLeftBracket)
    of uint32(SDLK_RIGHTBRACKET): (true, KeyRightBracket)
    of uint32(SDLK_GRAVE): (true, KeyGrave)
    of uint32(SDLK_KP_1)..uint32(SDLK_KP_9):
      (true, UiKey(ord(KeyKp1) + int(key - uint32(SDLK_KP_1))))
    of uint32(SDLK_KP_0): (true, KeyKp0)
    of uint32(SDLK_KP_DIVIDE): (true, KeyKpDivide)
    of uint32(SDLK_KP_MULTIPLY): (true, KeyKpMultiply)
    of uint32(SDLK_KP_MINUS): (true, KeyKpSubtract)
    of uint32(SDLK_KP_PLUS): (true, KeyKpAdd)
    of uint32(SDLK_KP_PERIOD): (true, KeyKpDecimal)
    of uint32(SDLK_KP_ENTER): (true, KeyKpEnter)
    else: (false, default(UiKey))

  func toPlatformModifiers(m: Keymod): Modifiers =
    let mm = m.uint32
    result = {}
    if (mm and KMOD_SHIFT) != 0: result.incl Shift
    if (mm and KMOD_CTRL) != 0: result.incl Control
    if (mm and KMOD_ALT) != 0: result.incl Alt
    if (mm and KMOD_GUI) != 0: result.incl Super

  func toPlatformMouseButton(button: uint8): MouseButton =
    case button
    of 1: MouseButton.Left
    of 2: MouseButton.Middle
    of 3: MouseButton.Right
    else: MouseButton.Unknown

  proc sdlKeyToInput(key: Keycode): int64 =
    case key
    of SDLK_RETURN, SDLK_KP_ENTER: INPUT_ENTER.int64
    of SDLK_ESCAPE: INPUT_ESCAPE
    of SDLK_BACKSPACE: INPUT_BACKSPACE
    of SDLK_SPACE: INPUT_SPACE
    of SDLK_DELETE: INPUT_DELETE
    of SDLK_TAB: INPUT_TAB
    of SDLK_LEFT: INPUT_LEFT
    of SDLK_RIGHT: INPUT_RIGHT
    of SDLK_UP: INPUT_UP
    of SDLK_DOWN: INPUT_DOWN
    of SDLK_HOME: INPUT_HOME
    of SDLK_END: INPUT_END
    of SDLK_PAGEUP: INPUT_PAGE_UP
    of SDLK_PAGEDOWN: INPUT_PAGE_DOWN
    of SDLK_F1: INPUT_F1
    of SDLK_F2: INPUT_F1 - 1
    of SDLK_F3: INPUT_F1 - 2
    of SDLK_F4: INPUT_F1 - 3
    of SDLK_F5: INPUT_F1 - 4
    of SDLK_F6: INPUT_F1 - 5
    of SDLK_F7: INPUT_F1 - 6
    of SDLK_F8: INPUT_F1 - 7
    of SDLK_F9: INPUT_F1 - 8
    of SDLK_F10: INPUT_F1 - 9
    of SDLK_F11: INPUT_F1 - 10
    of SDLK_F12: INPUT_F1 - 11
    of SDLK_A..SDLK_Z: int64(ord('a') + int(key - SDLK_A))
    of SDLK_0..SDLK_9: int64(ord('0') + int(key - SDLK_0))
    of SDLK_KP_0: int64(ord('0'))
    of SDLK_KP_1..SDLK_KP_9: int64(ord('1') + int(key - SDLK_KP_1))
    of SDLK_KP_DIVIDE: int64(ord('/'))
    of SDLK_KP_MULTIPLY: int64(ord('*'))
    of SDLK_KP_MINUS: int64(ord('-'))
    of SDLK_KP_PLUS: int64(ord('+'))
    of SDLK_KP_PERIOD: int64(ord('.'))
    of SDLK_GRAVE: int64(ord('`'))
    of SDLK_MINUS: int64(ord('-'))
    of SDLK_EQUALS: int64(ord('='))
    of SDLK_LEFTBRACKET: int64(ord('['))
    of SDLK_RIGHTBRACKET: int64(ord(']'))
    of SDLK_BACKSLASH: int64(ord('\\'))
    of SDLK_SEMICOLON: int64(ord(';'))
    of SDLK_APOSTROPHE: int64(ord('\''))
    of SDLK_COMMA: int64(ord(','))
    of SDLK_PERIOD: int64(ord('.'))
    of SDLK_SLASH: int64(ord('/'))
    else: 0

  proc getStatisticsStringSdlPlatform(self: SdlPlatform): string =
    result = &"Window: {self.winW}x{self.winH}\n"
    result.add &"VSync: {self.vsync}\n"
    result.add &"Nui nodes: {self.nui.frame.nodes.len}\n"

  proc sizeSdlPlatform(self: SdlPlatform): nevMath.Vec2 =
    try:
      if self.window != nil:
        var w, h: cint = 0
        discard sdl3.getWindowSize(self.window, w, h)
        if w > 0 and h > 0:
          self.winW = w
          self.winH = h
          return nevMath.vec2(w.float, h.float)
      return nevMath.vec2(self.winW.float, self.winH.float)
    except:
      return nevMath.vec2(self.winW.float, self.winH.float)

  proc sizeChangedSdlPlatform(self: SdlPlatform): bool =
    try:
      if self.window != nil:
        var w, h: cint = 0
        if sdl3.getWindowSize(self.window, w, h) and w > 0 and h > 0:
          return w != self.winW or h != self.winH
      return false
    except:
      return false

  proc requestRenderSdlPlatform(self: SdlPlatform, redrawEverything: bool) =
    self.requestedRender = true
    self.redrawEverything = self.redrawEverything or redrawEverything

  var sdlExposeWatchInstalled {.global.}: bool = false

  proc sdlExposeWatch(userdata: pointer, event: ptr sdl3.Event): bool {.cdecl, gcsafe.} =
    if event == nil:
      return true
    if event[].`type` != sdl3.EVENT_WINDOW_EXPOSED:
      return true
    let self = cast[SdlPlatform](userdata)
    if self == nil or self.window == nil:
      return true
    if sdl3.getWindowFromEvent(event) != self.window:
      return true
    try:
      self.onResize.invoke()
      self.requestRenderSdlPlatform(true)
    except:
      discard
    return true

  # ----- plot helpers on platform -----
  proc sampleMemory(self: SdlPlatform) =
    if self.memoryTimerStarted and self.memoryTimer.elapsed.ms < 1000:
      return
    self.memoryTimer = startTimer()
    self.memoryTimerStarted = true
    let bytes = processMemoryBytes()
    if bytes < 0:
      if not self.memoryUnavailable:
        log lvlWarn, "Memory usage measurement is unavailable"
      self.memoryUnavailable = true
      return
    self.memoryUnavailable = false
    self.memoryHistory[self.memoryWrite] = bytes.float32 / (1024.0'f32 * 1024.0'f32)
    self.memoryWrite = (self.memoryWrite + 1) mod PlotHistoryLen
    self.memoryCount = min(self.memoryCount + 1, PlotHistoryLen)

  proc plotMetricMax(self: SdlPlatform, metric: int): float32 =
    result = 1.0'f32
    if metric == 3:
      for i in 0 ..< self.memoryCount:
        result = max(result, self.memoryHistory[i])
      return
    for i in 0 ..< self.plotCount:
      let idx = (self.plotWrite + (PlotHistoryLen - self.plotCount) + i) mod PlotHistoryLen
      result = max(result, self.plotHistory[metric][idx])

  proc plotMetricAvg(self: SdlPlatform, metric: int, samples = 10): float32 =
    let n = min(samples, self.plotCount)
    if n == 0:
      return 0.0'f32
    var sum = 0.0'f32
    for i in 0 ..< n:
      let idx = (self.plotWrite - 1 - i + PlotHistoryLen) mod PlotHistoryLen
      sum += self.plotHistory[metric][idx]
    return sum / n.float32

  proc pushPlotHistory(self: SdlPlatform) =
    self.plotHistory[0][self.plotWrite] = self.fpsVal.float32
    self.plotHistory[1][self.plotWrite] = self.frameVal.float32
    self.plotHistory[2][self.plotWrite] = self.processingVal.float32
    self.plotWrite = (self.plotWrite + 1) mod PlotHistoryLen
    if self.plotCount < PlotHistoryLen:
      self.plotCount += 1

  proc finishFrameMetrics(self: SdlPlatform, frameTimeMs, processingTimeMs: float) =
    if frameTimeMs > 0:
      self.fps = mix(self.fps, 1000.0 / frameTimeMs, 0.5)
    self.fpsVal = self.fps
    self.frameVal = frameTimeMs
    self.processingVal = processingTimeMs
    self.pushPlotHistory()

  # ----- GPU helpers -----
  func toFColor(c: UiColor): FColor =
    FColor(r: c.r, g: c.g, b: c.b, a: c.a)

  func toRender2DSampler(mode: TextureSamplerMode): Render2DSamplerMode =
    if mode == TextureSamplerMode.Linear: Render2DSamplerMode.Linear
    else: Render2DSamplerMode.Nearest

  proc findShaderDirectory(): string {.gcsafe, raises: [].} =
    ## Render2D loads its compiled basic shaders from this directory. Prefer
    ## assets next to the executable, then the working directory, then the
    ## repository checkout (tests run from the repo root).
    let fileName = extractFilename(basicVertShaderPath)
    let exeDir = getAppRootDir() / "assets"
    if fileExists(exeDir / fileName):
      return exeDir
    try:
      let cwdDir = getCurrentDir() / "assets"
      if fileExists(cwdDir / fileName):
        return cwdDir
    except CatchableError:
      discard
    currentSourcePath2.parentDir.parentDir.parentDir / "assets"

  proc drawUiVertices(self: SdlPlatform, vertices: ptr UncheckedArray[UiVertex],
      count: int, image = UiImageId(0), mode = TextureSamplerMode.Linear,
      materialId: MaterialId = 0,
      materialUniform: ArrayView[uint8] = default(ArrayView[uint8]),
      premultipliedAlpha = false,
      textMode: UiTextRenderMode = UiTextRenderMode.Gray,
      blendConstant: FColor = FColor()): bool {.gcsafe, raises: [].} =
    if count <= 0:
      return false
    when defined(emscripten):
      let texture = case image.uint64
        of 1: self.fontTexture
        of 2: (if self.previousUiReady: self.previousUiTexture else: nil)
        else: cast[Texture](image.uint64 and not (3'u64 shl 62))
      if image.uint64 == 1 and self.fontRender.fontAtlasDirty and texture != nil:
        if not updateTexture(texture, nil, self.fontRender.fontAtlasPixels[0].addr,
            (self.fontRender.fontAtlasWidth * 4).cint):
          log lvlError, "Failed to upload font atlas: ", sdl3.getError()
          return false
        self.fontRender.clearFontAtlasDirty()
      if texture != nil:
        let blend = if premultipliedAlpha:
          browserComposeCustomBlendMode(BLENDFACTOR_ONE, BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            BLENDOPERATION_ADD, BLENDFACTOR_ONE, BLENDFACTOR_ONE_MINUS_SRC_ALPHA, BLENDOPERATION_ADD)
        else: BLENDMODE_BLEND
        if not texture.setTextureBlendMode(blend):
          log lvlError, "Failed to set texture blend mode: ", sdl3.getError()
          return false
        let scale = if mode == TextureSamplerMode.Linear: SCALEMODE_LINEAR else: SCALEMODE_NEAREST
        if not texture.setTextureScaleMode(scale):
          log lvlError, "Failed to set texture scale mode: ", sdl3.getError()
          return false
      let stride = sizeof(UiVertex).cint
      result = self.renderer.renderGeometryRaw(texture, cast[ptr cfloat](vertices), stride,
        cast[ptr FColor](cast[uint](vertices) + 16), stride,
        cast[ptr cfloat](cast[uint](vertices) + 8), stride, count.cint, nil, 0, 0)
      if not result:
        log lvlError, "Failed to draw SDL geometry: ", sdl3.getError()
    else:
      self.render2D.drawVertices(cast[ptr UncheckedArray[Render2DVertex]](vertices)
        .toOpenArray(0, count - 1), cast[GPUTexture](image), toRender2DSampler(mode),
        materialId, materialUniform, premultipliedAlpha, textMode, blendConstant)

  when defined(emscripten):
    proc syncBrowserFontAtlas(self: SdlPlatform) {.raises: [IOError].} =
      if self.fontTexture == nil:
        self.fontTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32, TEXTUREACCESS_STATIC,
          self.fontRender.fontAtlasWidth.cint, self.fontRender.fontAtlasHeight.cint)
        if self.fontTexture == nil:
          raise newException(IOError, "Failed to create font atlas texture: " & $sdl3.getError())
      if self.fontRender.fontAtlasDirty:
        if not updateTexture(self.fontTexture, nil, self.fontRender.fontAtlasPixels[0].addr,
            (self.fontRender.fontAtlasWidth * 4).cint):
          raise newException(IOError, "Failed to upload font atlas: " & $sdl3.getError())
        self.fontRender.clearFontAtlasDirty()

  proc drawQuad(self: SdlPlatform, transform: UiAffine2, pos, size: nuiMath.Vec2,
      color: UiColor, image = UiImageId(0), uv0 = nuiMath.vec2(0, 0),
      uv1 = nuiMath.vec2(1, 1), mode = TextureSamplerMode.Linear,
      premultipliedAlpha = false) {.gcsafe, raises: [].} =
    if size.x <= 0 or size.y <= 0:
      return
    let points = [pos, pos + nuiMath.vec2(size.x, 0), pos + size, pos + nuiMath.vec2(0, size.y)]
    let uvs = [uv0, nuiMath.vec2(uv1.x, uv0.y), uv1, nuiMath.vec2(uv0.x, uv1.y)]
    const indices = [0, 1, 2, 0, 2, 3]
    var vertices = default(array[6, UiVertex])
    for i, index in indices:
      vertices[i] = UiVertex(pos: transform.transformPoint2(points[index]),
        uv: uvs[index], color: color)
    discard self.drawUiVertices(cast[ptr UncheckedArray[UiVertex]](vertices[0].addr),
      6, image, mode, premultipliedAlpha = premultipliedAlpha)

  proc readUiSurface(self: SdlPlatform): ptr Surface {.gcsafe, raises: [].} =
    ## Read the rendered UI frame (render2D.target) back into a BGRA32 surface
    ## for the capture workers. Blocks until the copy fence completes.
    when defined(emscripten):
      if self.renderer == nil or self.uiTexture == nil:
        return nil
      return self.renderer.renderReadPixels(nil)
    if self.gpu == nil or self.render2D.target == nil or
        self.render2D.targetWidth == 0 or self.render2D.targetHeight == 0:
      return nil
    let w = self.render2D.targetWidth
    let h = self.render2D.targetHeight
    let byteCount = w * h * 4
    var transferInfo = GPUTransferBufferCreateInfo(
      usage: GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, size: byteCount, props: 0)
    let transfer = createGPUTransferBuffer(self.gpu, transferInfo.addr)
    if transfer == nil:
      log lvlError, "Failed to create capture transfer buffer: ", sdl3.getError()
      return nil
    let cmd = acquireGPUCommandBuffer(self.gpu)
    if cmd == nil:
      releaseGPUTransferBuffer(self.gpu, transfer)
      return nil
    let copyPass = beginGPUCopyPass(cmd)
    if copyPass == nil:
      discard cancelGPUCommandBuffer(cmd)
      releaseGPUTransferBuffer(self.gpu, transfer)
      return nil
    var src = GPUTextureRegion(texture: self.render2D.target,
      mip_level: 0, layer: 0, x: 0, y: 0, z: 0, w: w, h: h, d: 1)
    var dst = GPUTextureTransferInfo(transfer_buffer: transfer, offset: 0,
      pixels_per_row: w, rows_per_layer: h)
    downloadFromGPUTexture(copyPass, src.addr, dst.addr)
    endGPUCopyPass(copyPass)
    let fence = submitGPUCommandBufferAndAcquireFence(cmd)
    if fence == nil:
      releaseGPUTransferBuffer(self.gpu, transfer)
      return nil
    discard waitForGPUFences(self.gpu, true, fence.addr, 1)
    releaseGPUFence(self.gpu, fence)
    let mapped = cast[ptr UncheckedArray[uint8]](mapGPUTransferBuffer(self.gpu, transfer, false))
    if mapped != nil:
      result = createSurface(w.cint, h.cint, PIXELFORMAT_BGRA32)
      if result != nil:
        for row in 0 ..< h.int:
          copyMem(result.pixels[row * result.pitch].addr, mapped[row * w.int * 4].addr, w.int * 4)
      unmapGPUTransferBuffer(self.gpu, transfer)
    releaseGPUTransferBuffer(self.gpu, transfer)

  # ----- nui init -----
  proc createNuiCacheTexture(context: pointer, width, height: int): UiImageId
      {.nimcall, gcsafe, raises: [].} =
    let self = cast[SdlPlatform](context)
    when defined(emscripten):
      let browserTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
        TEXTUREACCESS_TARGET, width.cint, height.cint)
      if browserTexture == nil:
        log lvlError, "Failed to create SDL widget cache texture: ", sdl3.getError()
        return UiImageId(0)
      return UiImageId(cast[uint64](browserTexture) or (1'u64 shl 62))
    var info = GPUTextureCreateInfo(`type`: GPU_TEXTURETYPE_2D,
      format: self.render2D.pipelineFormat,
      usage: (GPU_TEXTUREUSAGE_COLOR_TARGET or GPU_TEXTUREUSAGE_SAMPLER).uint32,
      width: width.uint32, height: height.uint32, layer_count_or_depth: 1,
      num_levels: 1, sample_count: GPU_SAMPLECOUNT_1)
    let texture = createGPUTexture(self.gpu, info.addr)
    if texture == nil:
      log lvlError, "Failed to create SDL widget cache texture: ", sdl3.getError()
      return UiImageId(0)
    result = cast[UiImageId](texture)
    if self.settings.sampleCount != GPU_SAMPLECOUNT_1:
      info.usage = GPU_TEXTUREUSAGE_COLOR_TARGET.uint32
      info.sample_count = self.settings.sampleCount
      let msaa = createGPUTexture(self.gpu, info.addr)
      if msaa == nil:
        releaseGPUTexture(self.gpu, texture)
        log lvlError, "Failed to create SDL widget cache MSAA texture: ", sdl3.getError()
        return UiImageId(0)
      self.cacheMsaa[result.uint64] = msaa

  proc freeNuiCacheTexture(context: pointer, image: UiImageId)
      {.nimcall, gcsafe, raises: [].} =
    let self = cast[SdlPlatform](context)
    when defined(emscripten):
      if self.renderer != nil:
        destroyTexture(cast[Texture](image.uint64 and not (3'u64 shl 62)))
      return
    if self.gpu == nil:
      return
    if self.cacheMsaa.hasKey(image.uint64):
      releaseGPUTexture(self.gpu, self.cacheMsaa.getOrQuit(image.uint64))
      self.cacheMsaa.del(image.uint64)
    releaseGPUTexture(self.gpu, cast[GPUTexture](image))

  proc ensureNuiInitialized(self: SdlPlatform) {.raises: [Exception].} =
    if self.nuiInitialized:
      return
    setActivePlatform(self)
    proc openUrl(url: string): bool {.nimcall, raises: [].} =
      var urlCopy = url
      openURL(toCString(urlCopy))
    proc readClipboard(): string {.nimcall, raises: [].} =
      result = ""
      let clipboardText = sdl3.getClipboardText()
      if clipboardText != nil:
        result = $clipboardText
        sdl3.sdlFree(clipboardText)
    proc writeClipboard(text: string): bool {.nimcall, raises: [].} =
      var textCopy = text
      sdl3.setClipboardText(toCString(textCopy))

    self.nui = newBuilder(uiSdlArrangeText, uiSdlBuildTextMesh,
      antialiasMeshWidth = self.settings.antialiasMeshWidth)
    # The SDL GPU renderer expresses the per-channel LCD composite through
    # dedicated blend pipelines, so LCD text is enabled with the font flag.
    self.cacheLcdEnabled = FontRenderFlag.LcdSubpixel in self.fontRender.flags
    self.nui.textLcdEnabled = self.cacheLcdEnabled
    self.nui.measureTextLayout = uiSdlArrangeTextLayout
    self.nui.measureStyledText = uiSdlArrangeStyledText
    self.nui.openUrlFn = openUrl
    self.nui.readClipboardFn = readClipboard
    self.nui.writeClipboardFn = writeClipboard
    self.nui.createCacheTextureFn = createNuiCacheTexture
    self.nui.freeCacheTextureFn = freeNuiCacheTexture
    self.nui.cacheTextureUserData = cast[pointer](self)
    when defined(emscripten):
      self.svgRender.init(self.renderer)
    else:
      self.svgRender.init(self.gpu)
    self.svgRender.install(self.nui)
    self.nuiInitialized = true
    self.syncFontStyles()
    self.themeEditor.listFonts = themeEditorListFonts
    self.themeEditor.resolveFont = themeEditorResolveFont

  proc syncSdlTextInput(self: SdlPlatform) {.raises: [Exception].} =
    prof("syncSdlTextInput")
    if self.nui.textInputRequest.active:
      if not self.window.textInputActive():
        discard self.window.startTextInput()
      var rect = sdl3.Rect(
        x: floor(self.nui.textInputRequest.rectPos.x).cint,
        y: floor(self.nui.textInputRequest.rectPos.y).cint,
        w: max(1.0'f32, ceil(self.nui.textInputRequest.rectSize.x)).cint,
        h: max(1.0'f32, ceil(self.nui.textInputRequest.rectSize.y)).cint,
      )
      discard self.window.setTextInputArea(rect.addr,
        max(0.0'f32, round(self.nui.textInputRequest.cursorOffset)).cint)
    else:
      # Keep SDL text input enabled even when no nuigi widget requests it,
      # so text editors (which render text themselves and never set
      # textInputRequest) still receive EVENT_TEXT_INPUT for layout-dependent
      # characters like '{', '}', '@' (e.g. AltGr combos). This mirrors
      # gui_platform where runeInputEnabled is always true.
      if not self.window.textInputActive():
        discard self.window.startTextInput()

  # The font atlas texture is owned by Render2D: it uploads dirty regions in
  # flush (uploadFontAtlasGPU) and handles atlas resets/growth in endRender
  # (resetFontAtlasAfterFrame).

  proc beginNuiInputFrame(self: SdlPlatform) =
    self.inputAccum.frameIndex += 1
    self.inputAccum.mousePressed = {}
    self.inputAccum.mouseClickCount = 0
    self.inputAccum.mouseReleased = {}
    self.inputAccum.mouseDelta = nuiMath.vec2(0, 0)
    self.inputAccum.wheel = nuiMath.vec2(0, 0)
    self.inputAccum.keysPressed = {}
    self.inputAccum.keysReleased = {}
    self.inputAccum.keysRepeated = {}
    self.inputAccum.textInput.setLen(0)
    if self.inputAccum.externalDropped:
      self.inputAccum.externalDropped = false
      self.inputAccum.droppedFiles.setLen(0)
      self.inputAccum.droppedTexts.setLen(0)
    self.hadInput = false

  proc makeInputSnapshot(self: SdlPlatform): UiInputSnapshot =
    result = UiInputSnapshot(
      frameIndex: self.inputAccum.frameIndex,
      mouse: self.inputAccum.mouse,
      mouseDelta: self.inputAccum.mouseDelta,
      wheel: self.inputAccum.wheel,
      mouseDown: self.inputAccum.mouseDown,
      mousePressed: self.inputAccum.mousePressed,
      mouseClickCount: self.inputAccum.mouseClickCount,
      mouseReleased: self.inputAccum.mouseReleased,
      keysDown: self.inputAccum.keysDown,
      keysPressed: self.inputAccum.keysPressed,
      keysReleased: self.inputAccum.keysReleased,
      keysRepeated: self.inputAccum.keysRepeated,
      modsDown: self.inputAccum.modsDown,
      textInput: self.inputAccum.textInput,
      externalDragActive: self.inputAccum.externalDragActive,
      externalDropped: self.inputAccum.externalDropped,
      droppedFiles: self.inputAccum.droppedFiles,
      droppedTexts: self.inputAccum.droppedTexts,
    )

  proc accumulateNuiInput(self: SdlPlatform, ev: var sdl3.Event) =
    case ev.`type`
    of EVENT_MOUSE_MOTION:
      self.inputAccum.mouse = nuiMath.vec2(ev.motion.x, ev.motion.y)
      self.inputAccum.mouseDelta.x += ev.motion.xrel
      self.inputAccum.mouseDelta.y += ev.motion.yrel
      if self.hadInput or not self.settings.renderOnDemand or self.inputAccum.mouseDown != {} or
          self.nui.mouseMoveNeedsRender(self.inputAccum.mouse):
        self.hadInput = true
    of EVENT_MOUSE_BUTTON_DOWN:
      let mb = toUiMouseButton(ev.button.button)
      self.inputAccum.mouseDown.incl mb
      self.inputAccum.mousePressed.incl mb
      if mb == MouseLeft:
        self.inputAccum.mouseClickCount = ev.button.clicks
      self.inputAccum.mouse = nuiMath.vec2(ev.button.x, ev.button.y)
      self.hadInput = true
    of EVENT_MOUSE_BUTTON_UP:
      let mb = toUiMouseButton(ev.button.button)
      self.inputAccum.mouseDown.excl mb
      self.inputAccum.mouseReleased.incl mb
      self.inputAccum.mouse = nuiMath.vec2(ev.button.x, ev.button.y)
      self.hadInput = true
    of EVENT_MOUSE_WHEEL:
      self.inputAccum.wheel.x += ev.wheel.x
      self.inputAccum.wheel.y += ev.wheel.y
      self.hadInput = true
    of EVENT_KEY_DOWN:
      let (found, uk) = ev.key.key.toUiKey()
      if found:
        self.inputAccum.keysDown.incl uk
        if ev.key.repeat:
          self.inputAccum.keysRepeated.incl uk
        else:
          self.inputAccum.keysPressed.incl uk
        self.inputAccum.modsDown = toUiModifiers(ev.key.`mod`)
        self.hadInput = true
    of EVENT_KEY_UP:
      let (found, uk) = ev.key.key.toUiKey()
      if found:
        self.inputAccum.keysDown.excl uk
        self.inputAccum.keysReleased.incl uk
      self.inputAccum.modsDown = toUiModifiers(ev.key.`mod`)
      self.hadInput = true
    of EVENT_TEXT_INPUT:
      if ev.text.text != nil:
        self.inputAccum.textInput.add($ev.text.text)
        self.hadInput = true
    of EVENT_DROP_BEGIN:
      self.inputAccum.externalDragActive = true
      self.inputAccum.externalDropped = false
      self.inputAccum.droppedFiles.setLen(0)
      self.inputAccum.droppedTexts.setLen(0)
      self.hadInput = true
    of EVENT_DROP_POSITION:
      self.inputAccum.externalDragActive = true
      let pos = nuiMath.vec2(ev.drop.x, ev.drop.y)
      self.inputAccum.mouseDelta.x += pos.x - self.inputAccum.mouse.x
      self.inputAccum.mouseDelta.y += pos.y - self.inputAccum.mouse.y
      self.inputAccum.mouse = pos
      self.hadInput = true
    of EVENT_DROP_FILE:
      if ev.drop.data != nil:
        self.inputAccum.droppedFiles.add($ev.drop.data)
      self.hadInput = true
    of EVENT_DROP_TEXT:
      if ev.drop.data != nil:
        self.inputAccum.droppedTexts.add($ev.drop.data)
      self.hadInput = true
    of EVENT_DROP_COMPLETE:
      self.inputAccum.externalDragActive = false
      self.inputAccum.externalDropped =
        self.inputAccum.droppedFiles.len > 0 or self.inputAccum.droppedTexts.len > 0
      if self.inputAccum.externalDropped:
        self.pendingDropFiles.add self.inputAccum.droppedFiles
      self.hadInput = true
    else:
      discard

  proc conflictsWithFrame(input: SdlInputAccum, ev: sdl3.Event): bool =
    case ev.`type`
    of EVENT_KEY_DOWN, EVENT_KEY_UP:
      let (found, key) = ev.key.key.toUiKey()
      if not found: return false
      if ev.`type` == EVENT_KEY_DOWN:
        if ev.key.repeat:
          return key in input.keysPressed or key in input.keysReleased
        return key in input.keysPressed or key in input.keysReleased or key in input.keysRepeated
      return key in input.keysPressed
    of EVENT_MOUSE_BUTTON_DOWN, EVENT_MOUSE_BUTTON_UP:
      if ev.button.button notin 1'u8..3'u8: return false
      let button = case ev.button.button
        of 1: MouseLeft
        of 2: MouseMiddle
        else: MouseRight
      if ev.`type` == EVENT_MOUSE_BUTTON_DOWN:
        return button in input.mousePressed or button in input.mouseReleased
      return button in input.mousePressed
    of EVENT_MOUSE_MOTION:
      return input.mousePressed != {} or input.mouseReleased != {}
    else:
      return false

  proc isDeferrable(ev: sdl3.Event): bool =
    case ev.`type`
    of EVENT_KEY_DOWN, EVENT_KEY_UP, EVENT_MOUSE_BUTTON_DOWN, EVENT_MOUSE_BUTTON_UP,
        EVENT_MOUSE_MOTION, EVENT_MOUSE_WHEEL, sdl3.EVENT_WINDOW_FOCUS_LOST:
      true
    else:
      false

  {.pop: raises.}
  {.pop: gcsafe.}
  # ----- settings view content -----
  proc buildSettingsMetricRow(self: SdlPlatform, b: var UiBuilder, prefix: string, metric: int, maxY: float32, precision: int,
      plotSize = nuiMath.vec2(100.0'f32, 40.0'f32)) {.raises: [Exception].} =
    try:
      b.layoutHorizontal:
        discard b.fit().gap(8)
        let count = if metric == 3: self.memoryCount else: self.plotCount
        let display =
          if metric == 3:
            if self.memoryUnavailable or count == 0: prefix & ": unavailable"
            else: prefix & ": " & formatFloat(self.memoryHistory[(self.memoryWrite - 1 + PlotHistoryLen) mod PlotHistoryLen].float64, ffDecimal, precision)
          else:
            prefix & ": " & formatFloat(self.plotMetricAvg(metric, 50).float64, ffDecimal, precision)
        b.node:
          b.debugName("settings-metric-plot")
          discard b.size(plotSize).backgroundColor(b.themeStyle(UiStyleIndexStage)[].fillColor)
          let nodeIdx = b.currentNodeIndex()
          let nodeId = b.currentNode.id
          let nodeAbs = if b.previousNodeIndex(nodeId, nodeIdx) >= 0:
            b.absoluteNodePosPrev(nodeId, nodeIdx)
          else:
            b.absoluteNodePos(nodeIdx)
          let style = b.nodeStyle(b.currentNode)
          let contentPos = nodeAbs + nuiMath.vec2(style.paddingX, style.paddingY)
          let contentSize = plotSize - nuiMath.vec2(style.paddingX * 2.0'f32, style.paddingY * 2.0'f32)
          if contentSize.x > 0 and contentSize.y > 0:
            try:
              var series = array[1, PlotSeries].default
              series[0] = PlotSeries(
                fn: plotHistoryFn,
                userData: metric,
                label: uiString(prefix),
                lineColor: rgba(0.35'f32, 0.55'f32, 0.95'f32, 1.0'f32),
                fillTopColor: rgba(0.35'f32, 0.55'f32, 0.95'f32, 0.25'f32),
                fillBottomColor: rgba(0.0'f32, 0.0'f32, 0.0'f32, 0.0'f32),
              )
              let commands = buildPlotVertices(
                b,
                contentPos,
                contentSize,
                nuiMath.vec2(0.0'f32, max(1, count).float32 - 1.0'f32),
                nuiMath.vec2(0.0'f32, max(maxY, self.plotMetricMax(metric) * 1.1'f32)),
                series.toOpenArray(0, 0),
                resolution = min(count, 100),
                lineThickness = 1.5'f32,
                mousePos = b.frameCtx.input.mouse,
              )
              discard b.customRenderCommands(commands)
            except:
              discard
        b.node:
          discard b.fit().text(display).alignCenter()
    except:
      discard

  proc buildSettingsContent(self: SdlPlatform, b: var UiBuilder) {.raises: [Exception].} =
    block:
      b.scrollBox():
        discard b.sizeToParentX().fitY()
        b.layoutVertical:
          discard b.fillX().fitY().padding(12).gap(12)

          b.node():
            discard b.fillX().fitY().padding(2)
            discard b.backgroundColor(b.themeStyle(UiStyleIndexHeader)[].fillColor)
            discard b.copyTextStyleIndex(UiStyleIndexHeadingText)
            discard b.text("Performance")

          b.layoutVertical:
            discard b.fit().gap(1)
            self.buildSettingsMetricRow(b, "FPS", metric = 0, maxY = 120, precision = 0)
            self.buildSettingsMetricRow(b, "Total frame", metric = 1, maxY = 20, precision = 1)
            self.buildSettingsMetricRow(b, "Processing", metric = 2, maxY = 8, precision = 1)
            when defined(emscripten):
              self.buildSettingsMetricRow(b, "WASM linear memory capacity (MiB)", metric = 3, maxY = 1, precision = 1)
            else:
              self.buildSettingsMetricRow(b, "Resident memory (MiB)", metric = 3, maxY = 1, precision = 1)

          b.node():
            discard b.fillX().fitY().padding(2)
            discard b.backgroundColor(b.themeStyle(UiStyleIndexHeader)[].fillColor)
            discard b.copyTextStyleIndex(UiStyleIndexHeadingText)
            discard b.text("Rendering")

          b.tableLayout([tableColumnFit(), tableColumnFill()], 14, 10):
            discard b.fillX().fitY()
            when not defined(emscripten):
              b.node():
                discard b.fit()
                discard b.copyTextStyleIndex(UiStyleIndexLabelText)
                discard b.text("MSAA Samples")
              if b.dropdown(["1x", "2x", "4x", "8x"], self.settings.msaaSelected):
                self.settings.sampleCount = GPUSampleCount(self.settings.msaaSelected)
                self.requestRender()

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Mesh AA Width")
            var antialias = self.nui.antialiasMeshWidth
            discard b.dragFloat(antialias, defaultAntialiasMeshWidth, 0.0'f32, 4.0'f32)
            self.nui.antialiasMeshWidth = antialias
            self.settings.antialiasMeshWidth = antialias

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Render On Demand")
            discard b.checkbox("", self.settings.renderOnDemand)

            var cachingLabel = noneNodeId()
            b.node():
              cachingLabel = b.currentNode.id
              discard b.fit().textStyleIndex(int(UiStyleIndexLabelText))
                .text("Node Caching")
            if b.checkbox("", self.nui.cachingEnabled, labelledBy = cachingLabel):
              self.requestRender()

            when not defined(emscripten):
              b.node():
                discard b.fit()
                discard b.copyTextStyleIndex(UiStyleIndexLabelText)
                discard b.text("VSync")
              var vsync = self.vsync
              if b.checkbox("", vsync):
                self.setVsync(vsync)

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Profiler Overlay")
            var profilerOn = self.settings.showProfiler
            discard b.checkbox("", profilerOn)
            self.settings.showProfiler = profilerOn
            gShowNuiProfiler = profilerOn

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Demo")
            discard b.checkbox("", self.settings.showDemoWindow)

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Theme Editor")
            var x = self.nui.showThemeEditor
            discard b.checkbox("", x)
            self.nui.showThemeEditor = x
            self.settings.showThemeEditor = x

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Debug Panel")
            x = self.nui.showDebugPanel
            discard b.checkbox("", x)
            self.nui.showDebugPanel = x
            self.settings.showDebugPanel = x

            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Debug Panel 2")
            x = self.nui.showDebugPanel2
            discard b.checkbox("", x)
            self.nui.showDebugPanel2 = x
            self.settings.showDebugPanel2 = x
            self.settings.showProfiler = gShowNuiProfiler

          b.node():
            discard b.fillX().fitY().padding(2)
            discard b.backgroundColor(b.themeStyle(UiStyleIndexHeader)[].fillColor)
            discard b.copyTextStyleIndex(UiStyleIndexHeadingText)
            discard b.text("Text")

          b.tableLayout([tableColumnFit(), tableColumnFill()], 14, 10):
            discard b.fit()
            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Font Hinting")
            if b.dropdown(["Subpixel", "Pixel snapped", "Fractional"], self.settings.fontSelected):
              # Preserve the LCD opt-in; hinting only selects placement modes.
              let lcdFlags = self.fontRender.flags * {FontRenderFlag.LcdSubpixel}
              case self.settings.fontSelected
              of 0: self.fontRender.flags = {FontRenderFlag.SubpixelPhasing, FontRenderFlag.PixelSnapping} + lcdFlags
              of 1: self.fontRender.flags = {FontRenderFlag.PixelSnapping} + lcdFlags
              else: self.fontRender.flags = lcdFlags
              self.requestRender()

            var hintingSelected = self.fontRender.hinting.ord
            b.node():
              discard b.fit()
              discard b.copyTextStyleIndex(UiStyleIndexLabelText)
              discard b.text("Glyph Hinting")
            if b.dropdown(["None", "Light", "Full"], hintingSelected):
              self.fontRender.setHinting(FontHinting(hintingSelected))
              self.clearFontCaches()
              self.nui.clearWidgetCaches()
              self.requestRender()

            when not defined(emscripten):
              b.node():
                discard b.fit()
                discard b.copyTextStyleIndex(UiStyleIndexLabelText)
                discard b.text("LCD Subpixel Text")
              var lcdEnabled = FontRenderFlag.LcdSubpixel in self.fontRender.flags
              if b.checkbox("", lcdEnabled):
                if lcdEnabled:
                  self.fontRender.flags.incl FontRenderFlag.LcdSubpixel
                else:
                  self.fontRender.flags.excl FontRenderFlag.LcdSubpixel
                self.nui.clearWidgetCaches()
                self.requestRender()

  proc buildNuiUi(self: SdlPlatform) {.raises: [Exception].} =
    prof("buildNuiUi")
    var b = self.nui.addr

    if self.settings.showDemoWindow:
      self.nui.window("Demo", 400.0, 100.0, 800.0, 900.0):
        self.nui.buildDemoUi()

    if self.settings.showProfiler:
      self.nui.window("Profiler", 1200.0, 100.0, 700.0, 1000.0):
        self.nui.buildNuiProfiler()
      # keep global in sync for any external profiler code
      gShowNuiProfiler = self.settings.showProfiler

    if self.nui.showThemeEditor:
      var f = self.nui.defaultText.fontSize
      self.nui.defaultText.fontSize = 16
      discard self.nui.themeEditor(self.themeEditor)
      self.nui.defaultText.fontSize = f

    if self.nui.showDebugPanel:
      let viewportW = self.nui.frame.nodes[0].size.x
      let viewportH = self.nui.frame.nodes[0].size.y
      let debugPanelX = viewportW * (if self.nui.showDebugPanel2: 0.4'f32 else: 0.6'f32)
      let debugPanelWidth = viewportW * (if self.nui.showDebugPanel2: 0.3'f32 else: 0.4'f32)
      self.nui.window("Debug Panel", debugPanelX, 0.0'f32, debugPanelWidth, viewportH):
        discard self.nui.debugPanel(self.debugPanel)
        self.nui.flushDeferredNodes()
      if self.nui.showDebugPanel2:
        self.nui.window("Debug Panel 2", viewportW * 0.7'f32, 0.0'f32, viewportW * 0.3'f32, viewportH):
          discard self.nui.debugPanel(self.debugPanel2)

    block:
      self.nui.keepAlive(themeEditorId)
      self.nui.keepAlive("Examples".hashChars.UiNodeId)

  proc beginNuiFrameSdlPlatform(self: SdlPlatform) {.gcsafe, raises: [].} =
    try:
      setActivePlatform(self)
      {.cast(gcsafe).}:
        self.ensureNuiInitialized()
      var outputWidth, outputHeight: cint = 0
      discard self.window.getWindowSize(outputWidth, outputHeight)
      if outputWidth <= 0 or outputHeight <= 0:
        return
      self.nui.antialiasMeshWidth = self.settings.antialiasMeshWidth
      let faces = self.fontRender.listFontFaces()
      self.nui.fonts.clear()
      for (name, id) in faces:
        self.nui.fonts[name] = id
      when defined(emscripten):
        self.nui.fontAtlasImageId = UiImageId(1)
      else:
        self.nui.fontAtlasImageId = cast[UiImageId](self.render2D.fontTexture)
      # Widget caches bake MSAA sample count and text compositing; a changed
      # state invalidates them (mirrors sdl3_app.tick).
      if self.cacheSampleCount != self.settings.sampleCount:
        self.nui.clearWidgetCaches()
        self.cacheSampleCount = self.settings.sampleCount
      let lcdEnabled = FontRenderFlag.LcdSubpixel in self.fontRender.flags
      self.nui.textLcdEnabled = lcdEnabled
      if lcdEnabled != self.cacheLcdEnabled:
        self.nui.clearWidgetCaches()
        self.cacheLcdEnabled = lcdEnabled
      self.fontRender.beginFontRenderFrame()
      {.cast(gcsafe).}:
        discard self.nui.beginUiFrame(outputWidth.float32, outputHeight.float32, self.makeInputSnapshot())

      var base = 0
      self.nui.node("base"):
        discard self.nui.fillX().fillY().noHover()
        base = self.nui.currentNodeIndex
      self.nui.windowSpace()
      self.nui.node("overlays"):
        discard self.nui.fillX().fillY().noHover()
        self.nui.overlays = self.nui.currentNode.id
      discard self.nui.beginAttach(base)
    except:
      discard

  const maxPendingRecordingFrames = 16

  proc captureTimestamp(): string =
    try:
      now().format("yyyyMMdd-HHmmss-fff")
    except CatchableError:
      $getTime().toUnix

  proc stopRecordingImpl(self: SdlPlatform): string =
    if not self.recording:
      return ""
    self.recording = false
    let duration = self.recordingTimer.elapsed.float
    let header = &"# {self.recordingFrame} frames, {self.recordingDropped} dropped, {duration:.3f}s\n# frame seconds file\n"
    try:
      createDir(self.recordingDir)
      writeFile(self.recordingDir / "index.txt", header & self.recordingIndex)
    except CatchableError as e:
      log lvlError, &"Failed to write recording index: {e.msg}"
    log lvlInfo, &"Stopped recording to '{self.recordingDir}': {self.recordingFrame} frames, {self.recordingDropped} dropped, {duration:.3f}s"
    self.recordingIndex = ""
    return self.recordingDir

  proc recordingLimitReached(self: SdlPlatform): bool =
    (self.recordingMaxFrames > 0 and self.recordingFrame >= self.recordingMaxFrames) or
      (self.recordingMaxSeconds > 0 and self.recordingTimer.elapsed.float >= self.recordingMaxSeconds)

  proc wantsCapture(self: SdlPlatform): bool =
    self.pendingScreenshots.len > 0 or self.recording or
      (self.captureDir.len > 0 and self.captureDebugFrames)

  proc captureFrame(self: SdlPlatform) =
    ## Must be called after the UI frame was submitted (renderNui/endRender);
    ## reads render2D.target back through a fenced GPU copy.
    if self.captureDir.len > 0 and not self.captureDebugFrames:
      # Only the frame counter, so tools can wait for frames/idle without the
      # cost of reading back every frame. Not atomic: readers may see an empty file.
      inc self.captureFrame
      try:
        writeFile(self.captureDir / "frame.txt", $self.captureFrame)
      except CatchableError:
        discard

    if not self.wantsCapture():
      return
    if self.recording and self.recordingLimitReached():
      discard self.stopRecordingImpl()
      if not self.wantsCapture():
        return

    prof("captureFrame")
    let surface = self.readUiSurface()
    if surface == nil:
      log lvlError, &"Failed to read back frame for capture: {sdl3.getError()}"
      return

    var consumers = self.pendingScreenshots.len
    if self.recording: inc consumers
    if self.captureDir.len > 0 and self.captureDebugFrames: inc consumers

    # Each consumer takes ownership of a surface; the last one gets the original.
    proc nextSurface(): ptr Surface =
      dec consumers
      if consumers == 0: surface else: duplicateSurface(surface)

    for path in self.pendingScreenshots:
      if enqueueCapture(nextSurface(), path):
        log lvlInfo, &"Saving screenshot to '{path}'"
    self.pendingScreenshots.setLen(0)

    if self.recording:
      let name = &"frame-{self.recordingFrame:06}.png"
      let elapsed = self.recordingTimer.elapsed.float
      if enqueueCapture(nextSurface(), self.recordingDir / name, maxPending = maxPendingRecordingFrames):
        self.recordingIndex.add &"{self.recordingFrame} {elapsed:.4f} {name}\n"
        inc self.recordingFrame
      else:
        inc self.recordingDropped

    if self.captureDir.len > 0 and self.captureDebugFrames:
      inc self.captureFrame
      var layout = ""
      {.cast(gcsafe).}:
        try:
          layout = self.nui.dumpFrameLayout()
        except Exception as e:
          layout = "Failed to dump layout: " & e.msg
      # frame.txt is written last so readers can wait for it to change.
      discard enqueueCapture(nextSurface(), self.captureDir / "screen.png", @[
        (self.captureDir / "layout.txt", layout),
        (self.captureDir / "frame.txt", $self.captureFrame),
      ])

    for error in takeCaptureErrors():
      log lvlError, error

  proc getSdlPlatform(): SdlPlatform {.raises: [ValueError].} =
    let platform = getServiceChecked(PlatformService).platform
    if platform == nil or not (platform of SdlPlatform):
      raise newException(ValueError, "SDL platform is not active")
    return platform.SdlPlatform

  proc sdlScreenshot(self: SdlPlatform, path: string = ""): string =
    let path = if path.len > 0: path else: "screenshots" / &"screenshot-{captureTimestamp()}.png"
    let absPath = try: path.absolutePath except CatchableError: path
    self.pendingScreenshots.add absPath
    self.requestRenderSdlPlatform(true)
    return absPath

  proc sdlStartRecording(self: SdlPlatform, dir: string = "", seconds: float = 0, maxFrames: int = 0): string =
    discard self.stopRecordingImpl()
    let dir = if dir.len > 0: dir else: "screenshots" / &"recording-{captureTimestamp()}"
    self.recordingDir = try: dir.absolutePath except CatchableError: dir
    try:
      createDir(self.recordingDir)
    except CatchableError as e:
      log lvlError, &"Failed to create recording dir '{self.recordingDir}': {e.msg}"
      return ""
    self.recording = true
    self.recordingFrame = 0
    self.recordingDropped = 0
    self.recordingIndex = ""
    self.recordingMaxSeconds = seconds
    self.recordingMaxFrames = maxFrames
    self.recordingTimer = startTimer()
    log lvlInfo, &"Recording frames to '{self.recordingDir}' (seconds: {seconds}, maxFrames: {maxFrames})"
    self.requestRenderSdlPlatform(true)
    return self.recordingDir

  proc sdlStopRecording(self: SdlPlatform): string =
    self.stopRecordingImpl()

  proc configureDebugCapture(self: SdlPlatform) =
    ## NEV_SDL_DEBUG_DIR=<dir> writes screen.png, layout.txt and frame.txt for every
    ## rendered frame and executes the commands in <dir>/commands (one per line).
    ## NEV_SDL_DEBUG_FRAMES=0 only writes frame.txt (used by tools/screenshot_scenarios).
    ## NEV_SDL_IGNORE_MOUSE=1 drops all mouse events so hovering the window can't affect the UI.
    self.ignoreMouse = getEnv("NEV_SDL_IGNORE_MOUSE") == "1"
    let dir = getEnv("NEV_SDL_DEBUG_DIR")
    if dir.len > 0:
      self.captureDebugFrames = getEnv("NEV_SDL_DEBUG_FRAMES", "1") != "0"
      try:
        createDir(dir)
        self.captureDir = dir.absolutePath
        log lvlInfo, "Writing SDL debug captures to ", self.captureDir
      except CatchableError as error:
        log lvlError, "Failed to create SDL debug dir '", dir, "': ", error.msg

  proc runInjectedCommands(self: SdlPlatform) =
    if self.captureDir.len == 0:
      return
    let path = self.captureDir / "commands"
    if not fileExists(path):
      return
    var content = ""
    try:
      content = readFile(path)
      removeFile(path)
    except CatchableError as error:
      log lvlError, "Failed to read injected commands: ", error.msg
      return
    let commands = getServiceChecked(CommandService)
    var results = ""
    for line in content.splitLines:
      let command = line.strip
      if command.len == 0 or command.startsWith("#"):
        continue
      let res = commands.executeCommand(command, record = false)
      results.add command & "\n  -> " & res.get("") & "\n"
    try:
      let resultsPath = self.captureDir / "commands.log"
      let f = open(resultsPath, fmAppend)
      defer: f.close()
      f.write(results)
    except CatchableError as error:
      log lvlError, "Failed to write commands.log: ", error.msg
    self.requestRenderSdlPlatform(true)

  proc renderNui(self: SdlPlatform) {.gcsafe, raises: [Exception].}

  proc endNuiFrameSdlPlatform(self: SdlPlatform) {.gcsafe, raises: [].} =
    try:
      prof("endNuiFrameSdlPlatform")
      {.cast(gcsafe).}:
        self.nui.endAttach() # base
        self.buildNuiUi()
        when defined(windows):
          self.updateTitleBarColor(self.nui.themeStyle(UiStyleIndexWindowTitleBar)[].fillColor)
        self.nui.endUiFrame(buildMeshRenderCommands = true)
        if self.pendingDropFiles.len > 0:
          let files = move(self.pendingDropFiles)
          self.pendingDropFiles = @[]
          if not self.nui.externalDropConsumed:
            for path in files:
              self.onDropFile.invoke((path, ""))
        if self.window == nil or self.redrawingUi:
          return
        when defined(emscripten):
          if self.renderer == nil: return
        else:
          if self.gpu == nil: return

        var outputWidth, outputHeight: cint = 0
        discard self.window.getWindowSize(outputWidth, outputHeight)
        if outputWidth <= 0 or outputHeight <= 0:
          return

        # Render the completed UI frame into Render2D's main target texture;
        # renderSdlPlatform presents that texture to the swapchain.
        when defined(emscripten):
          if self.uiTexture == nil or self.uiTextureWidth != outputWidth or self.uiTextureHeight != outputHeight:
            if self.uiTexture != nil:
              destroyTexture(self.uiTexture)
              self.uiTexture = nil
            if self.previousUiTexture != nil:
              destroyTexture(self.previousUiTexture)
              self.previousUiTexture = nil
            self.previousUiReady = false
            self.uiTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
              TEXTUREACCESS_TARGET, outputWidth, outputHeight)
            if self.uiTexture == nil:
              log lvlError, "Failed to create SDL UI texture: ", sdl3.getError()
              return
            self.previousUiTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
              TEXTUREACCESS_TARGET, outputWidth, outputHeight)
            if self.previousUiTexture == nil:
              log lvlError, "Failed to create previous SDL UI texture: ", sdl3.getError()
              destroyTexture(self.uiTexture)
              self.uiTexture = nil
              return
            self.uiTextureWidth = outputWidth
            self.uiTextureHeight = outputHeight
          else:
            if not self.renderer.setRenderTarget(self.previousUiTexture) or
                not self.uiTexture.setTextureBlendMode(BLENDMODE_NONE) or
                not self.renderer.renderTexture(self.uiTexture, nil, nil):
              log lvlError, "Failed to copy previous SDL UI frame: ", sdl3.getError()
              return
            self.previousUiReady = true
          if not self.renderer.setRenderTarget(self.uiTexture):
            log lvlError, "Failed to bind SDL UI texture: ", sdl3.getError()
            return
        else:
          if not self.render2D.beginRender(nil, outputWidth.uint32, outputHeight.uint32,
              sample_count = self.settings.sampleCount):
            log lvlError, &"Failed to begin SDL GPU UI render: {sdl3.getError()}"
            return

        self.redrawingUi = true
        defer: self.redrawingUi = false

        self.renderNui()
        self.captureFrame()
        self.hadInput = false
    except:
      log lvlError, "Failed to render SDL UI frame: ", getCurrentExceptionMsg()

  proc renderNuiCommands(self: SdlPlatform) {.gcsafe, raises: [Exception].} =
    prof("renderNuiCommands")
    # Translate nuigi render commands into Render2D (SDL GPU) draws, mirroring
    # sdl3_app.renderCommands. Render2D restores the main target itself.
    let frameOut = self.nui.frameOutput
    var transformStack: seq[UiAffine2] = @[identityAffine2()]
    # Parallel render-target stack: the base entry is the main framebuffer;
    # each cache section records whether it asserts opaque LCD text.
    var opaqueLcdTargets = @[false]
    for cmd in frameOut.commands:
      let transform = transformStack[^1]
      case cmd.kind
      of CmdRenderTarget:
        assert transformStack.len == 1,
          "Render target switches require balanced transforms"
        if cmd.imageId.uint64 != 0:
          opaqueLcdTargets.add cmd.opaqueLcd
        elif opaqueLcdTargets.len > 1:
          discard opaqueLcdTargets.pop()
        when defined(emscripten):
          assert self.clips.len == 0, "Render target switches require balanced clips"
          let target = if cmd.imageId.uint64 == 0: self.uiTexture
            else: cast[Texture](cmd.imageId.uint64 and not (3'u64 shl 62))
          if not self.renderer.setRenderTarget(target):
            raise newException(IOError, "Failed to bind widget texture: " & $sdl3.getError())
          if cmd.imageId.uint64 != 0:
            if not self.renderer.setRenderDrawColor(0, 0, 0, 0) or not self.renderer.renderClear():
              raise newException(IOError, "Failed to clear widget texture: " & $sdl3.getError())
        else:
          self.render2D.bindRenderTarget(cast[GPUTexture](cmd.imageId),
            self.cacheMsaa.getOrDefault(cmd.imageId.uint64),
            cmd.size.x.uint32, cmd.size.y.uint32)
      of CmdTransformPush:
        transformStack.add applyNodeRenderTransform(transform, cmd.pivot, cmd.offset, cmd.rotation, cmd.scale)
      of CmdTransformPop:
        if transformStack.len > 1: discard transformStack.pop()
      of CmdRectFill:
        self.drawQuad(transform, cmd.pos, cmd.size, cmd.color)
      of CmdRawVertices:
        if cmd.vertexData != nil and cmd.vertexCount > 0:
          discard self.drawUiVertices(cast[ptr UncheckedArray[UiVertex]](cmd.vertexData),
            cmd.vertexCount, cmd.imageId, cmd.samplerMode, cmd.materialId, cmd.materialUniform,
            cmd.premultipliedAlpha, cmd.textRenderMode, toFColor(cmd.color))
      of CmdRectStroke:
        let thickness = min(max(1.0'f32, cmd.thickness), min(cmd.size.x, cmd.size.y) * 0.5'f32)
        if thickness > 0:
          let innerH = max(0.0'f32, cmd.size.y - thickness * 2.0'f32)
          self.drawQuad(transform, cmd.pos, nuiMath.vec2(cmd.size.x, thickness), cmd.color)
          self.drawQuad(transform, nuiMath.vec2(cmd.pos.x, cmd.pos.y + cmd.size.y - thickness), nuiMath.vec2(cmd.size.x, thickness), cmd.color)
          self.drawQuad(transform, nuiMath.vec2(cmd.pos.x, cmd.pos.y + thickness), nuiMath.vec2(thickness, innerH), cmd.color)
          self.drawQuad(transform, nuiMath.vec2(cmd.pos.x + cmd.size.x - thickness, cmd.pos.y + thickness), nuiMath.vec2(thickness, innerH), cmd.color)
      of CmdText:
        var text: ptr UiNodeText = nil
        if cmd.textIndex > 0 and self.nui.frame.texts[cmd.textIndex - 1].text.len > 0:
          text = self.nui.frame.texts[cmd.textIndex - 1].addr
        if text != nil:
          let arrangement = self.nui.getTextArrangement(text, -1)
          const textTransformEpsilon = 1e-5'f32
          let translationOnly =
            abs(transform.m00 - 1.0'f32) <= textTransformEpsilon and
            abs(transform.m01) <= textTransformEpsilon and
            abs(transform.m10) <= textTransformEpsilon and
            abs(transform.m11 - 1.0'f32) <= textTransformEpsilon
          let screenOffset = if translationOnly: nuiMath.vec2(transform.tx, transform.ty)
            else: nuiMath.vec2(0.0'f32, 0.0'f32)
          var mode = UiTextRenderMode.Gray
          if translationOnly and FontRenderFlag.LcdSubpixel in self.fontRender.flags:
            if opaqueLcdTargets.len > 1:
              if opaqueLcdTargets[^1]:
                mode = UiTextRenderMode.LcdOpaque
            else:
              mode = UiTextRenderMode.Lcd
          let mesh = self.fontRender.buildTextMesh(arrangement[], cmd.pos,
            screenOffset, text.textColor, transform, mode)
          if mesh.count > 0:
            let samplerMode = if mesh.mode == UiTextRenderMode.Gray: cmd.samplerMode
              else: TextureSamplerMode.Nearest
            discard self.drawUiVertices(cast[ptr UncheckedArray[UiVertex]](mesh.data),
              mesh.count, UiImageId(1), samplerMode, textMode = mesh.mode,
              blendConstant = toFColor(text.textColor))
      of CmdClipPush:
        # Round left/top down and right/bottom up independently so fractional
        # node positions do not clip pixel-snapped text (Ubuntu underscores).
        let tr = transformedRectAabb(transform, cmd.pos, cmd.size)
        let left = floor(tr.pos.x)
        let top = floor(tr.pos.y)
        let right = if tr.size.x > 0: ceil(tr.pos.x + tr.size.x) else: left
        let bottom = if tr.size.y > 0: ceil(tr.pos.y + tr.size.y) else: top
        when defined(emscripten):
          var clip = Rect(x: left.cint, y: top.cint,
            w: max(0.0'f32, right - left).cint, h: max(0.0'f32, bottom - top).cint)
          if self.clips.len > 0: clip = intersectRect(self.clips[^1], clip)
          self.clips.add clip
          if not self.renderer.setRenderClipRect(clip):
            raise newException(IOError, "Failed to set UI clip: " & $sdl3.getError())
        else:
          self.render2D.pushClipRect(left.cint, top.cint,
            max(0.0'f32, right - left).cint, max(0.0'f32, bottom - top).cint)
      of CmdClipPop:
        when defined(emscripten):
          if self.clips.len > 0: discard self.clips.pop()
          let ok = if self.clips.len > 0: self.renderer.setRenderClipRect(self.clips[^1])
            else: self.renderer.setRenderClipRect(nil)
          if not ok: raise newException(IOError, "Failed to restore UI clip: " & $sdl3.getError())
        else:
          self.render2D.popClipRect()
      of CmdLine:
        let p0 = transform.transformPoint2(cmd.pos)
        let p1 = transform.transformPoint2(cmd.pos2)
        when defined(emscripten):
          let length = (p1 - p0).length
          if length > 0.0001'f32:
            let normal = nuiMath.vec2(-(p1.y - p0.y), p1.x - p0.x) * (cmd.thickness * 0.5'f32 / length)
            let points = [p0 + normal, p1 + normal, p1 - normal, p0 + normal, p1 - normal, p0 - normal]
            var vertices: array[6, UiVertex]
            for i in 0 ..< 6: vertices[i] = UiVertex(pos: points[i], color: cmd.color)
            discard self.drawUiVertices(cast[ptr UncheckedArray[UiVertex]](vertices[0].addr), 6)
        else:
          discard self.render2D.drawLine(p0, p1, cmd.thickness, toFColor(cmd.color))
      of CmdImage:
        self.drawQuad(transform, cmd.pos, cmd.size, cmd.color, cmd.imageId,
          cmd.uv0, cmd.uv1, cmd.samplerMode, cmd.premultipliedAlpha)
      of CmdCircleFill:
        var vertices = default(array[72, UiVertex])
        for i in 0 ..< 24:
          vertices[i * 3] = UiVertex(pos: transform.transformPoint2(cmd.pos), color: cmd.color)
          for j in 0 .. 1:
            let angle = 2 * PI.float32 * (i + j).float32 / 24
            vertices[i * 3 + j + 1] = UiVertex(pos: transform.transformPoint2(
              cmd.pos + nuiMath.vec2(cos(angle), sin(angle)) * cmd.radius), color: cmd.color)
        discard self.drawUiVertices(cast[ptr UncheckedArray[UiVertex]](vertices[0].addr), 72)
      else: discard

  proc renderNui(self: SdlPlatform) {.gcsafe, raises: [Exception].} =
    prof("renderNui")
    self.syncSdlTextInput()
    when defined(emscripten):
      self.syncBrowserFontAtlas()
      if not self.renderer.setRenderDrawColor(0, 0, 0, 255) or not self.renderer.renderClear():
        raise newException(IOError, "Failed to clear SDL UI texture: " & $sdl3.getError())
      self.renderNuiCommands()
      if self.fontRender.fontAtlasNeedsReset:
        let grow = self.fontRender.fontAtlasNeedsResize and self.fontRender.canGrowFontAtlas()
        if grow and self.fontTexture != nil:
          destroyTexture(self.fontTexture)
          self.fontTexture = nil
        self.fontRender.resetFontAtlas(grow)
        self.requestRenderSdlPlatform(true)
      elif self.fontRender.glyphPackingDeferredCount > 0:
        self.requestRenderSdlPlatform(true)
      return
    self.render2D.clear()
    # Opaque black background, matching the previous SDL render-target clear.
    var background: array[6, Render2DVertex]
    let w = self.render2D.targetWidth.float32
    let h = self.render2D.targetHeight.float32
    background[0] = Render2DVertex(x: 0, y: 0, a: 1)
    background[1] = Render2DVertex(x: w, y: 0, a: 1)
    background[2] = Render2DVertex(x: w, y: h, a: 1)
    background[3] = Render2DVertex(x: 0, y: 0, a: 1)
    background[4] = Render2DVertex(x: w, y: h, a: 1)
    background[5] = Render2DVertex(x: 0, y: h, a: 1)
    discard self.render2D.drawVertices(background)
    self.renderNuiCommands()
    if not self.render2D.endRender():
      raise newException(IOError, "Failed to submit SDL GPU UI render: " & $sdl3.getError())

  proc initSdlPlatform(self: SdlPlatform, options: AppOptions) {.gcsafe, raises: [].} =
    log lvlInfo, "Init SDL platform (nuigi/sdl3)"
    try:
      self.vfs = getServiceChecked(VFSService).vfs

      if not sdl3.init(INIT_VIDEO or INIT_EVENTS):
        log lvlError, &"SDL_Init failed: {sdl3.getError()}"
        quit(1)

      var initialW = 1920.cint
      var initialH = 1080.cint
      let sizeOverride = getEnv("NEV_SDL_WINDOW_SIZE").toLowerAscii.split('x')
      if sizeOverride.len == 2:
        try:
          initialW = sizeOverride[0].strip.parseInt.cint
          initialH = sizeOverride[1].strip.parseInt.cint
        except ValueError:
          log lvlError, "Invalid NEV_SDL_WINDOW_SIZE, expected <width>x<height>"
      self.configureDebugCapture()
      self.winW = initialW
      self.winH = initialH
      self.vsync = true

      self.window = sdl3.createWindow("nev - SDL", initialW, initialH, WINDOW_RESIZABLE)
      if self.window == nil:
        log lvlError, &"SDL_CreateWindow failed: {sdl3.getError()}"
        quit(1)

      # Enable SDL text input from the start so editors receive
      # EVENT_TEXT_INPUT for layout-dependent characters (braces, '@', ...).
      # syncSdlTextInput keeps it enabled; the IME rect is updated there when
      # a nuigi widget requests it.
      try:
        if not self.window.textInputActive():
          discard self.window.startTextInput()
      except:
        discard

      discard setCurrentThreadPriority(THREAD_PRIORITY_TIME_CRITICAL)

      when defined(emscripten):
        self.renderer = createRenderer(self.window, nil)
        if self.renderer == nil:
          log lvlError, &"SDL_CreateRenderer failed: {sdl3.getError()}"
          quit(1)
        if not self.renderer.setRenderDrawBlendMode(BLENDMODE_BLEND):
          log lvlError, &"Failed to enable SDL renderer blending: {sdl3.getError()}"
          quit(1)
        # requestAnimationFrame paces the browser; SDL's simulated VSync busy-waits.
        if not self.renderer.setRenderVSync(0):
          log lvlWarn, &"Failed to disable SDL renderer VSync: {sdl3.getError()}"
      else:
        when defined(linux):
          self.gpu = createGPUDevice(render2DShaderFormat, defined(sdlDebug), "vulkan")
        else:
          self.gpu = createGPUDevice(render2DShaderFormat, defined(sdlDebug), "direct3d12")
        if self.gpu == nil:
          log lvlError, &"SDL_CreateGPUDevice failed: {sdl3.getError()}"
          quit(1)
        if not claimWindowForGPUDevice(self.gpu, self.window):
          log lvlError, &"SDL_ClaimWindowForGPUDevice failed: {sdl3.getError()}"
          quit(1)
        self.windowClaimed = true
        if not setGPUSwapchainParameters(self.gpu, self.window,
            GPU_SWAPCHAINCOMPOSITION_SDR, GPU_PRESENTMODE_VSYNC):
          self.vsync = false
          log lvlWarn, &"Failed to enable SDL GPU VSync: {sdl3.getError()}"

      # Default font config – mirrors gui_platform defaults
      self.fontRegular = "app://fonts/DejaVuSansMono.ttf"
      self.fontBold = "app://fonts/DejaVuSansMono-Bold.ttf"
      self.fontItalic = "app://fonts/DejaVuSansMono-Oblique.ttf"
      self.fontBoldItalic = "app://fonts/DejaVuSansMono-BoldOblique.ttf"
      self.uiFontRegular = "app://fonts/Ubuntu/Ubuntu-Regular.ttf"
      self.uiFontBold = "app://fonts/Ubuntu/Ubuntu-Bold.ttf"
      self.uiFontItalic = "app://fonts/Ubuntu/Ubuntu-Italic.ttf"
      self.uiFontBoldItalic = "app://fonts/Ubuntu/Ubuntu-BoldItalic.ttf"
      self.fontRegularId = -1
      self.fontBoldId = -1
      self.fontItalicId = -1
      self.fontBoldItalicId = -1
      self.uiFontRegularId = -1
      self.fallbackFonts = @[
        # "app://fonts/Noto_Sans_Symbols_2/NotoSansSymbols2-Regular.ttf",
        # "app://fonts/NotoEmoji/NotoEmoji.otf"
      ]
      self.typefaces = initTable[string, FontId]()
      self.fontInfoCache = initTable[(UINodeFlags, float32), FontInfo]()

      self.fontSizeVal = 16
      self.lineDistanceVal = 1
      self.lineHeightVal = 18
      self.charWidthVal = 8
      self.charGapVal = 0
      self.lastFontSize = -1

      # Temporary fallback FontInfo until real metrics are computed
      proc runeAdvanceFallback(r: Rune): float {.gcsafe, raises: [].} = 8.0
      self.fontInfoVal = FontInfo(
        ascent: 14,
        lineHeight: self.lineHeightVal,
        lineGap: self.lineDistanceVal,
        scale: 1.0,
        advance: runeAdvanceFallback,
      )

      self.supportsThinCursor = true
      self.focused = true
      self.running = true

      # Platform-owned settings (no globals)
      self.settings = SdlSettings(
        msaaSelected: 3,
        sampleCount: GPU_SAMPLECOUNT_8,
        fontSelected: 0,
        antialiasMeshWidth: defaultAntialiasMeshWidth,
        renderOnDemand: true,
        showDemoWindow: false,
        showDebugPanel: false,
        showDebugPanel2: false,
        showThemeEditor: false,
        showProfiler: false,
      )
      self.debugPanel = DebugPanel()
      self.debugPanel2 = DebugPanel()
      self.themeEditor = ThemeEditor()
      self.fps = 60.0
      self.cacheSampleCount = self.settings.sampleCount

      when defined(emscripten):
        const fontFlags = {FontRenderFlag.PixelSnapping, FontRenderFlag.SubpixelPhasing}
        if not self.fontRender.init(fontFlags, glyphPackingBudgetNs = 100_000_000'u64):
          log lvlError, "Failed to initialize font renderer"
          quit(1)
      else:
        const fontFlags = {FontRenderFlag.PixelSnapping, FontRenderFlag.SubpixelPhasing, FontRenderFlag.LcdSubpixel}
        discard self.fontRender.init(fontFlags, glyphPackingBudgetNs = 100_000_000'u64)

      when defined(emscripten):
        const browserFont = staticRead("../../fonts/DejaVuSansMono.ttf")
        if self.fontRender.addFontFace("DejaVuSansMono", browserFont) < 0:
          log lvlError, "Failed to load embedded browser font"
          quit(1)
      else:
        {.cast(gcsafe).}:
          if not self.render2D.initRender2D(self.fontRender.addr, self.gpu,
              shaderDirectory = findShaderDirectory()):
            log lvlError, &"Failed to initialize Render2D: {sdl3.getError()}"
            quit(1)

      # Load default/configured fonts (mirrors gui_platform.setFont logic)
      # Use sync path where possible, fallback to async VFS for app:// mounts
      for p in [self.fontRegular, self.fontBold, self.fontItalic, self.fontBoldItalic,
          self.uiFontRegular, self.uiFontBold, self.uiFontItalic, self.uiFontBoldItalic]:
        let fid = self.tryAddFontFromPath(p)
        if fid >= 0:
          self.assignFont(p, fid)
          self.typefaces[p] = fid
        else:
          # Defer to async VFS load – will update metrics when complete
          asyncSpawn self.loadFontAsync(p)
      for p in self.fallbackFonts:
        let fid = self.tryAddFontFromPath(p)
        if fid >= 0:
          self.typefaces[p] = fid
        else:
          asyncSpawn self.loadFontAsync(p)

      when not defined(emscripten):
        discard self.fontRender.addSystemDefaultFonts()

      setActivePlatform(self)
      try:
        self.updateCharWidth()
      except:
        discard

      {.cast(gcsafe).}:
        setActivePlatform(self)
        self.ensureNuiInitialized()
      # Sync theme editor fonts
      self.themeEditor.listFonts = themeEditorListFonts
      self.themeEditor.resolveFont = themeEditorResolveFont
      try:
        self.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize = self.fontSizeVal.float32
      except:
        discard

      if not sdlExposeWatchInstalled:
        discard sdl3.addEventWatch(sdlExposeWatch, cast[pointer](self))
        sdlExposeWatchInstalled = true

      log lvlInfo, &"SDL window created {initialW}x{initialH} with nuigi"

      if options.monitor.getSome(idx):
        log lvlWarn, &"Monitor selection ({idx}) not yet implemented for SDL backend"

    except CatchableError as e:
      log lvlError, &"Failed to create SDL platform: {e.msg}"
      quit(1)
    except:
      log lvlError, &"Failed to create SDL platform: {getCurrentExceptionMsg()}"
      quit(1)

  proc deinitSdlPlatform(self: SdlPlatform) =
    try:
      discard self.stopRecordingImpl()
      stopCaptureWorker()
      for error in takeCaptureErrors():
        log lvlError, error
      if sdlExposeWatchInstalled:
        sdl3.removeEventWatch(sdlExposeWatch, cast[pointer](self))
        sdlExposeWatchInstalled = false
      if self.nuiInitialized:
        # Releases widget cache GPU textures through freeNuiCacheTexture.
        self.nui.clearWidgetCaches()
        self.nui.rasterizeSvgFn = nil
        self.nui.svgUserData = nil
        self.svgRender.deinit()
      self.cacheMsaa.clear()
      when defined(emscripten):
        if self.fontTexture != nil:
          destroyTexture(self.fontTexture)
          self.fontTexture = nil
        if self.uiTexture != nil:
          destroyTexture(self.uiTexture)
          self.uiTexture = nil
        if self.previousUiTexture != nil:
          destroyTexture(self.previousUiTexture)
          self.previousUiTexture = nil
        if self.renderer != nil:
          destroyRenderer(self.renderer)
          self.renderer = nil
      if self.gpu != nil:
        discard waitForGPUIdle(self.gpu)
        self.render2D.deinitRender2D()
        if self.windowClaimed:
          releaseWindowFromGPUDevice(self.gpu, self.window)
          self.windowClaimed = false
        destroyGPUDevice(self.gpu)
        self.gpu = nil
      if self.window != nil:
        sdl3.destroyWindow(self.window)
        self.window = nil
      sdl3.quit()
      if gActiveNuiPlatform == self:
        gActiveNuiPlatform = nil
      log lvlInfo, "SDL platform deinit done"
    except:
      discard

  proc setTitleSdlPlatform(self: SdlPlatform, title: string) =
    try:
      if self.window != nil:
        var t = title
        discard sdl3.setWindowTitle(self.window, t.cstring)
    except:
      discard

  proc dispatchPendingKeyPress(self: SdlPlatform) {.gcsafe, raises: [].} =
    # Flush a deferred printable KEY_DOWN as a real key press.
    # Used when no TEXT_INPUT followed (shortcuts like Ctrl+C, or keys on
    # layouts where SDL produces no text). Mirrors gui_platform flushing
    # lastEvent on the next button press / release / processEvents.
    try:
      if self.pendingKeyPress.getSome(pending):
        self.pendingKeyPress = (int64, Modifiers).none
        self.onKeyPress.invoke((pending[0], pending[1]))
    except:
      discard

  proc processEventsSdlPlatform(self: SdlPlatform): int {.gcsafe, raises: [].} =
    self.eventCounter = 0
    self.sampleMemory()
    try:
      self.runInjectedCommands()
      if self.recording and self.recordingLimitReached():
        discard self.stopRecordingImpl()
      # Reset per-frame input for nuigi
      self.beginNuiInputFrame()
      var ev: sdl3.Event
      var carried = move(self.deferredEvents)
      self.deferredEvents = @[]
      var carriedIndex = 0
      while true:
        let replaying = carriedIndex < carried.len
        if replaying:
          ev = carried[carriedIndex]
          inc carriedIndex
        elif not sdl3.pollEvent(ev):
          break
        if self.ignoreMouse:
          case ev.`type`
          of EVENT_MOUSE_MOTION, EVENT_MOUSE_BUTTON_DOWN, EVENT_MOUSE_BUTTON_UP, EVENT_MOUSE_WHEEL,
              sdl3.EVENT_WINDOW_MOUSE_ENTER, sdl3.EVENT_WINDOW_MOUSE_LEAVE:
            continue
          else:
            discard
        inc self.eventCounter
        if ev.isDeferrable and
            (self.deferredEvents.len > 0 or self.inputAccum.conflictsWithFrame(ev)):
          self.deferredEvents.add(ev)
          # Leave later events in SDL's queue so text stays with its key and
          # SDL-owned text/drop pointers remain valid until they are handled.
          break
        # Feed to nuigi first (handles gamepad + ui input)
        self.accumulateNuiInput(ev)
        case ev.`type`
        of sdl3.EVENT_QUIT:
          self.onCloseRequested.invoke()
        of sdl3.EVENT_WINDOW_CLOSE_REQUESTED:
          when compiles(ev.window.windowID):
            if self.window != nil and ev.window.windowID == sdl3.getWindowID(self.window):
              self.onCloseRequested.invoke()
            elif self.window == nil:
              self.onCloseRequested.invoke()
          else:
            self.onCloseRequested.invoke()
        of sdl3.EVENT_WINDOW_RESIZED, sdl3.EVENT_WINDOW_PIXEL_SIZE_CHANGED,
           sdl3.EVENT_WINDOW_EXPOSED, sdl3.EVENT_WINDOW_SHOWN,
           sdl3.EVENT_WINDOW_DISPLAY_SCALE_CHANGED, sdl3.EVENT_WINDOW_DISPLAY_CHANGED,
           sdl3.EVENT_WINDOW_MAXIMIZED, sdl3.EVENT_WINDOW_RESTORED:
          var w, h: cint = 0
          if self.window != nil:
            discard sdl3.getWindowSize(self.window, w, h)
            if w > 0 and h > 0:
              self.winW = w
              self.winH = h
          self.onResize.invoke()
          self.requestRenderSdlPlatform(true)
        of sdl3.EVENT_WINDOW_FOCUS_GAINED:
          self.focused = true
          self.onFocusChanged.invoke(true)
        of sdl3.EVENT_WINDOW_FOCUS_LOST:
          self.focused = false
          self.currentMouseButtons = {}
          self.setMods({})
          self.pendingKeyPress = (int64, Modifiers).none
          self.onFocusChanged.invoke(false)
        of sdl3.EVENT_MOUSE_MOTION:
          let pos = nevMath.vec2(ev.motion.x.float, ev.motion.y.float)
          let delta = nevMath.vec2(ev.motion.xrel.float, ev.motion.yrel.float)
          self.onMouseMove.invoke((pos, delta, self.currentModifiers, self.currentMouseButtons))
        of sdl3.EVENT_MOUSE_BUTTON_DOWN:
          var button = toPlatformMouseButton(ev.button.button)
          if ev.button.clicks == 2:
            button = MouseButton.DoubleClick
          elif ev.button.clicks == 3:
            button = MouseButton.TripleClick
          if button in {MouseButton.Left, MouseButton.Middle, MouseButton.Right}:
            self.currentMouseButtons.incl button
          elif button in {MouseButton.DoubleClick, MouseButton.TripleClick}:
            # also track as Left for compatibility, but keep distinct button for event
            discard
          let pos = nevMath.vec2(ev.button.x.float, ev.button.y.float)
          self.onMousePress.invoke((button, self.currentModifiers, pos))
        of sdl3.EVENT_MOUSE_BUTTON_UP:
          var button = toPlatformMouseButton(ev.button.button)
          if ev.button.clicks == 2:
            button = MouseButton.DoubleClick
          elif ev.button.clicks == 3:
            button = MouseButton.TripleClick
          if button in {MouseButton.Left, MouseButton.Middle, MouseButton.Right}:
            self.currentMouseButtons.excl button
          let pos = nevMath.vec2(ev.button.x.float, ev.button.y.float)
          # self.onMouseRelease.invoke((button, self.currentModifiers, pos))
        of sdl3.EVENT_MOUSE_WHEEL:
          let pos = nevMath.vec2(ev.wheel.mouse_x.float, ev.wheel.mouse_y.float)
          let scroll = nevMath.vec2(ev.wheel.x.float, ev.wheel.y.float)
          if scroll.x != 0 or scroll.y != 0:
            self.onScroll.invoke((pos, scroll, self.currentModifiers))
        of sdl3.EVENT_KEY_DOWN:
          let mods = toPlatformModifiers(ev.key.`mod`)
          self.setMods(mods)
          let input = sdlKeyToInput(ev.key.key)
          if input != 0:
            if input < 0:
              # Special keys (ENTER, ESCAPE, arrows, F-keys, ...) never
              # produce TEXT_INPUT, so dispatch immediately. Flush any
              # older deferred printable first so ordering stays intact.
              self.dispatchPendingKeyPress()
              self.onKeyPress.invoke((input, mods))
            else:
              # Printable candidate: defer until we know whether TEXT_INPUT
              # follows. If the previous deferred key never got text, it was
              # a shortcut (e.g. Ctrl+C) -> flush it as a key press now.
              self.dispatchPendingKeyPress()
              self.pendingKeyPress = (input, mods).some
        of sdl3.EVENT_KEY_UP:
          let mods = toPlatformModifiers(ev.key.`mod`)
          self.setMods(mods)
          let input = sdlKeyToInput(ev.key.key)
          if input != 0:
            # No TEXT_INPUT followed the deferred KEY_DOWN, so this was a
            # shortcut or otherwise non-textual key -> emit the press now
            # (mirrors gui_platform emitting lastEvent on button release),
            # then emit the release itself.
            self.dispatchPendingKeyPress()
            self.onKeyRelease.invoke((input, mods))
        of sdl3.EVENT_TEXT_INPUT:
          if ev.text.text != nil:
            let text = $ev.text.text
            var consumedPending = false
            for r in text.runes:
              if r.int32 in char.low.ord .. char.high.ord:
                case r.char
                of ' ': continue
                of 8.char: continue
                of 9.char: continue
                of 13.char: continue
                of 127.char: continue
                else: discard
              if not consumedPending:
                # The KEY_DOWN that produced this text must not also be
                # handled as e.g. Ctrl+Alt+7 for '{' -> drop it.
                # Mirrors gui_platform clearing lastEvent in onRune.
                self.pendingKeyPress = (int64, Modifiers).none
                consumedPending = true
              self.onRune.invoke((r.int64, self.currentModifiers))
        of sdl3.EVENT_DROP_FILE:
          # Deferred to the end of the UI frame so a drop target can claim it first.
          discard
        else:
          discard
      # A conflicting event may have stopped polling before this key's text.
      if self.deferredEvents.len == 0:
        self.dispatchPendingKeyPress()
      if self.eventCounter > 0:
        inc self.eventCounter
      return self.eventCounter
    except:
      return self.eventCounter

  proc shouldRenderSdlPlatform(self: SdlPlatform): bool {.gcsafe, raises: [].} =
    not self.settings.renderOnDemand or self.nui.shouldRender(self.hadInput)

  proc renderSdlPlatform(self: SdlPlatform, rerender: bool) {.gcsafe, raises: [].} =
    try:
      when defined(emscripten):
        if self.renderer == nil or self.window == nil or self.uiTexture == nil:
          return
      else:
        if self.gpu == nil or self.window == nil or self.render2D.target == nil:
          return
      let processingTimeMs = self.frameTimer.elapsed.ms
      block:
        prof("present")
        when defined(emscripten):
          if not self.renderer.setRenderTarget(nil) or
              not self.renderer.renderTexture(self.uiTexture, nil, nil) or
              not self.renderer.renderPresent():
            log lvlError, "Failed to present SDL UI: ", sdl3.getError()
        else:
          discard self.render2D.presentToSwapchain(self.window)
      if rerender:
        self.finishFrameMetrics(self.frameTimer.elapsed.ms, processingTimeMs)
    except CatchableError as e:
      log lvlError, &"SDL render failed: {e.msg}"
    except:
      discard

  {.push gcsafe.}
  {.push raises: [].}

  proc fontSizeSetSdlPlatform(self: SdlPlatform, fontSize: float) =
    self.fontSizeVal = max(1.0, fontSize)
    if self.lastFontSize != self.fontSizeVal:
      self.lastFontSize = self.fontSizeVal
      self.clearFontCaches()
    self.updateCharWidth()
    self.fontInfoVal.lineHeight = self.lineHeightVal
    self.fontInfoVal.lineGap = self.lineDistanceVal
    # keep DefaultMono style in sync (used by terminal NUI rendering)
    try:
      if self.nuiInitialized:
        self.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize = self.fontSizeVal.float32
    except:
      discard
    self.requestRenderSdlPlatform(true)

  proc lineDistanceSetSdlPlatform(self: SdlPlatform, lineDistance: float) =
    self.lineDistanceVal = lineDistance
    self.clearFontCaches()
    self.updateCharWidth()
    self.fontInfoVal.lineGap = self.lineDistanceVal
    self.requestRenderSdlPlatform(true)

  proc setFontSdlPlatform(self: SdlPlatform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string, fallbackFonts: seq[string]) =
    let changed = fontRegular != self.fontRegular or fontBold != self.fontBold or
                  fontItalic != self.fontItalic or fontBoldItalic != self.fontBoldItalic or
                  fallbackFonts != self.fallbackFonts
    log lvlInfo, &"Update SDL font: {fontRegular}, {fontBold}, {fontItalic}, {fontBoldItalic}, fallbacks: {fallbackFonts}"
    self.fontRegular = fontRegular
    self.fontBold = fontBold
    self.fontItalic = fontItalic
    self.fontBoldItalic = fontBoldItalic
    self.fallbackFonts = fallbackFonts
    # Clear previous mappings – keep system fonts in FontRender but reset our cache
    self.clearFontCaches()
    # Try sync load where possible; asyncSpawn VFS loads for app:// paths
    # Reset ids – they will be reassigned on successful load
    self.fontRegularId = -1
    self.fontBoldId = -1
    self.fontItalicId = -1
    self.fontBoldItalicId = -1
    # Don't clear typefaces entirely – retain already loaded system fonts
    for p in [fontRegular, fontBold, fontItalic, fontBoldItalic]:
      var fid = self.tryAddFontFromPath(p)
      if fid < 0:
        # schedule async VFS load
        asyncSpawn self.loadFontAsync(p)
      else:
        self.typefaces[p] = fid
        self.assignFont(p, fid)
    for p in fallbackFonts:
      var fid = self.tryAddFontFromPath(p)
      if fid < 0:
        asyncSpawn self.loadFontAsync(p)
      else:
        self.typefaces[p] = fid
    self.updateCharWidth()
    self.syncFontStyles()
    self.requestRenderSdlPlatform(true)
    if not changed:
      # still ensure metrics refreshed even if same font but maybe size changed elsewhere
      discard

  proc setUiFontSdlPlatform(self: SdlPlatform, fontRegular, fontBold, fontItalic, fontBoldItalic: string) =
    log lvlInfo, &"Update SDL UI font: {fontRegular}, {fontBold}, {fontItalic}, {fontBoldItalic}"
    self.uiFontRegular = fontRegular
    self.uiFontBold = fontBold
    self.uiFontItalic = fontItalic
    self.uiFontBoldItalic = fontBoldItalic
    self.uiFontRegularId = -1
    for path in [fontRegular, fontBold, fontItalic, fontBoldItalic]:
      let fid = self.tryAddFontFromPath(path)
      if fid < 0:
        asyncSpawn self.loadFontAsync(path)
      else:
        self.assignFont(path, fid)
    self.syncFontStyles()
    self.requestRenderSdlPlatform(true)

  proc getFontInfoSdlPlatform(self: SdlPlatform, fontSize: float, flags: UINodeFlags): ptr FontInfo {.gcsafe, raises: [].} =
    # Delegate to cached impl (mirrors gui_platform.getFontInfo)
    try:
      return self.getFontInfoImplSdl(fontSize, flags)
    except:
      return self.fontInfoVal.addr

  proc fontSizeSdlPlatform(self: SdlPlatform): float = self.fontSizeVal
  proc lineDistanceSdlPlatform(self: SdlPlatform): float = self.lineDistanceVal
  proc lineHeightSdlPlatform(self: SdlPlatform): float = self.lineHeightVal
  proc charWidthSdlPlatform(self: SdlPlatform): float = self.charWidthVal
  proc charGapSdlPlatform(self: SdlPlatform): float = self.charGapVal

  proc setFontHintingSdlPlatform(self: SdlPlatform, hinting: string) {.gcsafe, raises: [].} =
    let mode = case hinting.toLowerAscii
      of "none": FontHinting.None
      of "full": FontHinting.Full
      of "light": FontHinting.Light
      else:
        log lvlWarn, &"Invalid ui.font-hinting '{hinting}', expected none, light or full; using light"
        FontHinting.Light
    if mode == self.fontRender.hinting:
      return
    self.fontRender.setHinting(mode)
    self.clearFontCaches()
    if self.nuiInitialized:
      self.nui.clearWidgetCaches()
    self.requestRender()

  proc setVsyncSdlPlatform(self: SdlPlatform, enabled: bool) {.gcsafe, raises: [].} =
    when defined(emscripten):
      if self.renderer != nil and not self.renderer.setRenderVSync(0):
        log lvlError, &"Failed to disable SDL renderer VSync: {sdl3.getError()}"
        return
      self.vsync = true
      if not enabled:
        log lvlWarn, "Browser VSync is controlled by requestAnimationFrame and cannot be disabled"
      return
    if self.gpu == nil or self.window == nil:
      self.vsync = enabled
      return
    let presentMode = if enabled: GPU_PRESENTMODE_VSYNC else: GPU_PRESENTMODE_IMMEDIATE
    if setGPUSwapchainParameters(self.gpu, self.window, GPU_SWAPCHAINCOMPOSITION_SDR, presentMode):
      self.vsync = enabled
    else:
      log lvlError, &"Failed to set SDL GPU VSync to {enabled}: {sdl3.getError()}"

  proc moveToMonitorSdlPlatform(self: SdlPlatform, index: int) {.gcsafe, raises: [].} =
    discard

  proc focusWindowSdlPlatform(self: SdlPlatform) {.gcsafe, raises: [].} =
    discard

  proc requestAttentionSdlPlatform(self: SdlPlatform) {.gcsafe, raises: [].} =
    if self.window != nil and not self.focused:
      discard sdl3.flashWindow(self.window, sdl3.FlashOperation.FLASH_UNTIL_FOCUSED)

  proc setClipboardTextSdlPlatform(self: SdlPlatform, str: string) {.gcsafe, raises: [].} =
    try:
      var s = str
      discard sdl3.setClipboardText(s.cstring)
    except:
      discard

  proc getClipboardTextSdlPlatform(self: SdlPlatform): Future[Option[string]] {.async: (raises: []).} =
    try:
      let c = sdl3.getClipboardText()
      if c != nil and c[0] != '\0':
        let s = $c
        sdl3.sdlFree(cast[pointer](c))
        return s.replace("\r", "").some
      if c != nil:
        sdl3.sdlFree(cast[pointer](c))
      return string.none
    except:
      return string.none

  proc getClipboardImageSdlPlatform(self: SdlPlatform): tuple[mimeType, data: string]
      {.gcsafe, raises: [].} =
    try:
      for mime in ["image/png", "image/jpeg", "image/gif", "image/bmp"]:
        if not sdl3.hasClipboardData(mime.cstring):
          continue
        var size: csize_t
        let data = sdl3.getClipboardData(mime.cstring, size)
        if data == nil:
          continue
        if size > 0 and size <= 32'u * 1024 * 1024:
          var bytes = newString(int(size))
          copyMem(addr bytes[0], data, int(size))
          sdl3.sdlFree(data)
          return (mime, bytes)
        sdl3.sdlFree(data)
    except:
      discard

  proc uploadImagePixelsSdlPlatform(self: SdlPlatform, image: UiImageId,
      width, height: int, pixels: openArray[ColorRGBX]): UiImageId =
    if width <= 0 or height <= 0 or width > int.high div height or
        width * height != pixels.len or pixels.len > int.high div 4 or
        uint64(pixels.len) > uint64(uint32.high) div 4:
      log lvlError, "Invalid image pixel dimensions"
      return UiImageId(0)
    when defined(emscripten):
      if self.renderer == nil:
        return UiImageId(0)
      var texture = cast[Texture](image.uint64 and not (3'u64 shl 62))
      if image.uint64 == 0:
        texture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
          TEXTUREACCESS_STREAMING, width.cint, height.cint)
        if texture == nil:
          log lvlError, "Failed to create image texture: ", sdl3.getError()
          return UiImageId(0)
      if not updateTexture(texture, nil,
          cast[ptr UncheckedArray[uint8]](pixels[0].unsafeAddr),
          (width * 4).cint):
        log lvlError, "Failed to update image texture: ", sdl3.getError()
        if image.uint64 == 0:
          destroyTexture(texture)
        return UiImageId(0)
      return UiImageId(cast[uint64](texture) or (1'u64 shl 62))
    else:
      if self.gpu == nil:
        return UiImageId(0)
      var texture = cast[GPUTexture](image)
      if image.uint64 == 0:
        var info = GPUTextureCreateInfo(`type`: GPU_TEXTURETYPE_2D,
          format: render2DTargetFormat, usage: GPU_TEXTUREUSAGE_SAMPLER.uint32,
          width: width.uint32, height: height.uint32, layer_count_or_depth: 1,
          num_levels: 1, sample_count: GPU_SAMPLECOUNT_1)
        texture = createGPUTexture(self.gpu, info.addr)
        if texture == nil:
          log lvlError, "Failed to create image texture: ", sdl3.getError()
          return UiImageId(0)
      var transferInfo = GPUTransferBufferCreateInfo(
        usage: GPU_TRANSFERBUFFERUSAGE_UPLOAD, size: (pixels.len * 4).uint32, props: 0)
      let transfer = createGPUTransferBuffer(self.gpu, transferInfo.addr)
      if transfer == nil:
        log lvlError, "Failed to create image transfer buffer: ", sdl3.getError()
        if image.uint64 == 0: releaseGPUTexture(self.gpu, texture)
        return UiImageId(0)
      defer: releaseGPUTransferBuffer(self.gpu, transfer)
      let mapped = cast[ptr UncheckedArray[uint8]](mapGPUTransferBuffer(self.gpu, transfer, true))
      if mapped == nil:
        log lvlError, "Failed to map image transfer buffer: ", sdl3.getError()
        if image.uint64 == 0: releaseGPUTexture(self.gpu, texture)
        return UiImageId(0)
      for i, pixel in pixels:
        mapped[i * 4] = pixel.b
        mapped[i * 4 + 1] = pixel.g
        mapped[i * 4 + 2] = pixel.r
        mapped[i * 4 + 3] = pixel.a
      unmapGPUTransferBuffer(self.gpu, transfer)
      let cmd = acquireGPUCommandBuffer(self.gpu)
      if cmd == nil:
        log lvlError, "Failed to acquire image upload command buffer: ", sdl3.getError()
        if image.uint64 == 0: releaseGPUTexture(self.gpu, texture)
        return UiImageId(0)
      let copyPass = beginGPUCopyPass(cmd)
      if copyPass == nil:
        log lvlError, "Failed to begin image upload: ", sdl3.getError()
        discard cancelGPUCommandBuffer(cmd)
        if image.uint64 == 0: releaseGPUTexture(self.gpu, texture)
        return UiImageId(0)
      var src = GPUTextureTransferInfo(transfer_buffer: transfer, offset: 0,
        pixels_per_row: width.uint32, rows_per_layer: height.uint32)
      var dst = GPUTextureRegion(texture: texture, mip_level: 0, layer: 0,
        x: 0, y: 0, z: 0, w: width.uint32, h: height.uint32, d: 1)
      uploadToGPUTexture(copyPass, src.addr, dst.addr, false)
      endGPUCopyPass(copyPass)
      if not submitGPUCommandBuffer(cmd):
        log lvlError, "Failed to submit image upload: ", sdl3.getError()
        if image.uint64 == 0: releaseGPUTexture(self.gpu, texture)
        return UiImageId(0)
      return cast[UiImageId](texture)

  proc loadImageSdlPlatform(self: SdlPlatform, data: string): LoadedImage {.gcsafe, raises: [].} =
    if data.len == 0:
      return LoadedImage()
    when defined(emscripten):
      if self.renderer == nil: return LoadedImage()
    else:
      if self.gpu == nil: return LoadedImage()
    try:
      var surface: ptr Surface = nil
      # SDL3 natively decodes PNG and BMP. Fall back to pixie for formats SDL
      # can't decode (JPEG, GIF, QOI, ...). The pixie image must stay alive
      # until the surface pixels have been copied, because createSurfaceFrom
      # does not copy them.
      var pixieImage: Image
      let io = ioFromConstMem(data[0].addr, data.len.csize_t)
      if io != nil:
        surface = loadSurface_IO(io, true)
      if surface == nil:
        pixieImage = decodeImage(data)
        if pixieImage != nil and pixieImage.width > 0 and pixieImage.height > 0 and
            pixieImage.data.len >= pixieImage.width * pixieImage.height * 4:
          surface = createSurfaceFrom(pixieImage.width.cint, pixieImage.height.cint,
            PIXELFORMAT_RGBA32, pixieImage.data[0].addr, (pixieImage.width * 4).cint)
      if surface == nil:
        log lvlError, "Failed to decode image: ", sdl3.getError()
        return LoadedImage()
      defer: destroySurface(surface)
      when defined(emscripten):
        let browserTexture = createTextureFromSurface(self.renderer, surface)
        if browserTexture == nil:
          log lvlError, "Failed to create SDL image texture: ", sdl3.getError()
          return LoadedImage()
        return LoadedImage(image: UiImageId(cast[uint64](browserTexture) or (1'u64 shl 62)),
          width: surface.w.int, height: surface.h.int)
      # Match the Render2D target/sampler format (B8G8R8A8_UNORM).
      let pixels = convertSurface(surface, PIXELFORMAT_BGRA32)
      if pixels == nil:
        log lvlError, "Failed to convert image surface: ", sdl3.getError()
        return LoadedImage()
      defer: destroySurface(pixels)
      var info = GPUTextureCreateInfo(`type`: GPU_TEXTURETYPE_2D,
        format: render2DTargetFormat, usage: GPU_TEXTUREUSAGE_SAMPLER.uint32,
        width: pixels.w.uint32, height: pixels.h.uint32, layer_count_or_depth: 1,
        num_levels: 1, sample_count: GPU_SAMPLECOUNT_1)
      let texture = createGPUTexture(self.gpu, info.addr)
      if texture == nil:
        log lvlError, "Failed to create SDL image texture: ", sdl3.getError()
        return LoadedImage()
      let rowBytes = pixels.w.int * 4
      var transferInfo = GPUTransferBufferCreateInfo(
        usage: GPU_TRANSFERBUFFERUSAGE_UPLOAD,
        size: (rowBytes * pixels.h.int).uint32, props: 0)
      let transfer = createGPUTransferBuffer(self.gpu, transferInfo.addr)
      if transfer == nil:
        releaseGPUTexture(self.gpu, texture)
        log lvlError, "Failed to create image transfer buffer: ", sdl3.getError()
        return LoadedImage()
      let mapped = cast[ptr UncheckedArray[uint8]](mapGPUTransferBuffer(self.gpu, transfer, true))
      if mapped == nil:
        releaseGPUTransferBuffer(self.gpu, transfer)
        releaseGPUTexture(self.gpu, texture)
        return LoadedImage()
      for row in 0 ..< pixels.h.int:
        copyMem(mapped[row * rowBytes].addr, pixels.pixels[row * pixels.pitch].addr, rowBytes)
      unmapGPUTransferBuffer(self.gpu, transfer)
      let cmd = acquireGPUCommandBuffer(self.gpu)
      if cmd == nil:
        releaseGPUTransferBuffer(self.gpu, transfer)
        releaseGPUTexture(self.gpu, texture)
        return LoadedImage()
      let copyPass = beginGPUCopyPass(cmd)
      var src = GPUTextureTransferInfo(transfer_buffer: transfer, offset: 0,
        pixels_per_row: pixels.w.uint32, rows_per_layer: pixels.h.uint32)
      var dst = GPUTextureRegion(texture: texture, mip_level: 0, layer: 0,
        x: 0, y: 0, z: 0, w: pixels.w.uint32, h: pixels.h.uint32, d: 1)
      uploadToGPUTexture(copyPass, src.addr, dst.addr, false)
      endGPUCopyPass(copyPass)
      discard submitGPUCommandBuffer(cmd)
      releaseGPUTransferBuffer(self.gpu, transfer)
      return LoadedImage(image: cast[UiImageId](texture), width: surface.w.int, height: surface.h.int)
    except CatchableError as e:
      log lvlError, "Failed to load image: ", e.msg
      return LoadedImage()

  proc destroyImageSdlPlatform(self: SdlPlatform, image: UiImageId) {.gcsafe, raises: [].} =
    when defined(emscripten):
      if self.renderer != nil:
        destroyTexture(cast[Texture](image.uint64 and not (3'u64 shl 62)))
      return
    if self.gpu != nil:
      releaseGPUTexture(self.gpu, cast[GPUTexture](image))

  {.pop: raises.}
  {.pop: gcsafe.}

  proc newSdlPlatform*(): Platform {.raises: [].} =
    var res = SdlPlatform()
    res.requestRenderImpl = proc(self: Platform, redrawEverything = false) = self.SdlPlatform.requestRenderSdlPlatform(redrawEverything)
    res.renderImpl = proc(self: Platform, rerender: bool) = self.SdlPlatform.renderSdlPlatform(rerender)
    res.sizeChangedImpl = proc(self: Platform): bool = self.SdlPlatform.sizeChangedSdlPlatform()
    res.sizeImpl = proc(self: Platform): nevMath.Vec2 = self.SdlPlatform.sizeSdlPlatform()
    res.initImpl = proc(self: Platform, options: AppOptions) = self.SdlPlatform.initSdlPlatform(options)
    res.deinitImpl = proc(self: Platform) = self.SdlPlatform.deinitSdlPlatform()
    res.processEventsImpl = proc(self: Platform): int = self.SdlPlatform.processEventsSdlPlatform()
    res.fontSizeSetImpl = proc(self: Platform, fontSize: float) = self.SdlPlatform.fontSizeSetSdlPlatform(fontSize)
    res.lineDistanceSetImpl = proc(self: Platform, lineDistance: float) = self.SdlPlatform.lineDistanceSetSdlPlatform(lineDistance)
    res.setFontImpl = proc(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string, fallbackFonts: seq[string]) = self.SdlPlatform.setFontSdlPlatform(fontRegular, fontBold, fontItalic, fontBoldItalic, fallbackFonts)
    res.setUiFontImpl = proc(self: Platform, fontRegular: string, fontBold: string, fontItalic: string, fontBoldItalic: string) = self.SdlPlatform.setUiFontSdlPlatform(fontRegular, fontBold, fontItalic, fontBoldItalic)
    res.getFontInfoImpl = proc(self: Platform, fontSize: float, flags: UINodeFlags): ptr FontInfo = self.SdlPlatform.getFontInfoSdlPlatform(fontSize, flags)
    res.fontSizeImpl = proc(self: Platform): float = self.SdlPlatform.fontSizeSdlPlatform()
    res.lineDistanceImpl = proc(self: Platform): float = self.SdlPlatform.lineDistanceSdlPlatform()
    res.lineHeightImpl = proc(self: Platform): float = self.SdlPlatform.lineHeightSdlPlatform()
    res.charWidthImpl = proc(self: Platform): float = self.SdlPlatform.charWidthSdlPlatform()
    res.charGapImpl = proc(self: Platform): float = self.SdlPlatform.charGapSdlPlatform()
    res.getStatisticsStringImpl = proc(self: Platform): string = self.SdlPlatform.getStatisticsStringSdlPlatform()
    res.setVsyncImpl = proc(self: Platform, enabled: bool) = self.SdlPlatform.setVsyncSdlPlatform(enabled)
    res.setFontHintingImpl = proc(self: Platform, hinting: string) = self.SdlPlatform.setFontHintingSdlPlatform(hinting)
    res.moveToMonitorImpl = proc(self: Platform, index: int) = self.SdlPlatform.moveToMonitorSdlPlatform(index)
    res.focusWindowImpl = proc(self: Platform) = self.SdlPlatform.focusWindowSdlPlatform()
    res.requestAttentionImpl = proc(self: Platform) = self.SdlPlatform.requestAttentionSdlPlatform()
    res.setClipboardTextImpl = proc(self: Platform, str: string) = self.SdlPlatform.setClipboardTextSdlPlatform(str)
    res.getClipboardImageImpl = proc(self: Platform): tuple[mimeType, data: string] = self.SdlPlatform.getClipboardImageSdlPlatform()
    res.getClipboardTextImpl = proc(self: Platform): Future[Option[string]] {.async: (raises: [])} = self.SdlPlatform.getClipboardTextSdlPlatform().await
    res.loadImageImpl = proc(self: Platform, data: string): LoadedImage = self.SdlPlatform.loadImageSdlPlatform(data)
    res.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
        pixels: openArray[ColorRGBX]): UiImageId =
      self.SdlPlatform.uploadImagePixelsSdlPlatform(image, width, height, pixels)
    res.destroyImageImpl = proc(self: Platform, image: UiImageId) = self.SdlPlatform.destroyImageSdlPlatform(image)
    res.setTitleImpl = proc(self: Platform, title: string) = self.SdlPlatform.setTitleSdlPlatform(title)
    res.shouldRenderImpl = proc(self: Platform): bool = self.SdlPlatform.shouldRenderSdlPlatform()
    res.beginNuiFrameImpl = proc(self: Platform) = self.SdlPlatform.beginNuiFrameSdlPlatform()
    res.endNuiFrameImpl = proc(self: Platform) = self.SdlPlatform.endNuiFrameSdlPlatform()
    res.buildSettingsImpl = proc(self: Platform, builder: var UiBuilder) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        try:
          self.SdlPlatform.buildSettingsContent(builder)
        except Exception as error:
          log lvlError, "Failed to build SDL settings: ", error.msg
    return res

  include generated/sdl_platform_commands

  proc init_module_sdl_platform*() {.cdecl, exportc, dynlib.} =
    let platform = getServiceChecked(PlatformService).platform
    if platform != nil and platform of SdlPlatform:
      registerCommands(getServiceChecked(CommandService))
      let self = platform.SdlPlatform

      proc save(): JsonNode {.gcsafe, raises: [].} =
        if self.window == nil:
          return nil
        var x, y, w, h: cint
        discard sdl3.getWindowPosition(self.window, x, y)
        discard sdl3.getWindowSize(self.window, w, h)
        let maximized = (sdl3.getWindowFlags(self.window) and sdl3.WINDOW_MAXIMIZED) != 0
        result = newJObject()
        result["x"] = newJInt(x)
        result["y"] = newJInt(y)
        result["w"] = newJInt(w)
        result["h"] = newJInt(h)
        result["maximized"] = newJBool(maximized)

      proc load(data: JsonNode) {.gcsafe, raises: [].} =
        if self.window == nil or data.kind != JObject:
          return
        try:
          when not defined(emscripten):
            let w = data{"w"}.getInt().cint
            let h = data{"h"}.getInt().cint
            if w > 0 and h > 0:

              discard sdl3.setWindowSize(self.window, w, h)
              if data.hasKey("x") and data.hasKey("y"):
                discard sdl3.setWindowPosition(self.window, data["x"].getInt().cint, data["y"].getInt().cint)
            if data{"maximized"}.getBool():
              discard sdl3.maximizeWindow(self.window)
        except CatchableError:
          discard

      getServiceChecked(SessionService).addSaveHandler("window", save, load)

      if getService(StatusLineService).getSome(statusLine):
        proc addMetricRenderer(name, label: string, metric: int, maxY: float32, precision: int) =
          statusLine.addRendererNui name, proc(nui: var UiBuilder) {.gcsafe, raises: [].} =
            {.cast(gcsafe).}:
              try:
                let height = max(1.0'f32, ceil(platform.totalLineHeight.float32))
                self.buildSettingsMetricRow(nui, label, metric, maxY, precision,
                  nuiMath.vec2(50.0'f32, height))
              except Exception:
                discard

        addMetricRenderer("sdl.fps", "FPS", 0, 120, 0)
        addMetricRenderer("sdl.frame", "Total frame", 1, 20, 1)
        addMetricRenderer("sdl.processing", "Processing", 2, 8, 1)
        when defined(emscripten):
          addMetricRenderer("sdl.memory", "WASM memory (MiB)", 3, 1, 1)
        else:
          addMetricRenderer("sdl.memory", "Memory (MiB)", 3, 1, 1)

elif implModule:
  proc init_module_sdl_platform*() {.cdecl, exportc, dynlib.} =
    discard
  proc newSdlPlatform*(): Platform {.raises: [].} =
    assert false
    nil
else:
  proc init_module_sdl_platform*() {.cdecl, exportc, dynlib.} =
    discard
