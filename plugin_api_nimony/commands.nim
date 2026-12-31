import wit_types
import results

type
  CommandError* = enum
    NotAllowed = "not-allowed"
    NotFound = "not-found"

  CommandHandler* = proc(data: uint32; arguments: WitString): WitString {.cdecl.}

proc commandsDefineCommandImported(
  name: int32; nameLen: int32; active: bool;
  docs: int32; docsLen: int32;
  params: int32; paramsLen: int32;
  returntype: int32; returntypeLen: int32;
  context: int32; contextLen: int32;
  fun: uint32; data: uint32
) {.importc: "nev:plugins/commands.define-command".}

proc defineCommand*(
  name: WitString; active: bool; docs: WitString;
  params: WitList[(WitString, WitString)];
  returntype: WitString; context: WitString; fun: uint32; data: uint32
) =
  let nameData = if name.len > 0: cast[int32](name[0].addr) else: 0.int32
  let docsData = if docs.len > 0: cast[int32](docs[0].addr) else: 0.int32
  let paramsData =
    if params.len > 0: cast[int32](params.data) else: 0.int32
  let returntypeData =
    if returntype.len > 0: cast[int32](returntype[0].addr) else: 0.int32
  let contextData =
    if context.len > 0: cast[int32](context[0].addr) else: 0.int32
  commandsDefineCommandImported(
    nameData, cast[int32](name.len), active,
    docsData, cast[int32](docs.len),
    paramsData, cast[int32](params.len),
    returntypeData, cast[int32](returntype.len),
    contextData, cast[int32](context.len),
    fun, data
  )

proc commandsRunCommandImported(
  name: int32; nameLen: int32;
  arguments: int32; argumentsLen: int32;
  retArea: int32
) {.importc: "nev:plugins/commands.run-command".}

proc runCommand*(name: WitString; arguments: WitString): Result[WitString, CommandError] =
  var retArea: array[16, uint8] = [
    0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
    0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
  ]
  let nameData = if name.len > 0: cast[int32](name[0].addr) else: 0.int32
  let argumentsData =
    if arguments.len > 0: cast[int32](arguments[0].addr) else: 0.int32
  commandsRunCommandImported(
    nameData, cast[int32](name.len),
    argumentsData, cast[int32](arguments.len),
    cast[int32](retArea[0].addr)
  )
  if cast[ptr int32](retArea[0].addr)[] == 0:
    let value = ws(
      cast[ptr char](cast[ptr int32](retArea[4].addr)[]),
      cast[ptr int32](retArea[8].addr)[]
    )
    Result[WitString, CommandError].ok(value)
  else:
    let error = cast[CommandError](cast[ptr int32](retArea[4].addr)[])
    Result[WitString, CommandError].err(error)

proc commandsExitCommandLineImported() {.
    importc: "nev:plugins/commands.exit-command-line".}

proc exitCommandLine*() =
  commandsExitCommandLineImported()
