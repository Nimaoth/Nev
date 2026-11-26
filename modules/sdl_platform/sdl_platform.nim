#use theme command_service
import platform
import compilation_config

const currentSourcePath2 = currentSourcePath()
include module_base

proc newSdlPlatform*(): Platform {.rtl, raises: [].}

when implModule:
  import std/[options, strformat, strutils, unicode, tables, hashes, os, math]
  import vmath as nevMath except Vec2, vec2, IVec2, ivec2, Vec3, Vec4, Mat4
  import chroma
  import nuigi/core/vecmath as nuiMath
  import misc/[custom_logger, util, event, timer, custom_async, custom_unicode]
  from misc/render_command import FontInfo, UINodeFlag, UINodeFlags, contains, `==`
  import app_options, vfs, vfs_service, service, command_service
  import nimsumtree/arc
  from std/times import now, format, getTime, toUnix
  import ./sdl_capture

  import nuigi/backend/sdl3/sdl3
  import nuigi
  import nuigi/core/[array_view, arena]
  import nuigi/text/fonts
  import nuigi/rendering/mesh
  import nuigi/widgets, nuigi/widgets/[windows, plot]
  import nuigi/debug/[debug_panel, profiler, profiler_ui, frame_dump]
  import nuigi/styling/theme_editor
  import nuigi/demo/demo_window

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
      renderer: Renderer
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
      fontAtlasTexture: Texture
      uiRenderTexture: Texture
      uiRenderTextureWidth: cint
      uiRenderTextureHeight: cint
      debugPanel: DebugPanel
      debugPanel2: DebugPanel
      themeEditor: ThemeEditor
      inputAccum: SdlInputAccum
      hadInput: bool
      redrawingUi: bool
      fps: float
      plotHistory: array[3, array[PlotHistoryLen, float32]]
      plotWrite: int
      plotCount: int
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

  func intersectRect(a, b: sdl3.Rect): sdl3.Rect =
    let x1 = max(a.x, b.x)
    let y1 = max(a.y, b.y)
    let x2 = min(a.x + a.w, b.x + b.w)
    let y2 = min(a.y + a.h, b.y + b.h)
    sdl3.Rect(x: x1, y: y1, w: max(0, x2 - x1), h: max(0, y2 - y1))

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

  proc uiSdlBuildTextMesh(arrangement: UiTextArrangement, pos, screenOffset: nuiMath.Vec2,
      color: UiColor, transform: UiAffine2): tuple[data: nil ptr UncheckedArray[UiVertex], count: int] {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      if activePlatform() != nil:
        let mesh = activePlatform().fontRender.buildTextMesh(arrangement, pos, screenOffset, color, transform)
        return (cast[nil ptr UncheckedArray[UiVertex]](mesh.data), mesh.count)
    return (nil, 0)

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
      let count = self.plotCount
      let i = clamp(x, 0, count.float32 - 1).int32
      if i < 0 or i >= count:
        return 0.0'f32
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
    of SDLK_RETURN, SDLK_KP_ENTER: INPUT_ENTER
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
  proc plotMetricMax(self: SdlPlatform, metric: int): float32 =
    result = 1.0'f32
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

  # ----- nui init -----
  proc createNuiCacheTexture(context: pointer, width, height: int): UiImageId
      {.nimcall, gcsafe, raises: [].} =
    let self = cast[SdlPlatform](context)
    let texture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
      TEXTUREACCESS_TARGET, width.cint, height.cint)
    if texture == nil:
      log lvlError, "Failed to create SDL widget cache texture: ", sdl3.getError()
      return UiImageId(0)
    cast[UiImageId](texture)

  proc freeNuiCacheTexture(context: pointer, image: UiImageId)
      {.nimcall, gcsafe, raises: [].} =
    destroyTexture(cast[Texture](image))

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
    self.nui.openUrlFn = openUrl
    self.nui.readClipboardFn = readClipboard
    self.nui.writeClipboardFn = writeClipboard
    self.nui.createCacheTextureFn = createNuiCacheTexture
    self.nui.freeCacheTextureFn = freeNuiCacheTexture
    self.nui.cacheTextureUserData = cast[pointer](self)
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

  proc syncFontAtlas(self: SdlPlatform) {.raises: [Exception].} =
    prof("syncFontAtlas")
    if self.fontAtlasTexture == nil:
      self.fontAtlasTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32, TEXTUREACCESS_STATIC,
        self.fontRender.fontAtlasWidth.cint, self.fontRender.fontAtlasHeight.cint)
      if self.fontAtlasTexture != nil:
        discard self.fontAtlasTexture.setTextureBlendMode(BLENDMODE_BLEND)
    if self.fontRender.fontAtlasNeedsReset:
      let shouldGrow = self.fontRender.fontAtlasNeedsResize and self.fontRender.canGrowFontAtlas()
      if not shouldGrow:
        self.fontRender.resetFontAtlas(false)
      else:
        let nextSize = self.fontRender.nextFontAtlasSize()
        if self.fontAtlasTexture != nil:
          destroyTexture(self.fontAtlasTexture)
        self.fontAtlasTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32, TEXTUREACCESS_STATIC,
          nextSize.width.cint, nextSize.height.cint)
        if self.fontAtlasTexture != nil:
          discard self.fontAtlasTexture.setTextureBlendMode(BLENDMODE_BLEND)
        self.fontRender.resetFontAtlas(true)
    if self.fontRender.fontAtlasDirty and self.fontAtlasTexture != nil:
      let dirtyX = self.fontRender.fontAtlasDirtyMinX
      let dirtyY = self.fontRender.fontAtlasDirtyMinY
      let dirtyWidth = self.fontRender.fontAtlasDirtyMaxX - dirtyX
      let dirtyHeight = self.fontRender.fontAtlasDirtyMaxY - dirtyY
      if dirtyWidth > 0 and dirtyHeight > 0:
        var rect = sdl3.Rect(x: dirtyX.cint, y: dirtyY.cint, w: dirtyWidth.cint, h: dirtyHeight.cint)
        let srcOffset = (dirtyY * self.fontRender.fontAtlasWidth + dirtyX) * 4
        if srcOffset + dirtyWidth * dirtyHeight * 4 <= self.fontRender.fontAtlasPixels.len:
          discard updateTexture(self.fontAtlasTexture, rect.addr,
            cast[ptr UncheckedArray[uint8]](self.fontRender.fontAtlasPixels[srcOffset].addr),
            (self.fontRender.fontAtlasWidth * 4).cint)
      self.fontRender.clearFontAtlasDirty()
    self.nui.fontAtlasImageId = cast[UiImageId](self.fontAtlasTexture)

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
    )

  proc accumulateNuiInput(self: SdlPlatform, ev: var sdl3.Event) =
    case ev.`type`
    of EVENT_MOUSE_MOTION:
      self.inputAccum.mouse = nuiMath.vec2(ev.motion.x, ev.motion.y)
      self.inputAccum.mouseDelta.x += ev.motion.xrel
      self.inputAccum.mouseDelta.y += ev.motion.yrel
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
    else:
      discard

  {.pop: raises.}
  {.pop: gcsafe.}
  # ----- settings view content -----
  proc buildSettingsMetricRow(self: SdlPlatform, b: var UiBuilder, prefix: string, metric: int, maxY: float32, precision: int) {.raises: [Exception].} =
    try:
      b.layoutHorizontal:
        discard b.fit().gap(8).padding(2)
        let display = prefix & ": " & formatFloat(self.plotMetricAvg(metric, 50).float64, ffDecimal, precision)
        b.node:
          let plotSize = nuiMath.vec2(100.0'f32, 50.0'f32)
          discard b.size(plotSize).backgroundColor(b.themeStyle(UiStyleIndexStage)[].fillColor)
          let nodeIdx = b.currentNodeIndex()
          let nodeAbs = b.absoluteNodePos(nodeIdx)
          let style = b.nodeStyle(b.currentNode)
          let contentPos = nodeAbs + nuiMath.vec2(style.paddingX, style.paddingY)
          let contentSize = plotSize - nuiMath.vec2(style.paddingX * 2.0'f32, style.paddingY * 2.0'f32)
          if contentSize.x > 0 and contentSize.y > 0:
            try:
              let count = max(1, self.plotCount)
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
                nuiMath.vec2(0.0'f32, count.float32 - 1.0'f32),
                nuiMath.vec2(0.0'f32, max(maxY, self.plotMetricMax(metric) * 1.1'f32)),
                series.toOpenArray(0, 0),
                resolution = min(self.plotCount, 100),
                lineThickness = 1.5'f32,
                mousePos = b.frameCtx.input.mouse,
              )
              discard b.customRenderCommands(commands)
            except:
              discard
        b.node:
          discard b.fit().padding(10).text(display).alignCenter()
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

          self.buildSettingsMetricRow(b, "FPS", metric = 0, maxY = 120, precision = 0)
          self.buildSettingsMetricRow(b, "Total frame", metric = 1, maxY = 20, precision = 1)
          self.buildSettingsMetricRow(b, "Processing", metric = 2, maxY = 8, precision = 1)

          b.node():
            discard b.fillX().fitY().padding(2)
            discard b.backgroundColor(b.themeStyle(UiStyleIndexHeader)[].fillColor)
            discard b.copyTextStyleIndex(UiStyleIndexHeadingText)
            discard b.text("Rendering")

          b.tableLayout([tableColumnFit(), tableColumnFill()], 14, 10):
            discard b.fillX().fitY()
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
              case self.settings.fontSelected
              of 0: self.fontRender.flags = {FontRenderFlag.SubpixelPhasing, FontRenderFlag.PixelSnapping}
              of 1: self.fontRender.flags = {FontRenderFlag.PixelSnapping}
              else: self.fontRender.flags = {}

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
    ## Must be called while the UI render texture is the render target.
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
    let surface = self.renderer.renderReadPixels(nil)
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

        if self.renderer == nil or self.window == nil or self.redrawingUi:
          return

        var outputWidth, outputHeight: cint = 0
        discard self.window.getWindowSize(outputWidth, outputHeight)
        if outputWidth <= 0 or outputHeight <= 0:
          return

        if self.uiRenderTexture == nil or
            self.uiRenderTextureWidth != outputWidth or
            self.uiRenderTextureHeight != outputHeight:
          prof("createUiRenderTexture")
          if self.uiRenderTexture != nil:
            destroyTexture(self.uiRenderTexture)
          self.uiRenderTexture = createTexture(self.renderer, PIXELFORMAT_RGBA32,
            TEXTUREACCESS_TARGET, outputWidth, outputHeight)
          self.uiRenderTextureWidth = outputWidth
          self.uiRenderTextureHeight = outputHeight
          if self.uiRenderTexture == nil:
            log lvlError, &"Failed to create SDL UI render texture: {sdl3.getError()}"
            return
          discard self.uiRenderTexture.setTextureBlendMode(BLENDMODE_NONE)

        self.redrawingUi = true
        defer: self.redrawingUi = false
        if not self.renderer.setRenderTarget(self.uiRenderTexture):
          log lvlError, &"Failed to set SDL UI render target: {sdl3.getError()}"
          return
        defer:
          discard self.renderer.setRenderTarget(nil)

        self.renderNui()
        self.captureFrame()
        self.hadInput = false
    except:
      log lvlError, "Failed to render SDL UI frame: ", getCurrentExceptionMsg()

  proc renderNuiCommands(self: SdlPlatform) {.gcsafe, raises: [Exception].} =
    prof("renderNuiCommands")
    # render nuigi commands via SDL Renderer
    let frameOut = self.nui.frameOutput
    # inline renderNewUiRenderer logic using self.renderer and self.nui
    block:
      proc drawRawVertices(renderer: Renderer, texture: nil Texture, first: ptr UiVertex,
          count: int, premultipliedAlpha = false,
          samplerMode = TextureSamplerMode.Linear) {.raises: [IOError].} =
        if count <= 0: return
        if texture != nil:
          let blend = if premultipliedAlpha: BLENDMODE_BLEND_PREMULTIPLIED else: BLENDMODE_BLEND
          if not texture.setTextureBlendMode(blend):
            raise newException(IOError, "Failed to set SDL texture blending: " & $sdl3.getError())
          let scale = if samplerMode == TextureSamplerMode.Linear: SCALEMODE_LINEAR else: SCALEMODE_NEAREST
          if not texture.setTextureScaleMode(scale):
            raise newException(IOError, "Failed to set SDL texture filtering: " & $sdl3.getError())
        let xy = cast[ptr cfloat](first)
        let color = cast[ptr FColor](cast[uint](first) + 16)
        let uv = cast[ptr cfloat](cast[uint](first) + 8)
        let stride = cint(sizeof(UiVertex))
        discard renderer.renderGeometryRaw(texture, xy, stride, color, stride, uv, stride, cint(count), nil, 0, 0)
      proc renderFilled(renderer: Renderer, transform: UiAffine2, pos, size: nuiMath.Vec2,
          color: UiColor, texture: nil Texture = nil, premultipliedAlpha = false,
          samplerMode = TextureSamplerMode.Linear) {.raises: [IOError].} =
        if size.x <= 0 or size.y <= 0: return
        let p0 = transform.transformPoint2(pos)
        let p1 = transform.transformPoint2(pos + nuiMath.vec2(size.x, 0))
        let p2 = transform.transformPoint2(pos + size)
        let p3 = transform.transformPoint2(pos + nuiMath.vec2(0, size.y))
        var verts = [
          UiVertex(pos: p0, uv: nuiMath.vec2(0,0), color: color),
          UiVertex(pos: p1, uv: nuiMath.vec2(1,0), color: color),
          UiVertex(pos: p2, uv: nuiMath.vec2(1,1), color: color),
          UiVertex(pos: p0, uv: nuiMath.vec2(0,0), color: color),
          UiVertex(pos: p2, uv: nuiMath.vec2(1,1), color: color),
          UiVertex(pos: p3, uv: nuiMath.vec2(0,1), color: color),
        ]
        drawRawVertices(renderer, texture, verts[0].addr, 6, premultipliedAlpha, samplerMode)

      var transformStack: seq[UiAffine2] = @[identityAffine2()]
      var clipStack: seq[sdl3.Rect] = @[]
      let frameTarget = self.renderer.getRenderTarget()
      defer:
        discard self.renderer.setRenderTarget(frameTarget)
      for cmd in frameOut.commands:
        let transform = transformStack[^1]
        case cmd.kind
        of CmdRenderTarget:
          assert transformStack.len == 1 and clipStack.len == 0,
            "Render target switches require balanced transforms and clips"
          let target = if cmd.imageId.uint64 == 0: frameTarget else: cast[Texture](cmd.imageId)
          if not self.renderer.setRenderTarget(target):
            raise newException(IOError, "Failed to bind SDL widget cache texture: " & $sdl3.getError())
          if cmd.imageId.uint64 != 0:
            if not self.renderer.setRenderDrawColor(0, 0, 0, 0) or
                not self.renderer.renderClear():
              raise newException(IOError, "Failed to clear SDL widget cache texture: " & $sdl3.getError())
        of CmdTransformPush:
          transformStack.add applyNodeRenderTransform(transform, cmd.pivot, cmd.offset, cmd.rotation, cmd.scale)
        of CmdTransformPop:
          if transformStack.len > 1: discard transformStack.pop()
        of CmdRectFill:
          discard self.renderer.setRenderDrawColorFloat(cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a)
          renderFilled(self.renderer, transform, cmd.pos, cmd.size, cmd.color)
        of CmdRawVertices:
          if cmd.vertexData != nil and cmd.vertexCount > 0:
            var texture: nil Texture = nil
            if cmd.imageId.uint64 == 1:
              texture = self.fontAtlasTexture
            else:
              texture = cast[Texture](cmd.imageId)
            drawRawVertices(self.renderer, texture, cast[ptr UiVertex](cmd.vertexData),
              cmd.vertexCount, cmd.premultipliedAlpha, cmd.samplerMode)
        of CmdRectStroke:
          discard self.renderer.setRenderDrawColorFloat(cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a)
          let thickness = min(max(1.0'f32, cmd.thickness), min(cmd.size.x, cmd.size.y) * 0.5'f32)
          if thickness > 0:
            let innerH = max(0.0'f32, cmd.size.y - thickness * 2.0'f32)
            renderFilled(self.renderer, transform, cmd.pos, nuiMath.vec2(cmd.size.x, thickness), cmd.color)
            renderFilled(self.renderer, transform, nuiMath.vec2(cmd.pos.x, cmd.pos.y + cmd.size.y - thickness), nuiMath.vec2(cmd.size.x, thickness), cmd.color)
            renderFilled(self.renderer, transform, nuiMath.vec2(cmd.pos.x, cmd.pos.y + thickness), nuiMath.vec2(thickness, innerH), cmd.color)
            renderFilled(self.renderer, transform, nuiMath.vec2(cmd.pos.x + cmd.size.x - thickness, cmd.pos.y + thickness), nuiMath.vec2(thickness, innerH), cmd.color)
        of CmdText:
          var text: ptr UiNodeText = nil
          if cmd.textIndex > 0 and self.nui.frame.texts[cmd.textIndex - 1].text.len > 0:
            text = self.nui.frame.texts[cmd.textIndex - 1].addr
          if text != nil:
            let arrangement = self.nui.getTextArrangement(text, -1)
            if self.nui.buildTextMesh != nil:
              let (vertexData, vertexCount) = self.nui.buildTextMesh(arrangement[], cmd.pos, nuiMath.vec2(0,0), text.textColor, transform)
              if vertexData != nil and vertexCount > 0:
                drawRawVertices(self.renderer, self.fontAtlasTexture, cast[ptr UiVertex](vertexData), vertexCount)
        of CmdClipPush:
          let tr = transformedRectAabb(transform, cmd.pos, cmd.size)
          let left = floor(tr.pos.x)
          let top = floor(tr.pos.y)
          let right = if tr.size.x > 0: ceil(tr.pos.x + tr.size.x) else: left
          let bottom = if tr.size.y > 0: ceil(tr.pos.y + tr.size.y) else: top
          var clipRect = sdl3.Rect(x: left.cint, y: top.cint,
            w: max(0.0'f32, right - left).cint, h: max(0.0'f32, bottom - top).cint)
          if clipStack.len > 0:
            clipRect = intersectRect(clipStack[^1], clipRect)
          clipStack.add clipRect
          discard self.renderer.setRenderClipRect(clipRect)
        of CmdClipPop:
          if clipStack.len > 0: discard clipStack.pop()
          if clipStack.len > 0: discard self.renderer.setRenderClipRect(clipStack[^1])
          else: discard self.renderer.setRenderClipRect(nil)
        of CmdLine:
          let p0 = transform.transformPoint2(cmd.pos)
          let p1 = transform.transformPoint2(cmd.pos2)
          let dx = p1.x - p0.x
          let dy = p1.y - p0.y
          let len = sqrt(dx*dx + dy*dy)
          let nx = if len > 0: -dy / len * cmd.thickness * 0.5'f32 else: 0
          let ny = if len > 0: dx / len * cmd.thickness * 0.5'f32 else: 0
          var verts = [
            UiVertex(pos: nuiMath.vec2(p0.x + nx, p0.y + ny), uv: nuiMath.vec2(0,0), color: cmd.color),
            UiVertex(pos: nuiMath.vec2(p1.x + nx, p1.y + ny), uv: nuiMath.vec2(1,0), color: cmd.color),
            UiVertex(pos: nuiMath.vec2(p1.x - nx, p1.y - ny), uv: nuiMath.vec2(1,1), color: cmd.color),
            UiVertex(pos: nuiMath.vec2(p0.x + nx, p0.y + ny), uv: nuiMath.vec2(0,0), color: cmd.color),
            UiVertex(pos: nuiMath.vec2(p1.x - nx, p1.y - ny), uv: nuiMath.vec2(1,1), color: cmd.color),
            UiVertex(pos: nuiMath.vec2(p0.x - nx, p0.y - ny), uv: nuiMath.vec2(0,1), color: cmd.color),
          ]
          drawRawVertices(self.renderer, nil, verts[0].addr, 6)
        of CmdImage:
          var texture: nil Texture = nil
          if cmd.imageId.uint64 == 1: texture = self.fontAtlasTexture
          else: texture = cast[Texture](cmd.imageId)
          renderFilled(self.renderer, transform, cmd.pos, cmd.size, cmd.color, texture,
            cmd.premultipliedAlpha, cmd.samplerMode)
        else: discard

  proc renderNui(self: SdlPlatform) {.gcsafe, raises: [Exception].} =
    prof("renderNui")
    self.syncSdlTextInput()
    self.syncFontAtlas()
    discard self.renderer.setRenderDrawColorFloat(0, 0, 0, 1)
    discard self.renderer.renderClear()
    self.renderNuiCommands()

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

      self.renderer = sdl3.createRenderer(self.window, nil)
      if self.renderer == nil:
        log lvlWarn, &"SDL_CreateRenderer failed: {sdl3.getError()}, continuing without renderer"
      else:
        if not self.renderer.setRenderVSync(1):
          self.vsync = false
          log lvlWarn, &"Failed to enable SDL renderer VSync: {sdl3.getError()}"
        discard self.renderer.setRenderDrawBlendMode(BLENDMODE_BLEND)
        discard self.renderer.setRenderDrawColor(30, 30, 46, 255)
        discard self.renderer.renderClear()
        discard self.renderer.renderPresent()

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

      discard self.fontRender.init({FontRenderFlag.PixelSnapping, FontRenderFlag.SubpixelPhasing}, glyphPackingBudgetNs = 100_000_000'u64)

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
        self.nui.clearWidgetCaches()
      if self.fontAtlasTexture != nil:
        destroyTexture(self.fontAtlasTexture)
        self.fontAtlasTexture = nil
      if self.uiRenderTexture != nil:
        destroyTexture(self.uiRenderTexture)
        self.uiRenderTexture = nil
      if self.renderer != nil:
        sdl3.destroyRenderer(self.renderer)
        self.renderer = nil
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
    try:
      self.runInjectedCommands()
      if self.recording and self.recordingLimitReached():
        discard self.stopRecordingImpl()
      # Reset per-frame input for nuigi
      self.beginNuiInputFrame()
      var ev: sdl3.Event
      while sdl3.pollEvent(ev):
        if self.ignoreMouse:
          case ev.`type`
          of EVENT_MOUSE_MOTION, EVENT_MOUSE_BUTTON_DOWN, EVENT_MOUSE_BUTTON_UP, EVENT_MOUSE_WHEEL,
              sdl3.EVENT_WINDOW_MOUSE_ENTER, sdl3.EVENT_WINDOW_MOUSE_LEAVE:
            continue
          else:
            discard
        inc self.eventCounter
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
          if ev.drop.data != nil:
            let path = $ev.drop.data
            self.onDropFile.invoke((path, ""))
        else:
          discard
      # Flush a deferred printable that never produced text and never got a
      # KEY_UP in this batch (e.g. key still held). Mirrors gui_platform
      # flushing lastEvent at the end of processEvents.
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
      if self.renderer == nil or self.window == nil or self.uiRenderTexture == nil:
        return
      # The UI was rendered into this texture by endNuiFrameSdlPlatform.
      discard self.renderer.renderTexture(self.uiRenderTexture, nil, nil)
      let processingTimeMs = self.frameTimer.elapsed.ms
      block:
        prof("present")
        discard self.renderer.renderPresent()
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

  proc setVsyncSdlPlatform(self: SdlPlatform, enabled: bool) {.gcsafe, raises: [].} =
    if self.renderer == nil:
      self.vsync = enabled
      return
    let interval = if enabled: 1.cint else: RENDERER_VSYNC_DISABLED.cint
    if self.renderer.setRenderVSync(interval):
      self.vsync = enabled
    else:
      log lvlError, &"Failed to set SDL renderer VSync to {enabled}: {sdl3.getError()}"

  proc moveToMonitorSdlPlatform(self: SdlPlatform, index: int) {.gcsafe, raises: [].} =
    discard

  proc focusWindowSdlPlatform(self: SdlPlatform) {.gcsafe, raises: [].} =
    discard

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
    res.moveToMonitorImpl = proc(self: Platform, index: int) = self.SdlPlatform.moveToMonitorSdlPlatform(index)
    res.focusWindowImpl = proc(self: Platform) = self.SdlPlatform.focusWindowSdlPlatform()
    res.setClipboardTextImpl = proc(self: Platform, str: string) = self.SdlPlatform.setClipboardTextSdlPlatform(str)
    res.getClipboardTextImpl = proc(self: Platform): Future[Option[string]] {.async: (raises: [])} = self.SdlPlatform.getClipboardTextSdlPlatform().await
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

elif implModule:
  proc init_module_sdl_platform*() {.cdecl, exportc, dynlib.} =
    discard
  proc newSdlPlatform*(): Platform {.raises: [].} =
    assert false
    nil
else:
  proc init_module_sdl_platform*() {.cdecl, exportc, dynlib.} =
    discard
