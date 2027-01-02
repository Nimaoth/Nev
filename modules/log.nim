#use
const currentSourcePath2 = currentSourcePath()
include module_base

type
  LogLevel* = enum
    lvlDebug
    lvlInfo
    lvlWarn
    lvlError

  LogChannelObj* = object of RootObj
  LogChannel* = ptr LogChannelObj
  LogCategory* = distinct int

  LogChannelFlag* = enum LogColor, LogStdout, LogStderr, LogFile, LogInMemory

# DLL API
{.push rtl, gcsafe, raises: [].}
proc logImpl(channel: LogChannel, level: LogLevel, category: LogCategory, message: string)
proc logAddCategory(name: string): LogCategory
proc logAddChannel(name: string, flags: set[LogChannelFlag]): LogChannel
{.pop.}

when defined(emscripten):
  type LogFileSink* = proc(channelName: string, line: string) {.nimcall, gcsafe, raises: [].}

  {.push rtl, gcsafe, raises: [].}
  # Lines of channels with LogFile are passed to the sink, buffered lines are flushed when the sink is set.
  proc logSetFileSink*(sink: LogFileSink)
  {.pop.}

when implModule or defined(featMemChannels):
  import nimsumtree/[arc]
  import misc/channel

  {.push rtl, gcsafe, raises: [].}
  proc getMemChannels*(): seq[tuple[name: string, stdin: Arc[BaseChannel], stdout: Arc[BaseChannel]]]
  {.pop.}

# Nice wrappers
proc newLogChannel*(name: string, flags: set[LogChannelFlag] = {LogColor, LogStderr, LogFile, LogInMemory}): LogChannel =
  logAddChannel(name, flags)

template log*(level: LogLevel, channel: LogChannel, category: LogCategory, message: string) =
  logImpl(level, channel, category, message)

template logCategory*(name: string, defaultChannel: LogChannel) =
  let category = logAddCategory(name)

  template log(level: LogLevel, message: string) {.used.} =
    logImpl(defaultChannel, level, category, message)

  template log(channel: LogChannel, level: LogLevel, message: string) {.used.} =
    logImpl(channel, level, category, message)

template logCategory*(name: string) =
  let category = logAddCategory(name)

  template log(level: LogLevel, message: string) {.used.} =
    logImpl(nil, level, category, message)

  template log(channel: LogChannel, level: LogLevel, message: string) {.used.} =
    logImpl(channel, level, category, message)

template logCategory2*(name: string) =
  let category = logAddCategory(name)

  template log2(level: LogLevel, message: string) {.used.} =
    logImpl(defaultChannel, level, category, message)

  template log(channel: LogChannel, level: LogLevel, message: string) {.used.} =
    logImpl(channel, level, category, message)

# Implementation
when implModule and defined(emscripten):
  import std/locks
  import nimsumtree/arc
  import misc/channel

  proc emscriptenConsoleLog(message: cstring) {.importc: "emscripten_console_log", header: "<emscripten/console.h>".}
  proc emscriptenConsoleWarn(message: cstring) {.importc: "emscripten_console_warn", header: "<emscripten/console.h>".}
  proc emscriptenConsoleError(message: cstring) {.importc: "emscripten_console_error", header: "<emscripten/console.h>".}

  type LogChannelObjImpl = object of LogChannelObj
    name: string
    flags: set[LogChannelFlag]

  var logLock: Lock
  var categories: seq[string]
  logLock.initLock()

  proc logAddChannel(name: string, flags: set[LogChannelFlag]): LogChannel =
    let channel = create(LogChannelObjImpl)
    channel[] = LogChannelObjImpl(name: name, flags: flags)
    cast[LogChannel](channel)

  let defaultChannel = newLogChannel("main-channel", {LogColor, LogStderr, LogInMemory})

  var fileSink: LogFileSink
  var pendingFileLines: seq[tuple[channel: string, line: string]]

  proc logSetFileSink*(sink: LogFileSink) =
    {.cast(gcsafe).}:
      withLock logLock:
        fileSink = sink
        if sink != nil:
          for (channel, line) in pendingFileLines:
            sink(channel, line)
          pendingFileLines.setLen(0)

  proc logAddCategory(name: string): LogCategory =
    {.cast(gcsafe).}:
      withLock logLock:
        result = categories.len.LogCategory
        categories.add name

  proc logImpl(channel: LogChannel, level: LogLevel, category: LogCategory, message: string) =
    {.cast(gcsafe).}:
      let channel = cast[ptr LogChannelObjImpl](if channel == nil: defaultChannel else: channel)
      if channel.flags * {LogStdout, LogStderr, LogFile, LogInMemory} == {}:
        return
      var categoryName: string
      withLock logLock:
        categoryName = if category.int in 0 .. categories.high: categories[category.int] else: "unknown"
      let levelName = case level
        of lvlDebug: "DEB"
        of lvlInfo: "INF"
        of lvlWarn: "WRN"
        of lvlError: "ERR"
      let line = "[" & levelName & "] [" & categoryName & " " & channel.name & "] " & message
      if (LogStdout in channel.flags) or (LogStderr in channel.flags):
        case level
        of lvlDebug, lvlInfo: emscriptenConsoleLog(line.cstring)
        of lvlWarn: emscriptenConsoleWarn(line.cstring)
        of lvlError: emscriptenConsoleError(line.cstring)

      if LogFile in channel.flags:
        withLock logLock:
          if fileSink != nil:
            fileSink(channel.name, line & "\n")
          else:
            pendingFileLines.add (channel.name, line & "\n")

  var memChannelsWarningLogged = false

  proc getMemChannels*(): seq[tuple[name: string, stdin: Arc[BaseChannel], stdout: Arc[BaseChannel]]] =
    {.cast(gcsafe).}:
      withLock logLock:
        if not memChannelsWarningLogged:
          emscriptenConsoleWarn("In-memory log channels are unavailable on Emscripten")
          memChannelsWarningLogged = true
    @[]

  proc init_module_log*() {.cdecl, exportc, dynlib.} = discard
  proc shutdown_module_log*() {.cdecl, exportc, dynlib.} = discard

elif implModule:
  import std/[atomics, strformat, typedthreads, terminal, colors, locks]
  import nimsumtree/[arc]
  import misc/[util, custom_async]
  import misc/channel
  import nuigi/debug/profiler

  type
    LogDrainThreadMessageKind = enum
      AddCategory
      AddChannel

    LogDrainThreadMessage = object
      case kind: LogDrainThreadMessageKind
      of AddCategory:
        id: int
        name: string
      of AddChannel:
        channel: LogChannelImpl

    LogMessage = object
      level: LogLevel
      category: LogCategory
      message: string

    LogChannelObjImpl* = object of LogChannelObj
      name: string
      channel: Channel[LogMessage]
      file: File
      stdin: Arc[BaseChannel]
      stdout: Arc[BaseChannel]
      createdTerminal: bool = false
      flags: set[LogChannelFlag]
      flushThreshold: LogLevel = lvlDebug

    LogChannelImpl = ptr LogChannelObjImpl

  var categoryCounter: Atomic[int]
  categoryCounter.store(0)

  var logDrainThreadChannel: Channel[LogDrainThreadMessage]
  logDrainThreadChannel.open()
  var logDrainThread: Thread[int]

  var categories: seq[string] = @[]
  var channels: seq[LogChannelImpl] = @[]
  var channelsLock: Lock
  channelsLock.initLock()

  let defaultChannel = newLogChannel("main-channel", {LogColor, LogStderr, LogInMemory})

  proc logImpl(channel: LogChannel, level: LogLevel, category: LogCategory, message: string) =
    let channel = if channel != nil: channel else: defaultChannel
    let channelImpl = cast[ptr LogChannelObjImpl](channel)
    channelImpl.channel.send(LogMessage(level: level, category: category, message: message))

  proc logAddCategory(name: string): LogCategory =
    let category = categoryCounter.fetchAdd(1)
    logDrainThreadChannel.send(LogDrainThreadMessage(kind: AddCategory, id: category, name: name))
    return category.LogCategory

  proc logAddChannel(name: string, flags: set[LogChannelFlag]): LogChannel =
    let channel = create(LogChannelObjImpl)
    channel[] = LogChannelObjImpl(
      name: name,
      flags: flags,
      stdout: newInMemoryChannel(),
      stdin: newInMemoryChannel(),
    )
    channel.channel.open()

    if LogFile in flags:
      try:
        createDir(getDataDir() / "/Nev/logs")
        let logFileName = getDataDir() / &"/Nev/logs/{name}.log"
        channel.file = open(logFileName, fmWrite)
      except OSError, IOError:
        channel.flags.excl LogFile

    {.cast(gcsafe).}:
      withLock(channelsLock):
        channels.add channel
    logDrainThreadChannel.send(LogDrainThreadMessage(kind: AddChannel, channel: channel))
    return cast[LogChannel](channel)

  proc logConsole(channel: LogChannelImpl, level: LogLevel, category: string, message: string) =
    let color = case level
    of lvlDebug: rgb(100, 100, 200)
    of lvlInfo: rgb(200, 200, 200)
    of lvlWarn: rgb(200, 200, 100)
    of lvlError: rgb(255, 150, 150)
    let levelStr = case level
    of lvlDebug: "DEB"
    of lvlInfo: "INF"
    of lvlWarn: "WRN"
    of lvlError: "ERR"
    try:
      {.gcsafe.}:
        # if LogStdout in channel.flags:
        #   if LogColor in channel.flags:
        #     stdout.write(ansiForegroundColorCode(color))
        #   stdout.write("[")
        #   stdout.write(levelStr)
        #   stdout.write("] [")
        #   stdout.write(category)
        #   stdout.write("] ")
        #   stdout.write(message)
        #   stdout.write("\n")
        #   if LogColor in channel.flags:
        #     stdout.write(ansiForegroundColorCode(rgb(255, 255, 255)))

        # if LogStderr in channel.flags:
        #   if LogColor in channel.flags:
        #     stderr.write(ansiForegroundColorCode(color))
        #   stderr.write("[")
        #   stderr.write(levelStr)
        #   stderr.write("] [")
        #   stderr.write(category)
        #   stderr.write("] ")
        #   stderr.write(message)
        #   stderr.write("\n")
        #   if LogColor in channel.flags:
        #     stderr.write(ansiForegroundColorCode(rgb(255, 255, 255)))

        if LogFile in channel.flags:
          channel.file.write("[")
          channel.file.write(levelStr)
          channel.file.write("] [")
          channel.file.write(category)
          channel.file.write("] ")
          channel.file.write(message)
          channel.file.write("\n")
          if level >= channel.flushThreshold: flushFile(channel.file)

        if LogInMemory in channel.flags:
          if LogColor in channel.flags:
            channel.stdout.write(ansiForegroundColorCode(color))
          channel.stdout.write("[")
          channel.stdout.write(levelStr)
          channel.stdout.write("] [")
          channel.stdout.write(category)
          channel.stdout.write("] ")
          channel.stdout.write(message)
          channel.stdout.write("\r\n")
          if LogColor in channel.flags:
            channel.stdout.write(ansiForegroundColorCode(rgb(255, 255, 255)))
    except IOError:
      discard

  proc threadMain(i: int) {.thread.} =
    prof("threadMain")
    {.gcsafe.}:
      var localChannels: seq[LogChannelImpl] = @[]
      while true:
        var any = false

        for c in localChannels:
          for i in 0..2:
            let (ok, msg) = c.channel.tryRecv()
            if ok:
              any = true
              let category = if msg.category.int in 0..categories.high:
                categories[msg.category.int]
              else:
                "unknown"
              logConsole(c, msg.level, category & " " & c.name, msg.message)
            else:
              break

        while true:
          let (ok, msg) = logDrainThreadChannel.tryRecv()
          if ok:
            any = true
            case msg.kind
            of AddCategory:
              if categories.len <= msg.id:
                categories.setLen(msg.id + 1)
              categories[msg.id] = msg.name
            of AddChannel:
              localChannels.add msg.channel
              logConsole(msg.channel, lvlInfo, "channel", msg.channel.name)
          else:
            break

        if not any:
          sleep(10)

  proc getMemChannels*(): seq[tuple[name: string, stdin: Arc[BaseChannel], stdout: Arc[BaseChannel]]] =
    {.gcsafe.}:
      withLock(channelsLock):
        for c in channels:
          if LogInMemory in c.flags:
            result.add (c.name, c.stdin, c.stdout)

  proc init_module_log*() {.cdecl, exportc, dynlib.} =
    logDrainThread.createThread(threadMain, 0)

  proc shutdown_module_log*() {.cdecl, exportc, dynlib.} =
    {.gcsafe.}:
      withLock(channelsLock):
        for c in channels:
          if LogFile in c.flags:
            c.file.close()
            c.flags.excl LogFile
