when not defined(emscripten):
  {.error: "browser_main requires Emscripten".}

import std/os
import results
import prof
import misc/[custom_async, custom_logger, timer, util]
import app_options, platform, scripting_api, service
import app/app
import sdl_platform/sdl_platform
import stats, event_service

{.push warning[UnusedImport]: off.}
import malebolgia, view, vcs, config_provider, config_component, core_settings
{.pop.}

proc emscripten_set_main_loop(callback: proc() {.cdecl.}, fps: cint,
    simulateInfiniteLoop: cint) {.importc, header: "<emscripten.h>".}
proc emscripten_cancel_main_loop() {.importc, header: "<emscripten.h>".}
proc emscripten_get_main_loop_timing(mode, value: ptr cint) {.
  importc, header: "<emscripten.h>".}
proc emscripten_set_main_loop_timing(mode, value: cint): cint {.
  importc, header: "<emscripten.h>".}
proc emscripten_run_script_string(script: cstring): cstring {.
  importc, header: "<emscripten.h>".}

const EM_TIMING_RAF = 1.cint

logCategory "browser-main"

let startupTimer = startTimer()

when defined(allowConsoleLogger):
  logger().enableConsoleLogger()

let urlOptions = browserAppOptions($emscripten_run_script_string("window.location.search"))
if urlOptions.isErr:
  log lvlError, "Invalid browser startup options: ", urlOptions.error.msg, ". Using browser defaults."
  gAppOptions = browserAppOptions("").get
else:
  gAppOptions = urlOptions.get

try:
  setCurrentDir("/home/web_user")
except OSError as e:
  log lvlError, "Failed to open browser home workspace: ", e.msg
  quit(1)

let plat = newSdlPlatform()
plat.backend = Backend.Gui
gServices.addBuiltinServices()
gServices.getServiceChecked(PlatformService).setPlatform(plat)

import module_imports
initModules()
plat.init(gAppOptions)

var browserApp: AppBase
var browserAppFuture: Future[AppBase].Raising([])
var shutdownFuture: Future[void].Raising([])
var frameIndex = 0
var lastFrameTime = startTimer()

proc stopBrowser() =
  emscripten_cancel_main_loop()
  plat.deinit()
  shutdownModules()
  logger().flush()

proc browserTick() {.cdecl.} =
  try:
    gAsyncFrameTimer = startTimer()
    poll(maxPollTimeMs = 8)

    if shutdownFuture != nil:
      if shutdownFuture.finished:
        stopBrowser()
      return

    if browserApp == nil:
      if browserAppFuture == nil:
        case gServices.initializationState()
        of Failed:
          log lvlError, "Browser startup failed: a service could not be initialized"
          stopBrowser()
          return
        of Running:
          browserAppFuture = newApp(Backend.Gui, plat, gServices, gAppOptions)
        else:
          return
      if not browserAppFuture.finished:
        return
      browserApp = browserAppFuture.read()
      lastFrameTime = startTimer()
      plat.requestedRender = true

    if browserApp.closeRequested:
      shutdownFuture = browserApp.shutdown()
      return

    plat.deltaTime = lastFrameTime.elapsed.float
    lastFrameTime = startTimer()
    plat.frameTimer = startTimer()
    if plat.processEvents() > 0:
      plat.lastEventTime = startTimer()
    gServices.tick()

    browserApp.frameTimer = startTimer()
    plat.onPreRender.invoke(plat)
    getServiceChecked(EventService).emit("platform/prerender", "")
    let rerender = plat.requestedRender or plat.shouldRender()
    if rerender:
      plat.requestedRender = false
      plat.beginNuiFrame()
      browserApp.render(frameIndex)
      plat.endNuiFrame()
    plat.render(rerender)

    # SDL applies pending swap intervals on its first event pump, changing the scheduler.
    var timingMode, timingValue: cint
    emscripten_get_main_loop_timing(addr timingMode, addr timingValue)
    if timingMode != EM_TIMING_RAF or timingValue != 1:
      if emscripten_set_main_loop_timing(EM_TIMING_RAF, 1) != 0:
        log lvlError, "Failed to restore browser requestAnimationFrame scheduling"
        stopBrowser()
        return

    if not browserApp.firstRenderDone:
      if getServices().getService(StatsService).getSome(stats):
        stats.add("Startup Time", startupTimer.elapsed.ms.int, "ms")
      browserApp.loadPlugins()
      browserApp.firstRenderDone = true
    inc frameIndex
    logger().flush()
  except CatchableError as e:
    log lvlError, "Browser frame failed: ", e.msg
    stopBrowser()

emscripten_set_main_loop(browserTick, 0, 1)
