import wit_types, wit_runtime
import types
import results

type
  VfsError* = enum
    NotAllowed = "not-allowed"
    NotFound = "not-found"
  ReadFlag* = enum
    Binary = "binary"
  ReadFlags* = set[ReadFlag]

proc vfsReadSyncImported(path: int32; pathLen: int32; flags: uint8; retArea: int32) {.
    importc: "nev:plugins/vfs.read-sync".}

proc readSync*(path: WitString; readFlags: ReadFlags): Result[WitString, VfsError] =
  var
    retArea: array[12, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
    pathData: int32
  if path.len > 0:
    pathData = cast[int32](path[0].addr)
  else:
    pathData = 0.int32
  vfsReadSyncImported(pathData, cast[int32](path.len), cast[uint8](readFlags),
                      cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] == 0:
    let value = ws(
      cast[ptr char](cast[ptr int32](retArea[4].addr)[]),
      cast[ptr int32](retArea[8].addr)[]
    )
    Result[WitString, VfsError].ok(value)
  else:
    let error = cast[VfsError](cast[ptr int32](retArea[4].addr)[])
    Result[WitString, VfsError].err(error)

proc vfsReadRopeSyncImported(
  path: int32; pathLen: int32; flags: uint8; retArea: int32
) {.importc: "nev:plugins/vfs.read-rope-sync".}

proc readRopeSync*(path: WitString; readFlags: ReadFlags): Result[Rope, VfsError] =
  var
    retArea: array[12, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
    pathData: int32
  if path.len > 0:
    pathData = cast[int32](path[0].addr)
  else:
    pathData = 0.int32
  vfsReadRopeSyncImported(pathData, cast[int32](path.len), cast[uint8](readFlags),
                          cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] == 0:
    let rope = Rope(handle: cast[ptr int32](retArea[4].addr)[] + 1)
    Result[Rope, VfsError].ok(rope)
  else:
    let error = cast[VfsError](cast[ptr int32](retArea[4].addr)[])
    Result[Rope, VfsError].err(error)

proc vfsWriteSyncImported(
  path: int32; pathLen: int32; content: int32; contentLen: int32; retArea: int32
) {.importc: "nev:plugins/vfs.write-sync".}

proc writeSync*(path: WitString; content: WitString): Result[bool, VfsError] =
  var
    retArea: array[16, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
    pathData: int32
    contentData: int32
  if path.len > 0:
    pathData = cast[int32](path[0].addr)
  else:
    pathData = 0.int32
  if content.len > 0:
    contentData = cast[int32](content[0].addr)
  else:
    contentData = 0.int32
  vfsWriteSyncImported(
    pathData, cast[int32](path.len), contentData, cast[int32](content.len),
    cast[int32](retArea[0].addr)
  )
  if cast[ptr int8](retArea[0].addr)[] == 0:
    let value = cast[ptr bool](retArea[1].addr)[].bool
    Result[bool, VfsError].ok(value)
  else:
    let error = cast[VfsError](cast[ptr bool](retArea[1].addr)[])
    Result[bool, VfsError].err(error)

proc vfsWriteRopeSyncImported(
  path: int32; pathLen: int32; rope: int32; retArea: int32
) {.importc: "nev:plugins/vfs.write-rope-sync".}

proc writeRopeSync*(path: WitString; rope: sink Rope): Result[bool, VfsError] {.
    nodestroy.} =
  var
    retArea: array[12, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
    pathData: int32
  if path.len > 0:
    pathData = cast[int32](path[0].addr)
  else:
    pathData = 0.int32
  vfsWriteRopeSyncImported(
    pathData, cast[int32](path.len), cast[int32](rope.handle - 1),
    cast[int32](retArea[0].addr)
  )
  if cast[ptr int8](retArea[0].addr)[] == 0:
    let value = cast[ptr bool](retArea[1].addr)[].bool
    Result[bool, VfsError].ok(value)
  else:
    let error = cast[VfsError](cast[ptr bool](retArea[1].addr)[])
    Result[bool, VfsError].err(error)

proc vfsLocalizeImported(path: int32; pathLen: int32; retArea: int32) {.
    importc: "nev:plugins/vfs.localize".}

proc localize*(path: WitString): WitString =
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    pathData: int32
  if path.len > 0:
    pathData = cast[int32](path[0].addr)
  else:
    pathData = 0.int32
  vfsLocalizeImported(pathData, cast[int32](path.len),
                      cast[int32](retArea[0].addr))
  ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
     cast[ptr int32](retArea[4].addr)[])
