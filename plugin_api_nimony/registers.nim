import wit_types

proc registersIsReplayingCommandsImported(): bool {.
    importc: "nev:plugins/registers.is-replaying-commands".}

proc isReplayingCommands*(): bool =
  registersIsReplayingCommandsImported()

proc registersIsRecordingCommandsImported(register: int32; registerLen: int32): bool {.
    importc: "nev:plugins/registers.is-recording-commands".}

proc isRecordingCommands*(register: WitString): bool =
  var registerData: int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersIsRecordingCommandsImported(registerData, cast[int32](register.len))

proc registersSetRegisterTextImported(
  text: int32; textLen: int32; register: int32; registerLen: int32
) {.importc: "nev:plugins/registers.set-register-text".}

proc setRegisterText*(text: WitString; register: WitString) =
  var
    textData: int32
    registerData: int32
  if text.len > 0:
    textData = cast[int32](text[0].addr)
  else:
    textData = 0.int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersSetRegisterTextImported(
    textData, cast[int32](text.len),
    registerData, cast[int32](register.len)
  )

proc registersGetRegisterTextImported(
  register: int32; registerLen: int32; retArea: int32
) {.importc: "nev:plugins/registers.get-register-text".}

proc getRegisterText*(register: WitString): WitString =
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    registerData: int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersGetRegisterTextImported(
    registerData, cast[int32](register.len), cast[int32](retArea[0].addr)
  )
  ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
     cast[ptr int32](retArea[4].addr)[])

proc registersStartRecordingCommandsImported(register: int32; registerLen: int32) {.
    importc: "nev:plugins/registers.start-recording-commands".}

proc startRecordingCommands*(register: WitString) =
  var registerData: int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersStartRecordingCommandsImported(registerData, cast[int32](register.len))

proc registersStopRecordingCommandsImported(register: int32; registerLen: int32) {.
    importc: "nev:plugins/registers.stop-recording-commands".}

proc stopRecordingCommands*(register: WitString) =
  var registerData: int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersStopRecordingCommandsImported(registerData, cast[int32](register.len))

proc registersReplayCommandsImported(register: int32; registerLen: int32) {.
    importc: "nev:plugins/registers.replay-commands".}

proc replayCommands*(register: WitString) =
  var registerData: int32
  if register.len > 0:
    registerData = cast[int32](register[0].addr)
  else:
    registerData = 0.int32
  registersReplayCommandsImported(registerData, cast[int32](register.len))
