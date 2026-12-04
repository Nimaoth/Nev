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

