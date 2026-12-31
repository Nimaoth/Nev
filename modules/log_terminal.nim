#use terminal log:MemChannels layout command_service

const currentSourcePath2 = currentSourcePath()
include module_base

when implModule:
  import std/[tables, strformat]
  import misc/[custom_logger, util]
  import view, terminal/terminal, service, layout/layout, command_service
  from scripting_api import CreateTerminalOptions
  import log

  logCategory "log-terminal"

  var channels: Table[string, View]

  proc openLogChannel(name: string, slot: string = "") =
    let terminals = getServiceChecked(TerminalService)
    let layout = getServiceChecked(LayoutService)
    {.cast(gcsafe).}:
      if channels.hasKey(name) and terminals.isOpen(channels[name]):
        if slot.len > 0:
          layout.addView(channels[name], slot = slot, focus = true)
        else:
          layout.showView(channels[name], focus = true)
        return
      for channel in getMemChannels():
        if channel.name == name:
          let view = terminals.createTerminalView(channel.stdin, channel.stdout,
            CreateTerminalOptions(group: name))
          if view == nil:
            log lvlError, &"Failed to create terminal for log channel '{name}'"
            return
          channels[name] = view
          layout.registerView(view, last = false)
          layout.showView(view, slot = slot, focus = true)
          return
    log lvlWarn, &"Log channel '{name}' not found"

  include generated/log_terminal_commands

  proc init_module_log_terminal*() {.cdecl, exportc, dynlib.} =
    registerCommands(getServiceChecked(CommandService))
