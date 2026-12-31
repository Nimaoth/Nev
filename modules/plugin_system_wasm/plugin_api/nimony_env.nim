import std/[strutils, options]
import results
import log
import wasmtime except ok

{.push raises: [].}

let pluginLogChannel = newLogChannel("plugins", {LogColor, LogInMemory})
logCategory("plugins-nimony-env", pluginLogChannel)

# Plugins built with Nimony import `env.nim_write` and `env.nim_exit` for stdout/stderr and for ending the program.

const NimExitMessage* = "nim_exit"

proc nimWrite(ctx: ptr ContextT, caller: ptr CallerT, userData: ptr int, params: var openArray[ValRawT]): ptr WasmTrapT =
  let fd = params[0].i32
  let memory = caller.getExport("memory")
  if memory.isNone or memory.get.kind != WASMTIME_EXTERN_MEMORY or fd notin {1'i32, 2'i32}:
    params[0].i32 = -1
    return nil

  let mem = initWasmMemory(ctx, memory.get.of_field.memory.addr)
  let len = params[2].i32.int
  var text = newString(len)
  if len > 0:
    copyMem(text[0].addr, mem.getRawPtr(params[1].i32.WasmPtr), len)

  text.removeSuffix('\n')
  text.removeSuffix('\r')
  if fd == 1:
    log lvlInfo, text
  else:
    log lvlError, text
  params[0].i32 = len.int32
  return nil

proc nimExit(ctx: ptr ContextT, caller: ptr CallerT, userData: ptr int, params: var openArray[ValRawT]): ptr WasmTrapT =
  return newTrap(NimExitMessage.cstring, NimExitMessage.len.csize_t)

proc defineNimonyEnv*(linker: ptr LinkerT): WasmtimeResult[void] =
  let writeRes = linker.defineFuncUnchecked[:int]("env", "nim_write", nimWrite,
    newFuncType([WasmValkind.I32, WasmValkind.I32, WasmValkind.I32], [WasmValkind.I32]))
  if writeRes.isErr:
    return writeRes
  return linker.defineFuncUnchecked[:int]("env", "nim_exit", nimExit, newFuncType([WasmValkind.I32], []))
proc runNimonyStart*(instance: InstanceT, ctx: ptr ContextT): string =
  ## Runs the top level code of a plugin built with Nimony. Plugins built with Nim run theirs in init-plugin.
  ## Returns the error message, or an empty string.
  let start = instance.getExport(ctx, "_start")
  if start.isNone:
    return ""

  var trap: ptr WasmTrapT = nil
  let callError = start.get.of_field.func_field.addr.call(ctx, [], [], trap.addr)
  # The program ends by calling nim_exit, which traps.
  if callError != nil and not callError.msg.contains(NimExitMessage):
    return callError.msg
  if trap != nil and not trap.msg.contains(NimExitMessage):
    return trap.msg
  return ""