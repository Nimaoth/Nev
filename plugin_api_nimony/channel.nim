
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
  ChannelListenResponse* = enum
    Continue = "continue", Stop = "stop"
  ChannelListener* = proc(data: uint32; closed: bool): ChannelListenResponse {.cdecl.}
  ## Represents the read end of a channel. All APIs are non-blocking.
  ReadChannel* = object
    handle*: int32
  ## Represents the write end of a channel. All APIs are non-blocking.
  WriteChannel* = object
    handle*: int32
proc channelReadChannelDrop(a: int32): void {.
    importc: "nev:plugins/channel.[resource-drop]read-channel".}
proc `=copy`*(a: var ReadChannel; b: ReadChannel) {.error.}
proc `=destroy`*(a: ReadChannel) =
  if a.handle != 0:
    channelReadChannelDrop(a.handle - 1)

proc `=wasMoved`(a: var ReadChannel) =
  a.handle = 0

proc channelWriteChannelDrop(a: int32): void {.
    importc: "nev:plugins/channel.[resource-drop]write-channel".}
proc `=copy`*(a: var WriteChannel; b: WriteChannel) {.error.}
proc `=destroy`*(a: WriteChannel) =
  if a.handle != 0:
    channelWriteChannelDrop(a.handle - 1)

proc `=wasMoved`(a: var WriteChannel) =
  a.handle = 0

proc channelCanReadImported(a0: int32): bool {.
    importc: "nev:plugins/channel.[method]read-channel.can-read".}
proc canRead*(self: ReadChannel): bool {.nodestroy.} =
  ## Returns whether the channel is still open and usable.
  result = default(bool)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = channelCanReadImported(arg0)
  result = res.bool

proc channelAtEndImported(a0: int32): bool {.
    importc: "nev:plugins/channel.[method]read-channel.at-end".}
proc atEnd*(self: ReadChannel): bool {.nodestroy.} =
  ## Returns whether the channel at the end, meaning no further data will be returned from any read function.
  result = default(bool)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = channelAtEndImported(arg0)
  result = res.bool

proc channelPeekImported(a0: int32): int32 {.
    importc: "nev:plugins/channel.[method]read-channel.peek".}
proc peek*(self: ReadChannel): int32 {.nodestroy.} =
  ## Returns the minimum number of bytes available for reading. More data might be available after calling a read function or 'flush-read'.
  result = default(int32)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = channelPeekImported(arg0)
  result = convert(res, int32)

proc channelFlushReadImported(a0: int32): int32 {.
    importc: "nev:plugins/channel.[method]read-channel.flush-read".}
proc flushRead*(self: ReadChannel): int32 {.nodestroy.} =
  ## Read data into the internal buffer of the channel. This is required for 'peek' to work. Other read functions as well
  ## as 'listen' and 'wait-read' already do this internally so you usually don't need to call 'flush-read'.
  result = default(int32)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = channelFlushReadImported(arg0)
  result = convert(res, int32)

proc channelReadStringImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[method]read-channel.read-string".}
proc readString*(self: ReadChannel; num: int32): WitString {.nodestroy.} =
  ## Read
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = num
  channelReadStringImported(arg0, arg1, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelReadBytesImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[method]read-channel.read-bytes".}
proc readBytes*(self: ReadChannel; num: int32): WitList[uint8] {.nodestroy.} =
  ## Read
  result = default(WitList[uint8])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = num
  channelReadBytesImported(arg0, arg1, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelReadAllStringImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/channel.[method]read-channel.read-all-string".}
proc readAllString*(self: ReadChannel): WitString {.nodestroy.} =
  ## Read everything currently available in the channel.
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  channelReadAllStringImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelReadAllBytesImported(a0: int32; a1: int32): void {.
    importc: "nev:plugins/channel.[method]read-channel.read-all-bytes".}
proc readAllBytes*(self: ReadChannel): WitList[uint8] {.nodestroy.} =
  ## Read everything currently available in the channel.
  result = default(WitList[uint8])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
  arg0 = cast[int32](self.handle - 1)
  channelReadAllBytesImported(arg0, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelListenImported(a0: int32; a1: uint32; a2: uint32): void {.
    importc: "nev:plugins/channel.[method]read-channel.listen".}
proc listen*(self: ReadChannel; fun: uint32; data: uint32): void {.nodestroy.} =
  ## Listen for data being ready to read. When data is ready 'fun' is called with 'data'.
  var
    arg0: int32
    arg1: uint32
    arg2: uint32
  arg0 = cast[int32](self.handle - 1)
  arg1 = fun
  arg2 = data
  channelListenImported(arg0, arg1, arg2)

proc listen*(self: ReadChannel; listener: ChannelListener; data: uint32): void =
  listen(self, cast[uint32](listener), data)

proc channelWaitReadImported(a0: int32; a1: uint64; a2: int32): bool {.
    importc: "nev:plugins/channel.[method]read-channel.wait-read".}
proc waitRead*(self: ReadChannel; task: uint64; num: int32): bool {.nodestroy.} =
  ## If 'num' bytes are available in the channel return true, otherwise return false and call 'task' later once the
  ## requested amount of data is available.
  result = default(bool)
  var
    arg0: int32
    arg1: uint64
    arg2: int32
  arg0 = cast[int32](self.handle - 1)
  arg1 = task
  arg2 = num
  let res = channelWaitReadImported(arg0, arg1, arg2)
  result = res.bool

proc channelReadChannelOpenImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[static]read-channel.open".}
proc readChannelOpen*(path: WitString): Option[ReadChannel] {.nodestroy.} =
  result = default(Option[ReadChannel])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  if path.len > 0:
    arg0 = cast[int32](path[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](path.len)
  channelReadChannelOpenImported(arg0, arg1, cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: ReadChannel = default(ReadChannel)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc channelReadChannelMountImported(a0: int32; a1: int32; a2: int32; a3: bool;
                                     a4: int32): void {.
    importc: "nev:plugins/channel.[static]read-channel.mount".}
proc readChannelMount*(channel: sink ReadChannel; path: WitString; unique: bool): WitString {.
    nodestroy.} =
  result = default(WitString)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: bool
  arg0 = cast[int32](channel.handle - 1)
  if path.len > 0:
    arg1 = cast[int32](path[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](path.len)
  arg3 = unique
  channelReadChannelMountImported(arg0, arg1, arg2, arg3,
                                  cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelCloseImported(a0: int32): void {.
    importc: "nev:plugins/channel.[method]write-channel.close".}
proc close*(self: WriteChannel): void {.nodestroy.} =
  ## Close the write end.
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  channelCloseImported(arg0)

proc channelCanWriteImported(a0: int32): bool {.
    importc: "nev:plugins/channel.[method]write-channel.can-write".}
proc canWrite*(self: WriteChannel): bool {.nodestroy.} =
  ## Returns whether the channel is still open and usable.
  result = default(bool)
  var arg0: int32
  arg0 = cast[int32](self.handle - 1)
  let res = channelCanWriteImported(arg0)
  result = res.bool

proc channelWriteStringImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[method]write-channel.write-string".}
proc writeString*(self: WriteChannel; data: WitString): void {.nodestroy.} =
  ## Write a string to the channel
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
  channelWriteStringImported(arg0, arg1, arg2)

proc channelWriteBytesImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[method]write-channel.write-bytes".}
proc writeBytes*(self: WriteChannel; data: WitList[uint8]): void {.nodestroy.} =
  ## Write a buffer to the channel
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
  channelWriteBytesImported(arg0, arg1, arg2)

proc channelWriteChannelOpenImported(a0: int32; a1: int32; a2: int32): void {.
    importc: "nev:plugins/channel.[static]write-channel.open".}
proc writeChannelOpen*(path: WitString): Option[WriteChannel] {.nodestroy.} =
  result = default(Option[WriteChannel])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
  if path.len > 0:
    arg0 = cast[int32](path[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](path.len)
  channelWriteChannelOpenImported(arg0, arg1, cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] != 0:
    var temp: WriteChannel = default(WriteChannel)
    temp.handle = cast[ptr int32](retArea[4].addr)[] + 1
    result = temp.some

proc channelWriteChannelMountImported(a0: int32; a1: int32; a2: int32; a3: bool;
                                      a4: int32): void {.
    importc: "nev:plugins/channel.[static]write-channel.mount".}
proc writeChannelMount*(channel: sink WriteChannel; path: WitString;
                        unique: bool): WitString {.nodestroy.} =
  result = default(WitString)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: bool
  arg0 = cast[int32](channel.handle - 1)
  if path.len > 0:
    arg1 = cast[int32](path[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](path.len)
  arg3 = unique
  channelWriteChannelMountImported(arg0, arg1, arg2, arg3,
                                   cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc channelNewInMemoryChannelImported(a0: int32): void {.
    importc: "nev:plugins/channel.new-in-memory-channel".}
proc newInMemoryChannel*(): (ReadChannel, WriteChannel) {.nodestroy.} =
  ## Creates a new channel which buffers data in memory and returns the read and write end.
  result = default((ReadChannel, WriteChannel))
  var retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
  channelNewInMemoryChannelImported(cast[int32](retArea[0].addr))
  result[0].handle = cast[ptr int32](retArea[0].addr)[] + 1
  result[1].handle = cast[ptr int32](retArea[4].addr)[] + 1

proc channelCreateTerminalImported(a0: int32; a1: int32; a2: int32; a3: int32): void {.
    importc: "nev:plugins/channel.create-terminal".}
proc createTerminal*(stdin: sink WriteChannel; stdout: sink ReadChannel;
                     group: WitString): void {.nodestroy.} =
  ## Creates a new channel which buffers data in memory and returns the read and write end.
  var
    arg0: int32
    arg1: int32
    arg2: int32
    arg3: int32
  arg0 = cast[int32](stdin.handle - 1)
  arg1 = cast[int32](stdout.handle - 1)
  if group.len > 0:
    arg2 = cast[int32](group[0].addr)
  else:
    arg2 = 0.int32
  arg3 = cast[int32](group.len)
  channelCreateTerminalImported(arg0, arg1, arg2, arg3)
