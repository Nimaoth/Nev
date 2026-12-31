import wit_types

type
  EventListener* = proc(data: uint32; event: WitString; payload: WitString) {.cdecl.}

proc eventsListenEventImported(
  fun: uint32; data: uint32; id: int32; idLen: int32;
  pattern: int32; patternLen: int32
) {.importc: "nev:plugins/events.listen-event".}

proc listenEvent*(fun: uint32; data: uint32; id: WitString; pattern: WitString) =
  var
    idData: int32
    patternData: int32
  if id.len > 0:
    idData = cast[int32](id[0].addr)
  else:
    idData = 0.int32
  if pattern.len > 0:
    patternData = cast[int32](pattern[0].addr)
  else:
    patternData = 0.int32
  eventsListenEventImported(
    fun, data, idData, cast[int32](id.len),
    patternData, cast[int32](pattern.len)
  )

proc listenEvent*(
  listener: EventListener; data: uint32; id: WitString; pattern: WitString
) =
  listenEvent(cast[uint32](listener), data, id, pattern)

proc eventsStopListenEventImported(
  id: int32; idLen: int32; pattern: int32; patternLen: int32
) {.importc: "nev:plugins/events.stop-listen-event".}

proc stopListenEvent*(id: WitString; pattern: WitString) =
  var
    idData: int32
    patternData: int32
  if id.len > 0:
    idData = cast[int32](id[0].addr)
  else:
    idData = 0.int32
  if pattern.len > 0:
    patternData = cast[int32](pattern[0].addr)
  else:
    patternData = 0.int32
  eventsStopListenEventImported(
    idData, cast[int32](id.len), patternData, cast[int32](pattern.len)
  )

proc eventsEmitEventImported(
  event: int32; eventLen: int32; payload: int32; payloadLen: int32
) {.importc: "nev:plugins/events.emit-event".}

proc emitEvent*(event: WitString; payload: WitString) =
  var
    eventData: int32
    payloadData: int32
  if event.len > 0:
    eventData = cast[int32](event[0].addr)
  else:
    eventData = 0.int32
  if payload.len > 0:
    payloadData = cast[int32](payload[0].addr)
  else:
    payloadData = 0.int32
  eventsEmitEventImported(
    eventData, cast[int32](event.len), payloadData, cast[int32](payload.len)
  )
