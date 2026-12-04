discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types -d:nuiNoHarfbuzz --path:deps/nuigi/vendor/nimfreetype --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

include ../../modules/sdl_platform/sdl_platform

import std/unittest
import nuigi/widgets/collapsing_header
import nuigi/rendering/render2d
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

proc newTestGpuPlatform(): SdlPlatform =
  ## Offscreen SDL GPU platform (no window/swapchain needed for rendering).
  when defined(linux):
    let gpu = createGPUDevice(render2DShaderFormat, false, "vulkan")
  else:
    let gpu = createGPUDevice(render2DShaderFormat, false, "direct3d12")
  doAssert gpu != nil
  result = SdlPlatform(gpu: gpu)
  doAssert result.fontRender.init({FontRenderFlag.PixelSnapping, FontRenderFlag.SubpixelPhasing})
  doAssert result.render2D.initRender2D(result.fontRender.addr, gpu,
    shaderDirectory = findShaderDirectory())

proc deinitTestGpuPlatform(platform: SdlPlatform) =
  if platform.nuiInitialized:
    platform.nui.clearWidgetCaches()
  discard waitForGPUIdle(platform.gpu)
  platform.render2D.deinitRender2D()
  destroyGPUDevice(platform.gpu)
  platform.gpu = nil
  platform.fontRender.deinit()

proc renderTestFrame(platform: SdlPlatform, width, height: uint32) =
  ## Render the built UI frame into the main target with an opaque black
  ## background, mirroring renderNui without window-dependent text input sync.
  doAssert platform.render2D.beginRender(nil, width, height, sample_count = GPU_SAMPLECOUNT_1)
  platform.render2D.clear()
  var background: array[6, Render2DVertex]
  let w = width.float32
  let h = height.float32
  background[0] = Render2DVertex(x: 0, y: 0, a: 1)
  background[1] = Render2DVertex(x: w, y: 0, a: 1)
  background[2] = Render2DVertex(x: w, y: h, a: 1)
  background[3] = Render2DVertex(x: 0, y: 0, a: 1)
  background[4] = Render2DVertex(x: w, y: h, a: 1)
  background[5] = Render2DVertex(x: 0, y: h, a: 1)
  doAssert platform.render2D.drawVertices(background)
  platform.renderNuiCommands()
  doAssert platform.render2D.endRender()

suite "SDL text clipping":
  test "fractional masks preserve pixel-snapped Ubuntu underscores":
    require sdl3.init(INIT_VIDEO)
    defer: sdl3.quit()
    let platform = newTestGpuPlatform()
    defer: deinitTestGpuPlatform(platform)
    setActivePlatform(platform)
    defer: setActivePlatform(nil)
    let font = platform.fontRender.addFontFace("fonts/Ubuntu/Ubuntu-Regular.ttf")
    require font >= 0
    let arrangement = platform.fontRender.arrangeText("_", 14, font)
    let glyphMesh = platform.fontRender.buildTextMesh(arrangement, nuiMath.vec2(4, 5.5),
      nuiMath.vec2(0, 0), rgba(1, 1, 1, 1), identityAffine2())
    require glyphMesh.count > 0
    for mesh in [false, true]:
      platform.nui = newBuilder(uiSdlArrangeText, uiSdlBuildTextMesh)
      platform.nui.fontAtlasImageId = cast[UiImageId](platform.render2D.fontTexture)
      discard platform.nui.beginUiFrame(64, 64)
      platform.nui.node:
        discard platform.nui.position(4, 5.5).size(arrangement.size.x, arrangement.size.y).maskChildren()
        platform.nui.node:
          discard platform.nui.fit().fontId(font).fontSize(14).textColor(rgba(1, 1, 1, 1)).text("_")
      platform.nui.node:
        discard platform.nui.position(24, 5.5).fit().fontId(font).fontSize(14).textColor(rgba(1, 1, 1, 1)).text("_")
      platform.nui.node:
        discard platform.nui.position(40.5, 32.5).size(10, 10).maskChildren()
        platform.nui.node:
          discard platform.nui.size(20, 20).fillBackground().backgroundColor(rgba(1, 0, 0, 1))
      platform.nui.endUiFrame(buildMeshRenderCommands = mesh)
      platform.renderTestFrame(64, 64)
      let pixels = platform.readUiSurface()
      require pixels != nil
      var visible = 0
      for y in 0..<30:
        for x in 0..<10:
          var r1, g1, b1, a1, r2, g2, b2, a2: uint8
          require pixels.readSurfacePixel((4 + x).cint, y.cint, r1, g1, b1, a1)
          require pixels.readSurfacePixel((24 + x).cint, y.cint, r2, g2, b2, a2)
          if r2 > 0: inc visible
          check (r1, g1, b1, a1) == (r2, g2, b2, a2)
      check visible > 0
      var r, g, b, a: uint8
      require pixels.readSurfacePixel(50, 42, r, g, b, a)
      check r > 0
      require pixels.readSurfacePixel(51, 42, r, g, b, a)
      check r == 0
      require pixels.readSurfacePixel(50, 43, r, g, b, a)
      check r == 0
      destroySurface(pixels)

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

  test "cache capture restores targets, composites alpha, and keeps chevrons stationary":
    require sdl3.init(INIT_VIDEO)
    defer: sdl3.quit()
    let platform = newTestGpuPlatform()
    defer: deinitTestGpuPlatform(platform)
    var mainTarget: GPUTexture
    for mesh in [false, true]:
      platform.nui = newBuilder(measureSdlCacheText)
      platform.nui.createCacheTextureFn = createNuiCacheTexture
      platform.nui.freeCacheTextureFn = freeNuiCacheTexture
      platform.nui.cacheTextureUserData = cast[pointer](platform)
      var rootId: UiNodeId
      for frame in 0 ..< 3:
        discard platform.nui.beginUiFrame(64, 64)
        platform.nui.node:
          discard platform.nui.size(20, 20).position(10, 10)
            .fillBackground().backgroundColor(rgba(1.0, 0.0, 0.0, 0.5))
          rootId = platform.nui.currentNode.id
          let hit = platform.nui.reuseCachedNode(dirty = frame == 2)
          check hit == (frame == 1)
          if not hit:
            platform.nui.node:
              discard platform.nui.size(1, 1)
        platform.nui.endUiFrame(buildMeshRenderCommands = mesh)
        let rootIndex = platform.nui.currentNodeIndex(rootId)
        check UseCachedTexture in platform.nui.frame.nodes[rootIndex].flags
        platform.renderTestFrame(64, 64)
        # Cache captures must restore the main frame target afterwards.
        if mainTarget == nil:
          mainTarget = platform.render2D.target
        check platform.render2D.target == mainTarget
        let pixels = platform.readUiSurface()
        require pixels != nil
        var r, g, b, a: uint8
        require pixels.readSurfacePixel(15, 15, r, g, b, a)
        check r.int in 126 .. 129
        check g == 0 and b == 0 and a == 255
        require pixels.readSurfacePixel(40, 15, r, g, b, a)
        check r == 0 and g == 0 and b == 0 and a == 255
        destroySurface(pixels)
      platform.nui.clearWidgetCaches()
    for mesh in [false, true]:
      platform.nui = newBuilder(measureSdlCacheText)
      platform.nui.createCacheTextureFn = createNuiCacheTexture
      platform.nui.freeCacheTextureFn = freeNuiCacheTexture
      platform.nui.cacheTextureUserData = cast[pointer](platform)
      var expanded = false
      platform.nui.themeTextStyle(UiStyleIndexHeaderText)[].textColor = rgba(1, 1, 1, 1)
      platform.nui.themeStyle(UiStyleIndexHeader)[].fillColor = rgba(0, 0, 0, 1)
      var reference: seq[uint32]
      var hits = 0
      var captures = 0
      for frame in 0 ..< 16:
        platform.nui.cachingEnabled = frame mod 4 != 3
        discard platform.nui.beginUiFrame(64, 64)
        var rootIndex = -1
        platform.nui.node:
          rootIndex = platform.nui.currentNodeIndex
          discard platform.nui.size(40, 30).position(10, 10)
          if platform.nui.reuseCachedNode(dirty = frame mod 4 == 2):
            inc hits
          else:
            platform.nui.collapsingHeader("Changes", expanded):
              discard
        platform.nui.endUiFrame(buildMeshRenderCommands = mesh)
        if UseCachedTexture in platform.nui.frame.nodes[rootIndex].flags:
          inc captures
        platform.renderTestFrame(64, 64)
        let pixels = platform.readUiSurface()
        require pixels != nil
        var snapshot: seq[uint32]
        var visible = 0
        # Compare the icon, not the header background or text.
        for y in 13 ..< 27:
          for x in 13 ..< 27:
            var r, g, b, a: uint8
            require pixels.readSurfacePixel(x.cint, y.cint, r, g, b, a)
            snapshot.add (r.uint32 shl 16) or (g.uint32 shl 8) or b.uint32
            if r > 128 and g > 128 and b > 128:
              inc visible
        require visible > 0
        if frame == 0:
          reference = snapshot
        else:
          check snapshot == reference
        destroySurface(pixels)
      check hits > 0
      check captures > 0
      platform.nui.clearWidgetCaches()
