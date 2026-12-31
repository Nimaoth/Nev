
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
  ## Represents a cursor in a text editor. Line and column are both zero based.
  ## The column is in bytes.
  Cursor* = object
    line*: int32
    column*: int32
  ## The column of 'last' is exclusive.
  Selection* = object
    first*: Cursor
    last*: Cursor
  Vec2f* = object
    x*: float32
    y*: float32
  Rect* = object
    pos*: Vec2f
    size*: Vec2f
  ActiveEditorFlag* = enum
    IncludeCommandLine = "include-command-line",
    IncludePopups = "include-popups"
  ActiveEditorFlags* = set[ActiveEditorFlag]
  Lamport* = object
    replicaId*: uint16
    value*: uint32
  Bias* = enum
    Left = "left", Right = "right"
  OverlayRenderLocation* = enum
    Inline = "inline", Below = "below", Above = "above"
  Anchor* = object
    timestamp*: Lamport
    offset*: uint32
    bias*: Bias
  ## Shared reference to a byte buffer. The data is stored in the editor, not in the plugin, so shared buffers
  ## can be used to efficiently share data with another plugin or another thread.
  ## Buffers are reference counted internally, and this resource also affects that reference count.
  SharedBuffer* = object
    handle*: int32
  ## Shared reference to a rope. The rope data is stored in the editor, not in the plugin, so ropes
  ## can be used to efficiently access any document content or share a string with another plugin.
  ## Ropes are reference counted internally, and this resource also affects that reference count.
  Rope* = object
    handle*: int32
  ## Non-owning handle to an editor.
  Editor* = object
    id*: uint64
  ## Non-owning handle to a text editor.
  TextEditor* = object
    id*: uint64
  ## Non-owning handle to a document.
  Document* = object
    id*: uint64
  ## Non-owning handle to a text document.
  TextDocument* = object
    id*: uint64
  Task* = object
    id*: uint64
proc typesSharedBufferDrop(a: int32): void {.
    importc: "nev:plugins/types.[resource-drop]shared-buffer".}
proc `=copy`*(a: var SharedBuffer; b: SharedBuffer) {.error.}
proc `=destroy`*(a: SharedBuffer) =
  if a.handle != 0:
    typesSharedBufferDrop(a.handle - 1)

proc `=wasMoved`(a: var SharedBuffer) =
  a.handle = 0

proc typesRopeDrop(a: int32): void {.importc: "nev:plugins/types.[resource-drop]rope".}
proc `=copy`*(a: var Rope; b: Rope) {.error.}
proc `=destroy`*(a: Rope) =
  if a.handle != 0:
    typesRopeDrop(a.handle - 1)

proc `=wasMoved`(a: var Rope) =
  a.handle = 0

proc typesNewSharedBufferImported(a0: int64): int32 {.
    importc: "nev:plugins/types.[constructor]shared-buffer".}
proc newSharedBuffer*(size: int64): SharedBuffer {.nodestroy.} =
  result = default(SharedBuffer)
  var arg0: int64
  arg0 = size
  let res = typesNewSharedBufferImported(arg0)
  result.handle = res + 1

proc typesCloneRefImported(a0: int32): int32 {.
    importc: "nev:plugins/types.[method]shared-buffer.clone-ref".}
proc cloneRef*(self: SharedBuffer): SharedBuffer {.nodestroy.} =
  result = default(SharedBuffer)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesCloneRefImported(arg0)
  result.handle = res + 1

proc typesLenImported(a0: int32): int64 {.
    importc: "nev:plugins/types.[method]shared-buffer.len".}
proc len*(self: SharedBuffer): int64 {.nodestroy.} =
  result = default(int64)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesLenImported(arg0)
  result = convert(res, int64)

proc typesWriteStringImported(a0: int32; a1: int64; a2: int32; a3: int32): void {.
    importc: "nev:plugins/types.[method]shared-buffer.write-string".}
proc writeString*(self: SharedBuffer; index: int64; data: WitString): void {.
    nodestroy.} =
  var
    arg0: int32
    arg1: int64
    arg2: int32
    arg3: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = index
  if data.len > 0:
    arg2 = cast[int32](data[0].addr)
  else:
    arg2 = 0.int32
  arg3 = cast[int32](data.len)
  typesWriteStringImported(arg0, arg1, arg2, arg3)

proc typesWriteImported(a0: int32; a1: int64; a2: int32; a3: int32): void {.
    importc: "nev:plugins/types.[method]shared-buffer.write".}
proc write*(self: SharedBuffer; index: int64; data: WitList[uint8]): void {.
    nodestroy.} =
  var
    arg0: int32
    arg1: int64
    arg2: int32
    arg3: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = index
  if data.len > 0:
    arg2 = cast[int32](data[0].addr)
  else:
    arg2 = 0.int32
  arg3 = cast[int32](data.len)
  typesWriteImported(arg0, arg1, arg2, arg3)

proc typesReadIntoImported(a0: int32; a1: int64; a2: uint32; a3: int32): void {.
    importc: "nev:plugins/types.[method]shared-buffer.read-into".}
proc readInto*(self: SharedBuffer; index: int64; dst: uint32; len: int32): void {.
    nodestroy.} =
  var
    arg0: int32
    arg1: int64
    arg2: uint32
    arg3: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = index
  arg2 = dst
  arg3 = len
  typesReadIntoImported(arg0, arg1, arg2, arg3)

proc typesReadImported(a0: int32; a1: int64; a2: int32; a3: int32): void {.
    importc: "nev:plugins/types.[method]shared-buffer.read".}
proc read*(self: SharedBuffer; index: int64; len: int32): WitList[uint8] {.
    nodestroy.} =
  result = default(WitList[uint8])
  var
    retArea: array[24, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int64
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = index
  arg2 = len
  typesReadImported(arg0, arg1, arg2, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc typesSharedBufferOpenImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/types.[static]shared-buffer.open".}
proc sharedBufferOpen*(path: WitString): Option[SharedBuffer] {.nodestroy.} =
  result = default(Option[SharedBuffer])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  if path.len > 0:
    arg0 = cast[int32](path[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](path.len)
  typesSharedBufferOpenImported(arg0, arg1, cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: SharedBuffer = default(SharedBuffer)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc typesSharedBufferMountImported(a0: int32; a1: int32; a2: int32; a3: bool;
                                    a4: int32): void {.
    importc: "nev:plugins/types.[static]shared-buffer.mount".}
proc sharedBufferMount*(buffer: sink SharedBuffer; path: WitString; unique: bool): WitString {.
    nodestroy.} =
  result = default(WitString)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: bool
  arg0 = cast[int32](buffer.handle - 1)
  if path.len > 0:
    arg1 = cast[int32](path[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](path.len)
  arg3 = unique
  typesSharedBufferMountImported(arg0, arg1, arg2, arg3,
                                 cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc typesNewRopeImported(a0: int32; a1: int32): int32 {.
    importc: "nev:plugins/types.[constructor]rope".}
proc newRope*(content: WitString): Rope {.nodestroy.} =
  result = default(Rope)
  var
    arg0: int32
    arg1: int32
  if content.len > 0:
    arg0 = cast[int32](content[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](content.len)
  let res = typesNewRopeImported(arg0, arg1)
  result.handle = res + 1

proc typesCloneImported(a0: int32): int32 {.
    importc: "nev:plugins/types.[method]rope.clone".}
proc clone*(self: Rope): Rope {.nodestroy.} =
  ## Returns another reference to the same rope.
  result = default(Rope)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesCloneImported(arg0)
  result.handle = res + 1

proc typesBytesImported(a0: int32): int64 {.
    importc: "nev:plugins/types.[method]rope.bytes".}
proc bytes*(self: Rope): int64 {.nodestroy.} =
  ## Returns the number of bytes in the rope. This operation is cheap.
  result = default(int64)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesBytesImported(arg0)
  result = convert(res, int64)

proc typesRunesImported(a0: int32): int64 {.
    importc: "nev:plugins/types.[method]rope.runes".}
proc runes*(self: Rope): int64 {.nodestroy.} =
  ## Returns the number of UTF-8 code points. This operation is cheap.
  result = default(int64)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesRunesImported(arg0)
  result = convert(res, int64)

proc typesLinesImported(a0: int32): int64 {.
    importc: "nev:plugins/types.[method]rope.lines".}
proc lines*(self: Rope): int64 {.nodestroy.} =
  ## Returns the number of lines. This operation is cheap.
  result = default(int64)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = typesLinesImported(arg0)
  result = convert(res, int64)

proc typesTextImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/types.[method]rope.text".}
proc text*(self: Rope): WitString {.nodestroy.} =
  ## Returns the text of the rope as a string. This is expensive for large ropes.
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  typesTextImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc typesSliceImported(a0: int32; a1: int64; a2: int64; a3: bool): int32 {.
    importc: "nev:plugins/types.[method]rope.slice".}
proc slice*(self: Rope; a: int64; b: int64; inclusive: bool): Rope {.nodestroy.} =
  ## Returns a slice of the rope from 'a' to 'b'. 'a' and 'b' are byte indices, 'b' is inclusive if `inclusive` is true.
  ## This operation is cheap because it doesn't create a copy of the text.
  result = default(Rope)
  var
    arg0: int32
    arg1: int64
    arg2: int64
    arg3: bool
  arg0 = cast[int32](self.handle - 1)
  arg1 = a
  arg2 = b
  arg3 = inclusive
  let res = typesSliceImported(arg0, arg1, arg2, arg3)
  result.handle = res + 1

proc typesSliceSelectionImported(a0: int32; a1: int32; a2: int32; a3: int32;
                                 a4: int32; a5: bool): int32 {.
    importc: "nev:plugins/types.[method]rope.slice-selection".}
proc sliceSelection*(self: Rope; s: Selection; inclusive: bool): Rope {.
    nodestroy.} =
  ## Returns a slice of the rope from the given selection. 's.last' is inclusive if `inclusive` is true.
  ## This operation is cheap because it doesn't create a copy of the text.
  result = default(Rope)
  var
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: int32
    arg4: int32
    arg5: bool
  arg0 = cast[int32](self.handle - 1)
  arg1 = s.first.line
  arg2 = s.first.column
  arg3 = s.last.line
  arg4 = s.last.column
  arg5 = inclusive
  let res = typesSliceSelectionImported(arg0, arg1, arg2, arg3, arg4, arg5)
  result.handle = res + 1

proc typesFindImported(a0: int32; a1: int32; a2: int32; a3: int64; a4: int32): void {.
    importc: "nev:plugins/types.[method]rope.find".}
proc find*(self: Rope; sub: WitString; start: int64): Option[int64] {.nodestroy.} =
  ## Find the byte index of the sub string 'sub', starting the search at 'start'. The returned index is relative to the start of the rope, not 'start'.
  result = default(Option[int64])
  var
    retArea: array[24, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: int64
  arg0 = cast[int32](self.handle - 1)
  if sub.len > 0:
    arg1 = cast[int32](sub[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](sub.len)
  arg3 = start
  typesFindImported(arg0, arg1, arg2, arg3, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    var temp: int64 = default(int64)
    temp = convert(cast[ptr int64](retArea[8].addr)[], int64)
    result = temp.some

proc typesSlicePointsImported(a0: int32; a1: int32; a2: int32; a3: int32;
                              a4: int32): int32 {.
    importc: "nev:plugins/types.[method]rope.slice-points".}
proc slicePoints*(self: Rope; a: Cursor; b: Cursor): Rope {.nodestroy.} =
  ## Returns a slice of the rope from 'a' to 'b'. The column of 'b' is exclusive. Columns are in bytes.
  ## This operation is cheap because it doesn't create a copy of the text.
  result = default(Rope)
  var
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: int32
    arg4: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = a.line
  arg2 = a.column
  arg3 = b.line
  arg4 = b.column
  let res = typesSlicePointsImported(arg0, arg1, arg2, arg3, arg4)
  result.handle = res + 1

proc typesLineLengthImported(a0: int32; a1: int64): int64 {.
    importc: "nev:plugins/types.[method]rope.line-length".}
proc lineLength*(self: Rope; line: int64): int64 {.nodestroy.} =
  ## Return the length in bytes of the given line (0 based).
  result = default(int64)
  var
    arg0: int32
    arg1: int64
  arg0 = cast[int32](self.handle - 1)
  arg1 = line
  let res = typesLineLengthImported(arg0, arg1)
  result = convert(res, int64)

proc typesRuneAtImported(a0: int32; a1: int32; a2: int32): Rune {.
    importc: "nev:plugins/types.[method]rope.rune-at".}
proc runeAt*(self: Rope; a: Cursor): Rune {.nodestroy.} =
  ## /// Returns a slice of the rope from line 'a' to 'b'. 'b' is inclusive.
  ## /// This operation is cheap because it doesn't create a copy of the text.
  ## slice-lines: func(a: s64, b: s64) -> rope;
  result = default(Rune)
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = a.line
  arg2 = a.column
  let res = typesRuneAtImported(arg0, arg1, arg2)
  result = res.Rune

proc typesByteAtImported(a0: int32; a1: int32; a2: int32): uint8 {.
    importc: "nev:plugins/types.[method]rope.byte-at".}
proc byteAt*(self: Rope; a: Cursor): uint8 {.nodestroy.} =
  result = default(uint8)
  var
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = a.line
  arg2 = a.column
  let res = typesByteAtImported(arg0, arg1, arg2)
  result = convert(res, uint8)

proc typesFindAllImported(a0: int32; a1: int32; a2: int32; a3: int32): void {.
    importc: "nev:plugins/types.[method]rope.find-all".}
proc findAll*(self: Rope; regex: WitString): WitList[Selection] {.nodestroy.} =
  ## Find all occurences of the given regex
  result = default(WitList[Selection])
  var
    retArea: array[12, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  if regex.len > 0:
    arg1 = cast[int32](regex[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](regex.len)
  typesFindAllImported(arg0, arg1, arg2, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc typesRopeOpenImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/types.[static]rope.open".}
proc ropeOpen*(path: WitString): Option[Rope] {.nodestroy.} =
  result = default(Option[Rope])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  if path.len > 0:
    arg0 = cast[int32](path[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](path.len)
  typesRopeOpenImported(arg0, arg1, cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: Rope = default(Rope)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc typesRopeMountImported(a0: int32; a1: int32; a2: int32; a3: bool; a4: int32): void {.
    importc: "nev:plugins/types.[static]rope.mount".}
proc ropeMount*(rope: sink Rope; path: WitString; unique: bool): WitString {.
    nodestroy.} =
  result = default(WitString)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: bool
  arg0 = cast[int32](rope.handle - 1)
  if path.len > 0:
    arg1 = cast[int32](path[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](path.len)
  arg3 = unique
  typesRopeMountImported(arg0, arg1, arg2, arg3,
                         cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])
