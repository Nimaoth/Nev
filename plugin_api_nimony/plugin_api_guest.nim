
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
import
  types

export
  types

import
  channel

export
  channel

import
  layout

export
  layout

import
  render

export
  render

import
  core

export
  core

proc initPlugin(): void
proc initPluginExported(): void {.exportc: "init_plugin".} =
  initPlugin()

proc handleCommand(fun: uint32; data: uint32; arguments: WitString): WitString
var handleCommandRetArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
    0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
proc handleCommandExported(a0: uint32; a1: uint32; a2: int32; a3: int32): int32 {.
    exportc: "handle_command".} =
  var
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
    arguments: WitString = default(WitString)
  fun = convert(a0, uint32)
  data = convert(a1, uint32)
  arguments = ws(cast[ptr char](a2), a3)
  let res = handleCommand(fun, data, arguments)
  if res.len > 0:
    cast[ptr int32](handleCommandRetArea[0].addr)[] = cast[int32](res[0].addr)
  else:
    cast[ptr int32](handleCommandRetArea[0].addr)[] = 0.int32
  cast[ptr int32](handleCommandRetArea[4].addr)[] = cast[int32](res.len)
  cast[int32](handleCommandRetArea[0].addr)

proc handleViewRenderCallback(id: int32; fun: uint32; data: uint32): void
proc handleViewRenderCallbackExported(a0: int32; a1: uint32; a2: uint32): void {.
    exportc: "handle_view_render_callback".} =
  var
    id: int32 = default(int32)
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
  id = convert(a0, int32)
  fun = convert(a1, uint32)
  data = convert(a2, uint32)
  handleViewRenderCallback(id, fun, data)

proc handleChannelUpdate(fun: uint32; data: uint32; closed: bool): ChannelListenResponse
proc handleChannelUpdateExported(a0: uint32; a1: uint32; a2: bool): int8 {.
    exportc: "handle_channel_update".} =
  var
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
    closed: bool = default(bool)
  fun = convert(a0, uint32)
  data = convert(a1, uint32)
  closed = a2.bool
  cast[int8](handleChannelUpdate(fun, data, closed))

proc notifyTaskComplete(task: uint64; canceled: bool): void
proc notifyTaskCompleteExported(a0: uint64; a1: bool): void {.
    exportc: "notify_task_complete".} =
  var
    task: uint64 = default(uint64)
    canceled: bool = default(bool)
  task = convert(a0, uint64)
  canceled = a1.bool
  notifyTaskComplete(task, canceled)

proc handleMove(fun: uint32; data: uint32; text: uint32;
                selections: WitList[Selection]; count: int32; eol: bool): WitList[
    Selection]
var handleMoveRetArea: array[28, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
    0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
    0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
proc handleMoveExported(a0: uint32; a1: uint32; a2: uint32; a3: int32;
                        a4: int32; a5: int32; a6: bool): int32 {.
    exportc: "handle_move".} =
  var
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
    text: uint32 = default(uint32)
    selections: WitList[Selection] = default(WitList[Selection])
    count: int32 = default(int32)
    eol: bool = default(bool)
  fun = convert(a0, uint32)
  data = convert(a1, uint32)
  text = convert(a2, uint32)
  selections = wl(cast[ptr typeof(selections[0])](a3), a4)
  count = convert(a5, int32)
  eol = a6.bool
  let res = handleMove(fun, data, text, selections, count, eol)
  if res.len > 0:
    cast[ptr int32](handleMoveRetArea[0].addr)[] = cast[int32](res[0].addr)
  else:
    cast[ptr int32](handleMoveRetArea[0].addr)[] = 0.int32
  cast[ptr int32](handleMoveRetArea[4].addr)[] = cast[int32](res.len)
  cast[int32](handleMoveRetArea[0].addr)

proc savePluginState(): WitList[uint8]
var savePluginStateRetArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
    0'u8, 0'u8, 0'u8]
proc savePluginStateExported(): int32 {.exportc: "save_plugin_state".} =
  let res = savePluginState()
  if res.len > 0:
    cast[ptr int32](savePluginStateRetArea[0].addr)[] = cast[int32](res[0].addr)
  else:
    cast[ptr int32](savePluginStateRetArea[0].addr)[] = 0.int32
  cast[ptr int32](savePluginStateRetArea[4].addr)[] = cast[int32](res.len)
  cast[int32](savePluginStateRetArea[0].addr)

proc loadPluginState(state: WitList[uint8]): void
proc loadPluginStateExported(a0: int32; a1: int32): void {.
    exportc: "load_plugin_state".} =
  var state: WitList[uint8] = default(WitList[uint8])
  state = wl(cast[ptr typeof(state[0])](a0), a1)
  loadPluginState(state)

proc handleEvent(fun: uint32; data: uint32; event: WitString; payload: WitString): void
proc handleEventExported(a0: uint32; a1: uint32; a2: int32; a3: int32;
                         a4: int32; a5: int32): void {.exportc: "handle_event".} =
  var
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
    event: WitString = default(WitString)
    payload: WitString = default(WitString)
  fun = convert(a0, uint32)
  data = convert(a1, uint32)
  event = ws(cast[ptr char](a2), a3)
  payload = ws(cast[ptr char](a4), a5)
  handleEvent(fun, data, event, payload)

proc handleTextOverlayRender(fun: uint32; data: uint32; id: int64; size: Vec2f;
                             offset: int32): uint64
proc handleTextOverlayRenderExported(a0: uint32; a1: uint32; a2: int64;
                                     a3: float32; a4: float32; a5: int32): uint64 {.
    exportc: "handle_text_overlay_render".} =
  var
    fun: uint32 = default(uint32)
    data: uint32 = default(uint32)
    id: int64 = default(int64)
    size: Vec2f = default(Vec2f)
    offset: int32 = default(int32)
  fun = convert(a0, uint32)
  data = convert(a1, uint32)
  id = convert(a2, int64)
  size.x = convert(a3, float32)
  size.y = convert(a4, float32)
  offset = convert(a5, int32)
  cast[uint64](handleTextOverlayRender(fun, data, id, size, offset))
