import wit_types

proc sessionGetSessionDataImported(name: int32; nameLen: int32; retArea: int32) {.
    importc: "nev:plugins/session.get-session-data".}

proc getSessionData*(name: WitString): WitString =
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    nameData: int32
  if name.len > 0:
    nameData = cast[int32](name[0].addr)
  else:
    nameData = 0.int32
  sessionGetSessionDataImported(nameData, cast[int32](name.len),
                                cast[int32](retArea[0].addr))
  ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
     cast[ptr int32](retArea[4].addr)[])

proc sessionSetSessionDataImported(
  name: int32; nameLen: int32; value: int32; valueLen: int32
) {.importc: "nev:plugins/session.set-session-data".}

proc setSessionData*(name: WitString; value: WitString) =
  var
    nameData: int32
    valueData: int32
  if name.len > 0:
    nameData = cast[int32](name[0].addr)
  else:
    nameData = 0.int32
  if value.len > 0:
    valueData = cast[int32](value[0].addr)
  else:
    valueData = 0.int32
  sessionSetSessionDataImported(
    nameData, cast[int32](name.len), valueData, cast[int32](value.len)
  )
