
{.push, hint[DuplicateModuleImport]: off.}
import
  std / [options]

from std / unicode import Rune

{.feature: "assumeSync".}
{.feature: "lenientnils".}
{.feature: "varToverloads".}
import
  wit_types, wit_runtime

{.pop.}
type
  Platform* = enum
    Gui = "gui", Tui = "tui"
  BackgroundExecutor* = enum
    Thread = "thread", ThreadPool = "thread-pool"
proc coreApiVersionImported(): int32 {.importc: "nev:plugins/core.api-version".}
proc apiVersion*(): int32 {.nodestroy.} =
  ## Returns the plugin API version this plugin is using.
  ## 0 means the latest version, 1 or bigger means a specific version.
  result = default(int32)
  let res = coreApiVersionImported()
  result = convert(res, int32)

proc coreGetTimeImported(): float64 {.importc: "nev:plugins/core.get-time".}
proc getTime*(): float64 {.nodestroy.} =
  ## Returns the time in milliseconds since the plugin was loaded. Returns 0 if the plugin has no 'time' permission.
  result = default(float64)
  let res = coreGetTimeImported()
  result = convert(res, float64)

proc coreGetPlatformImported(): int8 {.importc: "nev:plugins/core.get-platform".}
proc getPlatform*(): Platform {.nodestroy.} =
  ## Returns what kind platform the app is running on. E.g. 'terminal' or 'gui'
  result = default(Platform)
  let res = coreGetPlatformImported()
  result = cast[Platform](res)

proc coreIsMainThreadImported(): bool {.importc: "nev:plugins/core.is-main-thread".}
proc isMainThread*(): bool {.nodestroy.} =
  ## Returns true if this plugin is running on the main thread. Some APIs are not available when not on the main thread.
  result = default(bool)
  let res = coreIsMainThreadImported()
  result = res.bool

proc coreGetArgumentsImported(a0: int32): void {.
    importc: "nev:plugins/core.get-arguments".}
proc getArguments*(): WitString {.nodestroy.} =
  ## Returns the arguments this plugin instance was created with.
  result = default(WitString)
  var retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
  coreGetArgumentsImported(cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc coreSpawnBackgroundImported(a0: int32; a1: int32; a2: int8): void {.
    importc: "nev:plugins/core.spawn-background".}
proc spawnBackground*(args: WitString; executor: BackgroundExecutor): void {.
    nodestroy.} =
  ## Creates another instance of the plugin running in a background thread. 'args' is available in the new instance
  ## using the 'get-arguments' function
  var
    arg0: int32
    arg1: int32
    arg2: int8
  if args.len > 0:
    arg0 = cast[int32](args[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](args.len)
  arg2 = cast[int8](executor)
  coreSpawnBackgroundImported(arg0, arg1, arg2)

proc coreFinishBackgroundImported(): void {.
    importc: "nev:plugins/core.finish-background".}
proc finishBackground*(): void {.nodestroy.} =
  ## Destroy the current plugin instance.
  coreFinishBackgroundImported()

proc coreSleepAsyncImported(a0: uint64; a1: uint32): void {.
    importc: "nev:plugins/core.sleep-async".}
proc sleepAsync*(task: uint64; milliseconds: uint32): void {.nodestroy.} =
  var
    arg0: uint64
    arg1: uint32
  arg0 = task
  arg1 = milliseconds
  coreSleepAsyncImported(arg0, arg1)
