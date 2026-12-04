import std/atomics
import results
import chronos/[timer, asyncloop]

export results

{.push gcsafe, raises: [].}

const hasThreadSupport* = compileOption("threads")
when not hasThreadSupport:
  {.fatal: "Compile this program with threads enabled!".}

proc isMainBrowserThread(): cint {.
  importc: "emscripten_is_main_browser_thread", header: "<emscripten/threading.h>".}
proc futexWait(address: pointer, expected: uint32, timeoutMs: float64): cint {.
  importc: "emscripten_futex_wait", header: "<emscripten/threading.h>".}
proc futexWake(address: pointer, count: cint): cint {.
  importc: "emscripten_futex_wake", header: "<emscripten/threading.h>".}

var
  wouldBlock {.importc: "EWOULDBLOCK", header: "<errno.h>".}: cint
  timedOut {.importc: "ETIMEDOUT", header: "<errno.h>".}: cint

type
  ThreadSignal* = object
    ## Auto-reset notification: fires coalesce until a waiter consumes the signal.
    pending: Atomic[int32]
    waiters: Atomic[int32]
  ThreadSignalPtr* = ptr ThreadSignal

proc new*(t: typedesc[ThreadSignalPtr]): Result[ThreadSignalPtr, string] =
  let signal = cast[ThreadSignalPtr](allocShared0(sizeof(ThreadSignal)))
  signal.pending.store(0)
  signal.waiters.store(0)
  ok(signal)

proc close*(signal: ThreadSignalPtr): Result[void, string] =
  ## Call only after all users have stopped accessing the signal.
  if signal == nil:
    return err("Cannot close a nil thread signal")
  if signal.waiters.load() != 0:
    return err("Cannot close a thread signal with active waiters")
  deallocShared(signal)
  ok()

proc fireSync*(signal: ThreadSignalPtr,
               timeout = InfiniteDuration): Result[bool, string] =
  if signal == nil:
    return err("Cannot fire a nil thread signal")
  signal.pending.store(1)
  let res = futexWake(addr signal.pending, 1)
  if res < 0:
    return err("Failed to wake thread signal: " & $res)
  ok(true)

proc waitSync*(signal: ThreadSignalPtr,
               timeout = InfiniteDuration): Result[bool, string] =
  if signal == nil:
    return err("Cannot wait on a nil thread signal")
  discard signal.waiters.fetchAdd(1)
  defer: discard signal.waiters.fetchSub(1)
  let deadline = if timeout.isInfinite(): Moment.now() else: Moment.now() + timeout
  while true:
    if signal.pending.exchange(0) != 0:
      return ok(true)
    var timeoutMs = Inf
    if not timeout.isInfinite():
      let remaining = deadline - Moment.now()
      if remaining <= ZeroDuration:
        return ok(false)
      timeoutMs = remaining.nanoseconds.float64 / 1_000_000.0
    if isMainBrowserThread() != 0:
      return err("Blocking thread signal waits are not allowed on the browser main thread")
    let res = futexWait(addr signal.pending, 0, timeoutMs)
    if res < 0 and res != -wouldBlock and res != -timedOut:
      return err("Failed to wait on thread signal: " & $res)

proc fire*(signal: ThreadSignalPtr): Future[void] {.
    async: (raises: [AsyncError, CancelledError]).} =
  let res = signal.fireSync()
  if res.isErr():
    raise newException(AsyncError, res.error)

proc wait*(signal: ThreadSignalPtr): Future[void] {.
    async: (raises: [AsyncError, CancelledError]).} =
  if signal == nil:
    raise newException(AsyncError, "Cannot wait on a nil thread signal")
  discard signal.waiters.fetchAdd(1)
  try:
    while signal.pending.exchange(0) == 0:
      await sleepAsync(1.milliseconds)
  finally:
    discard signal.waiters.fetchSub(1)
