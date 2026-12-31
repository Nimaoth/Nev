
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

import
  layout

type
  ## Shared handle to a custom render view
  RenderView* = object
    handle*: int32
  TextureFormat* = enum
    Rgba8 = "rgba8", Rgba32 = "rgba32"
proc renderRenderViewDrop(a: int32): void {.
    importc: "nev:plugins/render.[resource-drop]render-view".}
proc `=copy`*(a: var RenderView; b: RenderView) {.error.}
proc `=destroy`*(a: RenderView) =
  if a.handle != 0:
    renderRenderViewDrop(a.handle - 1)

proc `=wasMoved`(a: var RenderView) =
  a.handle = 0

proc renderNewRenderViewImported(): int32 {.
    importc: "nev:plugins/render.[constructor]render-view".}
proc newRenderView*(): RenderView {.nodestroy.} =
  result = default(RenderView)
  let res = renderNewRenderViewImported()
  result.handle = res + 1

proc renderRenderViewFromUserIdImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[static]render-view.from-user-id".}
proc renderViewFromUserId*(id: WitString): Option[RenderView] {.nodestroy.} =
  ## Try to create a handle to an existing render view with the given user id.
  result = default(Option[RenderView])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  if id.len > 0:
    arg0 = cast[int32](id[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](id.len)
  renderRenderViewFromUserIdImported(arg0, arg1,
                                     cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: RenderView = default(RenderView)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc renderRenderViewFromViewImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[static]render-view.from-view".}
proc renderViewFromView*(v: View): Option[RenderView] {.nodestroy.} =
  ## Try to create a handle to an existing render view from a 'view'.
  result = default(Option[RenderView])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = v.id
  renderRenderViewFromViewImported(arg0, cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: RenderView = default(RenderView)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc renderViewImported(a0: int32): int32 {.
    importc: "nev:plugins/render.[method]render-view.view".}
proc view*(self: RenderView): View {.nodestroy.} =
  ## Returns the raw view handle.
  result = default(View)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = renderViewImported(arg0)
  result.id = convert(res, int32)

proc renderIdImported(a0: int32): int32 {.
    importc: "nev:plugins/render.[method]render-view.id".}
proc id*(self: RenderView): int32 {.nodestroy.} =
  ## Returns the unique id of the view. This id is not stable across sessions.
  result = default(int32)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = renderIdImported(arg0)
  result = convert(res, int32)

proc renderSizeImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[method]render-view.size".}
proc size*(self: RenderView): Vec2f {.nodestroy.} =
  ## Returns the size in pixels the view currently has. In the terminal one pixel is one character.
  result = default(Vec2f)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  renderSizeImported(arg0, cast[int32](retArea[0].addr))
  result.x = convert(cast[ptr float32](retArea[0].addr)[], float32)
  result.y = convert(cast[ptr float32](retArea[4].addr)[], float32)

proc renderKeyDownImported(a0: int32; a1: int64): bool {.
    importc: "nev:plugins/render.[method]render-view.key-down".}
proc keyDown*(self: RenderView; key: int64): bool {.nodestroy.} =
  ## Returns whether the given key is currently pressed.
  result = default(bool)
  var
    arg0: int32
    arg1: int64
  arg0 = cast[int32](self.handle - 1)
  arg1 = key
  let res = renderKeyDownImported(arg0, arg1)
  result = res.bool

proc renderMousePosImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[method]render-view.mouse-pos".}
proc mousePos*(self: RenderView): Vec2f {.nodestroy.} =
  ## Returns the mouse position relative to the position of the view. (0, 0) is in the top left corner.
  result = default(Vec2f)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  renderMousePosImported(arg0, cast[int32](retArea[0].addr))
  result.x = convert(cast[ptr float32](retArea[0].addr)[], float32)
  result.y = convert(cast[ptr float32](retArea[4].addr)[], float32)

proc renderMouseDownImported(a0: int32; a1: int64): bool {.
    importc: "nev:plugins/render.[method]render-view.mouse-down".}
proc mouseDown*(self: RenderView; button: int64): bool {.nodestroy.} =
  ## Returns whether the given mouse button is pressed.
  result = default(bool)
  var
    arg0: int32
    arg1: int64
  arg0 = cast[int32](self.handle - 1)
  arg1 = button
  let res = renderMouseDownImported(arg0, arg1)
  result = res.bool

proc renderScrollDeltaImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[method]render-view.scroll-delta".}
proc scrollDelta*(self: RenderView): Vec2f {.nodestroy.} =
  ## Returns how much the mouse was scrolled this frame.
  result = default(Vec2f)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  renderScrollDeltaImported(arg0, cast[int32](retArea[0].addr))
  result.x = convert(cast[ptr float32](retArea[0].addr)[], float32)
  result.y = convert(cast[ptr float32](retArea[4].addr)[], float32)

proc renderSetRenderIntervalImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[method]render-view.set-render-interval".}
proc setRenderInterval*(self: RenderView; ms: int32): void {.nodestroy.} =
  ## Specify how often the view should render. -1 means don't render in a timer, 0 means render every frame,
  ## a number bigger than 0 specifies the interval in milliseconds.
  var
    arg0: int32
    arg1: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = ms
  renderSetRenderIntervalImported(arg0, arg1)

proc renderSetRenderCommandsRawImported(a0: int32; a1: uint32; a2: uint32): void {.
    importc: "nev:plugins/render.[method]render-view.set-render-commands-raw".}
proc setRenderCommandsRaw*(self: RenderView; buffer: uint32; len: uint32): void {.
    nodestroy.} =
  ## Set the render commands used for the next render. 'buffer' is a pointer to a buffer of encoded render commands,
  ## 'len' is the length of the buffer in bytes.
  var
    arg0: int32
    arg1: uint32
    arg2: uint32
  arg0 = cast[int32](self.handle - 1)
  arg1 = buffer
  arg2 = len
  renderSetRenderCommandsRawImported(arg0, arg1, arg2)

proc renderSetRenderCommandsImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[method]render-view.set-render-commands".}
proc setRenderCommands*(self: RenderView; data: WitList[uint8]): void {.
    nodestroy.} =
  ## Set the render commands used for the next render. 'data' contains encoded render commands.
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if data.len > 0:
    arg1 = cast[int32](data[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](data.len)
  renderSetRenderCommandsImported(arg0, arg1, arg2)

proc renderSetRenderWhenInactiveImported(a0: int32; a1: bool): void {.
    importc: "nev:plugins/render.[method]render-view.set-render-when-inactive".}
proc setRenderWhenInactive*(self: RenderView; enabled: bool): void {.nodestroy.} =
  ## Enable rendering while the view is inactive (but still visible).
  var
    arg0: int32
    arg1: bool
  arg0 = cast[int32](self.handle - 1)
  arg1 = enabled
  renderSetRenderWhenInactiveImported(arg0, arg1)

proc renderSetPreventThrottlingImported(a0: int32; a1: bool): void {.
    importc: "nev:plugins/render.[method]render-view.set-prevent-throttling".}
proc setPreventThrottling*(self: RenderView; enabled: bool): void {.nodestroy.} =
  ## When enabled the view prevents the editor from throttling the frame rate after a few seconds. This requires
  ## the view to also be rendered regularly, using e.g. 'set-render-interval' or but marking it dirty regularly.
  var
    arg0: int32
    arg1: bool
  arg0 = cast[int32](self.handle - 1)
  arg1 = enabled
  renderSetPreventThrottlingImported(arg0, arg1)

proc renderSetUserIdImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[method]render-view.set-user-id".}
proc setUserId*(self: RenderView; id: WitString): void {.nodestroy.} =
  ## Sets the user id of this view.
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if id.len > 0:
    arg1 = cast[int32](id[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](id.len)
  renderSetUserIdImported(arg0, arg1, arg2)

proc renderGetUserIdImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/render.[method]render-view.get-user-id".}
proc getUserId*(self: RenderView): WitString {.nodestroy.} =
  ## Returns the user id of this view.
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  renderGetUserIdImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc renderMarkDirtyImported(a0: int32): void {.
    importc: "nev:plugins/render.[method]render-view.mark-dirty".}
proc markDirty*(self: RenderView): void {.nodestroy.} =
  ## Trigger a render for this view.
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  renderMarkDirtyImported(arg0)

proc renderSetRenderCallbackImported(a0: int32; a1: uint32; a2: uint32): void {.
    importc: "nev:plugins/render.[method]render-view.set-render-callback".}
proc setRenderCallback*(self: RenderView; fun: uint32; data: uint32): void {.
    nodestroy.} =
  ## Sets the callback which wil be called before rendering. This can be used to set the render commands.
  ## 'fun' is a pointer to a function with signature func(id: s32, data: u32). Data is an arbitrary number
  ## which will be passed to the callback unchanged. It can be used as e.g. a pointer to some data.
  var
    arg0: int32
    arg1: uint32
    arg2: uint32
  arg0 = cast[int32](self.handle - 1)
  arg1 = fun
  arg2 = data
  renderSetRenderCallbackImported(arg0, arg1, arg2)

proc renderSetModesImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[method]render-view.set-modes".}
proc setModes*(self: RenderView; modes: WitList[WitString]): void {.nodestroy.} =
  ## Set the list of input modes. This controls which keybindings are available while the view is active.
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if modes.len > 0:
    arg1 = cast[int32](modes[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](modes.len)
  renderSetModesImported(arg0, arg1, arg2)

proc renderAddModeImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[method]render-view.add-mode".}
proc addMode*(self: RenderView; mode: WitString): void {.nodestroy.} =
  ## Add a mode to the input modes. This controls which keybindings are available while the view is active.
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if mode.len > 0:
    arg1 = cast[int32](mode[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](mode.len)
  renderAddModeImported(arg0, arg1, arg2)

proc renderRemoveModeImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/render.[method]render-view.remove-mode".}
proc removeMode*(self: RenderView; mode: WitString): void {.nodestroy.} =
  ## Remove a mode from the input modes. This controls which keybindings are available while the view is active.
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if mode.len > 0:
    arg1 = cast[int32](mode[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](mode.len)
  renderRemoveModeImported(arg0, arg1, arg2)

proc renderCreateTextureImported(a0: int32; a1: int32; a2: uint32; a3: int8;
                                 a4: bool): uint64 {.
    importc: "nev:plugins/render.create-texture".}
proc createTexture*(width: int32; height: int32; data: uint32;
                    format: TextureFormat; dynamic: bool): uint64 {.nodestroy.} =
  result = default(uint64)
  var
    arg0: int32
    arg1: int32
    arg2: uint32
    arg3: int8
    arg4: bool
  arg0 = width
  arg1 = height
  arg2 = data
  arg3 = cast[int8](format)
  arg4 = dynamic
  let res = renderCreateTextureImported(arg0, arg1, arg2, arg3, arg4)
  result = convert(res, uint64)

proc renderCreateTextureBufferImported(a0: int32; a1: int32; a2: int32;
                                       a3: uint32; a4: int8; a5: bool): uint64 {.
    importc: "nev:plugins/render.create-texture-buffer".}
proc createTextureBuffer*(width: int32; height: int32; data: SharedBuffer;
                          offset: uint32; format: TextureFormat; dynamic: bool): uint64 {.
    nodestroy.} =
  result = default(uint64)
  var
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: uint32
    arg4: int8
    arg5: bool
  arg0 = width
  arg1 = height
  arg2 = cast[int32](data.handle - 1)
  arg3 = offset
  arg4 = cast[int8](format)
  arg5 = dynamic
  let res = renderCreateTextureBufferImported(arg0, arg1, arg2, arg3, arg4, arg5)
  result = convert(res, uint64)

proc renderUpdateTextureImported(a0: uint64; a1: int32; a2: int32; a3: uint32;
                                 a4: int8): void {.
    importc: "nev:plugins/render.update-texture".}
proc updateTexture*(id: uint64; width: int32; height: int32; data: uint32;
                    format: TextureFormat): void {.nodestroy.} =
  var
    arg0: uint64
    arg1: int32
    arg2: int32
    arg3: uint32
    arg4: int8
  arg0 = id
  arg1 = width
  arg2 = height
  arg3 = data
  arg4 = cast[int8](format)
  renderUpdateTextureImported(arg0, arg1, arg2, arg3, arg4)

proc renderUpdateTextureBufferImported(a0: uint64; a1: int32; a2: int32;
                                       a3: int32; a4: uint32; a5: int8): void {.
    importc: "nev:plugins/render.update-texture-buffer".}
proc updateTextureBuffer*(id: uint64; width: int32; height: int32;
                          data: SharedBuffer; offset: uint32;
                          format: TextureFormat): void {.nodestroy.} =
  var
    arg0: uint64
    arg1: int32
    arg2: int32
    arg3: int32
    arg4: uint32
    arg5: int8
  arg0 = id
  arg1 = width
  arg2 = height
  arg3 = cast[int32](data.handle - 1)
  arg4 = offset
  arg5 = cast[int8](format)
  renderUpdateTextureBufferImported(arg0, arg1, arg2, arg3, arg4, arg5)

proc renderDeleteTextureImported(a0: uint64): void {.
    importc: "nev:plugins/render.delete-texture".}
proc deleteTexture*(id: uint64): void {.nodestroy.} =
  var arg0: uint64
  arg0 = id
  renderDeleteTextureImported(arg0)
