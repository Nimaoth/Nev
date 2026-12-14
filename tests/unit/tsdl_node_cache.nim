discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types -d:nuiNoHarfbuzz --path:deps/nuigi/vendor/nimfreetype --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

include ../../modules/sdl_platform/sdl_platform

import std/unittest
import layout/layout
import view
import service, platform, event_service, move_database, vfs_service, workspace, command_service

gServices = Services()
gServices.addBuiltinServices()
gServices.getServiceChecked(PlatformService).setPlatform(Platform())
init_module_command_service()
init_module_vfs_service()
init_module_workspace()
init_module_event_service()
init_module_move_database()
gServices.waitForServices()

test "SDL keys map to platform input codes":
  check sdlKeyToInput(SDLK_RETURN) == INPUT_ENTER
  check sdlKeyToInput(SDLK_F12) == INPUT_F12
  check sdlKeyToInput(SDLK_A) == ord('a')
  check sdlKeyToInput(SDLK_Z) == ord('z')
  check sdlKeyToInput(SDLK_KP_1) == ord('1')
  check sdlKeyToInput(SDLK_KP_9) == ord('9')
  check sdlKeyToInput(SDLK_SLASH) == ord('/')
  check sdlKeyToInput(0.Keycode) == 0

test "memory samples independently of rendering":
  let platform = SdlPlatform()
  platform.sampleMemory()
  require platform.memoryCount == 1
  check platform.memoryHistory[0] > 0
  check not platform.requestedRender
  platform.sampleMemory()
  check platform.memoryCount == 1
  sleep(1100)
  platform.sampleMemory()
  check platform.memoryCount == 2
  check not platform.requestedRender
  for i in 0 ..< PlotHistoryLen:
    platform.memoryTimerStarted = false
    platform.sampleMemory()
  check platform.memoryCount == PlotHistoryLen
  setActivePlatform(platform)
  check plotHistoryFn(0, 3) == platform.memoryHistory[platform.memoryWrite]
  check plotHistoryFn((PlotHistoryLen - 1).float32, 3) ==
    platform.memoryHistory[(platform.memoryWrite - 1 + PlotHistoryLen) mod PlotHistoryLen]
  setActivePlatform(nil)

proc recordSdlInput(platform: SdlPlatform, presses, runes: ref seq[int64]) =
  discard platform.onKeyPress.subscribe proc(event: auto) {.gcsafe, raises: [].} =
    presses[].add(event.input)
  discard platform.onRune.subscribe proc(event: auto) {.gcsafe, raises: [].} =
    runes[].add(event.input)

suite "SDL input event ordering":
  setup:
    require sdl3.init(INIT_EVENTS)
    let platform = SdlPlatform()
    let presses = new(seq[int64])
    let runes = new(seq[int64])
    platform.recordSdlInput(presses, runes)

  teardown:
    sdl3.quitSubSystem(INIT_EVENTS)

  test "text does not overtake a deferred key":
    var down, up, key, text: sdl3.Event
    down.button = MouseButtonEvent(`type`: EVENT_MOUSE_BUTTON_DOWN, button: 1)
    up.button = MouseButtonEvent(`type`: EVENT_MOUSE_BUTTON_UP, button: 1)
    key.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_A)
    text.text = TextInputEvent(`type`: EVENT_TEXT_INPUT, text: "a")
    require sdl3.pushEvent(down)
    require sdl3.pushEvent(up)
    require sdl3.pushEvent(key)
    require sdl3.pushEvent(text)
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    check runes[].len == 0
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    check runes[] == @[ord('a').int64]

  test "pending key waits for text across a frame boundary":
    var key, down, up, text: sdl3.Event
    key.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_A)
    down.button = MouseButtonEvent(`type`: EVENT_MOUSE_BUTTON_DOWN, button: 1)
    up.button = MouseButtonEvent(`type`: EVENT_MOUSE_BUTTON_UP, button: 1)
    text.text = TextInputEvent(`type`: EVENT_TEXT_INPUT, text: "a")
    require sdl3.pushEvent(key)
    require sdl3.pushEvent(down)
    require sdl3.pushEvent(up)
    require sdl3.pushEvent(text)
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    check runes[] == @[ord('a').int64]

  test "repeated printable keys produce one rune per event":
    var key, text, repeated, repeatedText: sdl3.Event
    key.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_A)
    text.text = TextInputEvent(`type`: EVENT_TEXT_INPUT, text: "a")
    repeated.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_A, repeat: true)
    repeatedText.text = TextInputEvent(`type`: EVENT_TEXT_INPUT, text: "a")
    require sdl3.pushEvent(key)
    require sdl3.pushEvent(text)
    require sdl3.pushEvent(repeated)
    require sdl3.pushEvent(repeatedText)
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    check runes[] == @[ord('a').int64]
    discard platform.processEventsSdlPlatform()
    check presses[].len == 0
    check runes[] == @[ord('a').int64, ord('a').int64]

  test "distinct shortcuts still dispatch in order":
    var first, second: sdl3.Event
    first.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_A, `mod`: KMOD_CTRL.Keymod)
    second.key = KeyboardEvent(`type`: EVENT_KEY_DOWN, key: SDLK_RETURN, `mod`: KMOD_CTRL.Keymod)
    require sdl3.pushEvent(first)
    require sdl3.pushEvent(second)
    discard platform.processEventsSdlPlatform()
    check presses[] == @[ord('a').int64, INPUT_ENTER.int64]

proc measureSdlCacheText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  result.size = nuiMath.vec2(text.len.float32 * 8, 20)

proc renderSettings(platform: SdlPlatform, settings: View) =
  discard platform.nui.beginUiFrame(1600, 1000,
    UiInputSnapshot(mouse: nuiMath.vec2(1500, 900)))
  settings.render(platform.nui)
  platform.nui.endUiFrame(buildMeshRenderCommands = false)

suite "SDL font families":
  test "UI and monospace styles stay independent, including font ID zero":
    let platform = SdlPlatform(nuiInitialized: true, fontSizeVal: 17,
      fontRegular: "mono", fontBold: "mono-bold",
      uiFontRegular: "ui", uiFontBold: "ui-bold",
      fontRegularId: -1, fontBoldId: -1, fontItalicId: -1,
      fontBoldItalicId: -1, uiFontRegularId: -1)
    platform.nui = newBuilder(measureSdlCacheText)
    platform.assignFont("mono", 0)
    platform.assignFont("ui", 3)
    check platform.getFontIdForFlags(0.UINodeFlags) == 0
    check platform.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontId == 0
    check platform.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontSize == 17
    for index in UiStyleIndexDefaultText .. UiTextStyleIndex.high:
      if index != UiStyleIndexDefaultMono:
        check platform.nui.themeTextStyle(index)[].fontId == 3
    platform.assignFont("mono", 4)
    check platform.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontId == 4
    check platform.nui.themeTextStyle(UiStyleIndexButtonText)[].fontId == 3
    platform.assignFont("ui", 0)
    check platform.nui.themeTextStyle(UiStyleIndexDefaultMono)[].fontId == 4
    check platform.nui.themeTextStyle(UiStyleIndexButtonText)[].fontId == 0

suite "SDL subtree texture caching":
  test "performance plots have compact, consistent spacing":
    let platform = newSdlPlatform().SdlPlatform
    platform.nui = newBuilder(measureSdlCacheText)
    let settings = newPlatformSettingsView(platform, LayoutService())
    platform.renderSettings(settings)
    var plotPositions: seq[float32]
    for index in 0 ..< platform.nui.frame.nodes.len:
      let node = platform.nui.frame.nodes[index]
      if node.nodeDebugName() == "settings-metric-plot":
        check node.size.y == 40
        plotPositions.add(platform.nui.absoluteNodePos(index).y)
    require plotPositions.len == 4
    for i in 1 ..< plotPositions.len:
      check plotPositions[i] - plotPositions[i - 1] == 41

  test "settings display the latest memory sample on the next frame":
    let platform = newSdlPlatform().SdlPlatform
    platform.nui = newBuilder(measureSdlCacheText)
    let settings = newPlatformSettingsView(platform, LayoutService())
    platform.memoryHistory[0] = 12.3
    platform.memoryCount = 1
    platform.memoryWrite = 1
    platform.renderSettings(settings)
    var found = false
    for index in 0 ..< platform.nui.frame.nodes.len:
      if platform.nui.nodeText(index).text == "Resident memory (MiB): 12.3".uiString:
        found = true
    check found
    platform.memoryHistory[0] = 42.5
    platform.renderSettings(settings)
    found = false
    for index in 0 ..< platform.nui.frame.nodes.len:
      if platform.nui.nodeText(index).text == "Resident memory (MiB): 42.5".uiString:
        found = true
    check found

  test "settings checkbox toggles the builder caching flag":
    let platform = newSdlPlatform().SdlPlatform
    platform.nui = newBuilder(measureSdlCacheText)
    let settings = newPlatformSettingsView(platform, LayoutService())
    platform.renderSettings(settings)
    var labelId = noneNodeId()
    for index in 0 ..< platform.nui.frame.nodes.len:
      if platform.nui.nodeText(index).text == "Node Caching".uiString:
        labelId = platform.nui.frame.nodes[index].id
    require labelId != noneNodeId()
    var checkboxId = noneNodeId()
    for index in 0 ..< platform.nui.frame.nodes.len:
      let node = platform.nui.frame.nodes[index]
      if node.semanticsIndex > 0:
        let semantics = platform.nui.frame.semantics[int(node.semanticsIndex) - 1]
        if semantics.role == SemanticCheckBox and semantics.labelledBy == labelId:
          checkboxId = node.id
    require checkboxId != noneNodeId()
    check platform.nui.cachingEnabled
    platform.nui.enqueueSemanticRequest(
      UiSemanticRequest(target: checkboxId, action: SemanticActivate))
    platform.renderSettings(settings)
    check not platform.nui.cachingEnabled
    platform.nui.enqueueSemanticRequest(
      UiSemanticRequest(target: checkboxId, action: SemanticActivate))
    platform.renderSettings(settings)
    check platform.nui.cachingEnabled

