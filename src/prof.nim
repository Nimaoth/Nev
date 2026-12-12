type DaTag* = enum
  daMain
  daRender
  daEvent
  daPoll
  daMalebolgia
  daThreadpool
  daLspClient
  daTerminal
  daTextEditorCommand
  daProfiler
  daTreesitter

when defined(memoryProfiler):
  # The memory profiler build is static, so the allocator is linked directly.
  import debug_allocator

  proc daTagName(bitIndex: int): cstring {.nimcall, gcsafe, raises: [].} =
    if bitIndex in 0 .. ord(DaTag.high):
      case DaTag(bitIndex)
      of daMain: "main"
      of daRender: "render"
      of daEvent: "event"
      of daPoll: "poll"
      of daMalebolgia: "malebolgia"
      of daThreadpool: "threadpool"
      of daLspClient: "lsp-client"
      of daTerminal: "terminal"
      of daTextEditorCommand: "text-editor-command"
      of daProfiler: "profiler"
      of daTreesitter: "treesitter"
    else:
      nil

  daSetTagNameProvider(daTagName)

  # Events are drained by the allocator's writer thread.
  proc profProcessAllocatorEvents*() = discard

  template withDaTag*(tag: DaTag, body: untyped): untyped =
    block:
      daIncludeCurrentTagBit(uint64(ord(tag)))
      defer:
        daExcludeCurrentTagBit(uint64(ord(tag)))
      body

  template daTag*(tag: DaTag): untyped =
    daIncludeCurrentTagBit(uint64(ord(tag)))
    defer:
      daExcludeCurrentTagBit(uint64(ord(tag)))

  template daGlobalTag*(tag: DaTag): untyped =
    daIncludeCurrentTagBit(uint64(ord(tag)))

  proc stacktracerGetStacktrace*(): cstring {.importc: "stacktracer_get_stacktrace".}
  proc stacktracerFreeStacktrace*(str: cstring) {.importc: "stacktracer_free_stacktrace".}

  proc profStackTrace*() =
    let stack = stacktracerGetStacktrace()
    echo stack
    stacktracerFreeStacktrace(stack)


else:
  template withDaTag*(tag: DaTag, body: untyped): untyped =
    body

  template daTag*(tag: DaTag): untyped =
    discard

  template daGlobalTag*(tag: DaTag): untyped =
    discard

  proc profProcessAllocatorEvents*() = discard

  # proc stacktracerGetStacktrace*(): cstring = ""
  # proc stacktracerFreeStacktrace*(str: cstring) = discard

  # proc profStackTrace*() = discard
  proc stacktracerGetStacktrace*(): cstring {.importc: "stacktracer_get_stacktrace".}
  proc stacktracerFreeStacktrace*(str: cstring) {.importc: "stacktracer_free_stacktrace".}

  proc profStackTrace*() =
    let stack = stacktracerGetStacktrace()
    echo stack
    stacktracerFreeStacktrace(stack)

