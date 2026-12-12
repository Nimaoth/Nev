#use layout command_service input_handler event_service workspace
import misc/[custom_async]
import app_options

const currentSourcePath2 = currentSourcePath()
include module_base

const commandServerEnabled = defined(appCommandServer) and not defined(wasm) and defined(windows)

when commandServerEnabled:
  # DLL API
  proc commandServerTryAttach(options: AppOptions, processId: int) {.rtl, gcsafe, raises: [].}

  # Nice wrappers
  proc tryAttach*(options: AppOptions, processId: int) = commandServerTryAttach(options, processId)

else:
  static:
    echo "DONT build legacy IPC attachment"
  proc tryAttach*(options: AppOptions, processId: int) = discard

# Implementation
when implModule and not defined(wasm) and defined(windows):
  import std/[json, strformat, options, strutils, tables, times, os]
  import misc/[custom_logger, util, myjsonutils, rope_utils]
  import asynctools/asyncipc
  import chronos/transports/stream
  import nimsumtree/[rope]
  import service, command_service, layout/layout, config_provider
  import text_editor_component
  import misc/command_protocol
  import event_service, misc/id
  import misc/[command_registry, event]
  import vcs, workspace, vfs

  {.push gcsafe.}
  {.push raises: [].}

  logCategory "command-server"

  type CommandServerState = ref object
    server: StreamServer
    instance, token, registryPath: string
    port: int
    started: float
    listener, vcsListener: Id
    registryEnabled: bool

  var commandState: CommandServerState

  proc state(): CommandServerState =
    {.gcsafe.}: commandState

  proc instanceInfo(self: CommandServerState): JsonNode =
    let workspace = getServiceChecked(Workspace)
    let vcs = getServiceChecked(VCSService)
    var folders: seq[string]
    for path in @[workspace.path] & workspace.additionalPaths:
      if path.len > 0:
        folders.add vcs.vfs.localize(path)
    var roots: seq[string]
    for repo in vcs.versionControlSystems:
      if repo.name != "Git":
        continue
      let root = vcs.vfs.localize(repo.root)
      for folder in folders:
        # VCSService retains registrations after workspace removal.
        let rootKey = when defined(windows): root.toLowerAscii else: root
        let folderKey = when defined(windows): folder.toLowerAscii else: folder
        if rootKey == folderKey or folderKey.startsWith(rootKey.strip(leading = false, chars = {'/'}) & "/") or
            rootKey.startsWith(folderKey.strip(leading = false, chars = {'/'}) & "/"):
          if root notin roots:
            roots.add root
          break
    let workspaceLabel = if workspace.name.len > 0: workspace.name
      elif folders.len > 0: folders[0].extractFilename
      else: "Nev"
    let sessionLabel = getAppOptions().sessionOverride.get(workspaceLabel)
    %*{"version": 1, "instance": self.instance, "pid": os.getCurrentProcessId(),
      "port": self.port, "started": self.started, "repositories": roots,
      "workspace": workspaceLabel, "folders": folders, "session": sessionLabel}

  proc publishRegistry(self: CommandServerState) =
    if self.server == nil or not self.registryEnabled:
      return
    try:
      let entry = self.instanceInfo()
      entry["token"] = %self.token
      writeCommandRegistry(self.registryPath, entry)
    except CatchableError as e:
      log lvlError, "Failed to publish command-server registry: ", e.msg

  proc listenForIpc(id: int) {.async.} =
    try:
      let services = getServices()
      let layout = services.getServiceChecked(LayoutService)
      let commands = services.getServiceChecked(CommandService)
      let config = services.getServiceChecked(ConfigService)

      if not config.runtime.get("ipc-server.enable", true):
        log lvlInfo, &"Don't start ipc server"
        return

      let ipcName = "nev-" & $id
      log lvlInfo, &"Listen for ipc commands through {ipcName}"
      let  ipc = createIpc(ipcName).catch:
        log lvlWarn, &"Ipc port 0 already occupied"
        return

      # asyncipc on Windows consumes whole packets, regardless of the read size.
      var inBuffer: array[65536, char]

      defer: ipc.close()

      let readHandle = open(ipcName, sideReader)
      defer: readHandle.close()

      while true:
        let c = await readHandle.readInto(cast[pointer](inBuffer[0].addr), inBuffer.len)
        if c > 0:
          let message = inBuffer[0..<c].join()
          log lvlDebug, "Received legacy IPC request"

          try:
            if message.startsWith("-r:") or message.startsWith("-R:"):
              log lvlDebug, commands.executeCommand(message[3..^1], false)
            elif message.startsWith("-p:"):
              let setting = message[3..^1]
              let i = setting.find("=")
              if i == -1:
                log lvlError, &"Invalid setting '{setting}', expected 'path.to.setting=value'"
                continue

              let path = setting[0..<i]
              let value = setting[(i + 1)..^1].parseJson.catch:
                log lvlError, &"Failed to parse value as json for '{setting}': {getCurrentExceptionMsg()}"
                continue

              log lvlInfo, &"Set {setting}"
              config.runtime.set(path, value)
            else:
              let parts = message.rsplit(":", 2)
              let editor = layout.openFile(parts[0])
              if editor.getSome(editor) and parts.len == 3:
                try:
                  let ln = parts[1].parseInt
                  let col = parts[2].parseInt
                  if editor.getTextEditorComponent().getSome(te):
                    let cursor = point(ln - 1, col - 1)
                    te.targetSelection = cursor.toRange
                    te.centerCursor(cursor)
                except:
                  discard

          except:
            log lvlError, &"Failed to run ipc command: {getCurrentExceptionMsg()}"

    except:
      log lvlError, &"Failed to open/read ipc messages: {getCurrentExceptionMsg()}"

  proc commandServerTryAttach(options: AppOptions, processId: int) =
    echo &"commandServerTryAttach {options}, {processId}"
    try:
      if processId == 0:
        # todo: find process by name
        # return
        discard

      let ipcName = "nev-" & $processId
      let writeHandle = open(ipcName, sideWriter).catch:
        if processId == 0:
          echo &"No existing editor, open new"
          return
        else:
          echo &"No existing editor with process id {processId}"
          quit(0)

      echo "opened ipc"
      defer: writeHandle.close()

      proc send(msg: string) {.raises: [CatchableError].} =
        if msg.len == 0 or msg.len > 65536:
          raise newException(ValueError, "Legacy IPC request must contain 1..65536 bytes; use TCP for larger commands")
        waitFor writeHandle.write(cast[pointer](msg[0].addr), msg.len)

      # todo: instead of sending -p:... etc, translate the settings to set-option command syntax,
      # pass the commands through as is and traslate fileToOpen to corresponding command.
      for setting in options.settings:
        send("-p:" & setting)

      for command in options.earlyCommands:
        send("-r:" & command)

      for command in options.lateCommands:
        send("-R:" & command)

      if options.fileToOpen.getSome(file):
        if options.locationLine.getSome(ln) and options.locationColumn.getSome(col):
          send(file & ":" & $ln & ":" & $col)
        else:
          send(file)

      quit(0)

    except CatchableError as e:
      echo &"Failed to attach to existing nev instance: {e.msg}"

  proc processClient(server: StreamServer, transp: StreamTransport) {.async: (raises: []).} =
    let reader = newAsyncStreamReader(transp)
    let writer = newAsyncStreamWriter(transp)
    try:
      let services: Services = ({.gcsafe.}: getServices())
      let commands = services.getServiceChecked(CommandService)
      while not server.closed:
        var header = newString(4)
        await reader.readExactly(header[0].addr, header.len).wait(chronos.seconds(10))
        var payload = newString(commandFrameSize(header))
        await reader.readExactly(payload[0].addr, payload.len).wait(chronos.seconds(10))
        let response = commandResponse(payload,
          proc(command, args: string): string {.gcsafe, raises: [CatchableError].} =
            if command == "command-server.info":
              return $state().instanceInfo()
            if command notin commands.commands:
              raise newException(ValueError, "Unknown command: " & command)
            commands.commands[command].execute(args),
          state().token)
        await writer.write(commandFrame(response)).wait(chronos.seconds(10))
    except AsyncStreamIncompleteError:
      log lvlDebug, "[command-server] Client disconnected"
    except CatchableError:
      log lvlError, &"[command-server] Failed to read data from connection: {getCurrentExceptionMsg()}"
    finally:
      await reader.closeWait()
      await writer.closeWait()
      await transp.closeWait()

  proc listenForConnection(port: int) {.async.} =
    var server: StreamServer

    try:
      if port < 0 or port > 65535:
        raise newException(ValueError, "command-server.port must be in 0..65535")
      server = createStreamServer(initTAddress("127.0.0.1:" & $port), processClient, {ReuseAddr})
      let localAddress = server.localAddress()
      let self = state()
      self.port = localAddress.port.int
      self.token = commandSecret()
      self.instance = $newId()
      self.started = epochTime()
      self.server = server
      server.start()
      if self.registryEnabled:
        self.registryPath = commandRegistryDir() / (self.instance & ".json")
        let entry = self.instanceInfo()
        entry["token"] = %self.token
        writeCommandRegistry(self.registryPath, entry)
      putEnv("NEV_COMMAND_PORT", $self.port)
      putEnv("NEV_COMMAND_INSTANCE", self.instance)
      putEnv("NEV_COMMAND_TOKEN", self.token)
      log lvlInfo, &"[command-server] Listen for connections on port {localAddress}"
    except CatchableError:
      if server != nil:
        server.close()
      let self = state()
      self.server = nil
      try:
        delEnv("NEV_COMMAND_PORT")
        delEnv("NEV_COMMAND_INSTANCE")
        delEnv("NEV_COMMAND_TOKEN")
      except OSError as e:
        log lvlError, "Failed to clear command-server environment: ", e.msg
      if self.registryPath.len > 0:
        try: removeFile(self.registryPath)
        except OSError as e:
          log lvlError, "Failed to remove command-server registry: ", e.msg
      log lvlError, &"[command-server] Failed to create server on port {port.int}: {getCurrentExceptionMsg()}"
      return

  proc init_module_command_server*() {.cdecl, exportc, dynlib.} =
    try:
      # A Nev launched inside another Nev must not advertise its parent's server.
      delEnv("NEV_COMMAND_PORT")
      delEnv("NEV_COMMAND_INSTANCE")
      delEnv("NEV_COMMAND_TOKEN")
    except OSError as e:
      log lvlError, "Failed to clear inherited command-server port: ", e.msg
      return
    let services = getServices()
    if services == nil:
      log lvlWarn, &"Failed to initialize init_module_command_server: no services found"
      return

    let config = services.getService(ConfigService).getOr:
      return
    let self = CommandServerState(listener: newId())
    {.gcsafe.}: commandState = self

    when commandServerEnabled:
      asyncSpawn listenForIpc(0)
      asyncSpawn listenForIpc(os.getCurrentProcessId())

    let events = getServiceChecked(EventService)
    events.listen(self.listener, "app/initialized",
      proc(event, payload: string) =
        self.registryEnabled = config.runtime.get("command-server.registry.enabled", false)
        if self.registryEnabled:
          self.vcsListener = getServiceChecked(VCSService).onVcsRegistered.subscribe proc(repo: VersionControlSystem) =
            self.publishRegistry()
          events.listen(self.listener, "workspace/*", proc(event, payload: string) =
            self.publishRegistry())
        let port = config.runtime.get("command-server.port", newJNull())
        if port.kind != JNull:
          if port.kind != JInt or port.getBiggestInt < 0 or port.getBiggestInt > 65535:
            log lvlError, "command-server.port must be an integer in 0..65535"
          else:
            asyncSpawn listenForConnection(port.getInt))

  proc shutdown_module_command_server*() {.cdecl, exportc, dynlib.} =
    let self = state()
    if self == nil:
      return
    getServiceChecked(EventService).stopListen(self.listener)
    if self.registryEnabled:
      getServiceChecked(VCSService).onVcsRegistered.unsubscribe(self.vcsListener)
    if self.server != nil:
      self.server.close()
    if self.registryPath.len > 0:
      try: removeFile(self.registryPath)
      except OSError as e:
        log lvlError, "Failed to remove command-server registry: ", e.msg

elif implModule and not defined(wasm):
  proc init_module_command_server*() {.cdecl, exportc, dynlib.} =
    discard

  proc shutdown_module_command_server*() {.cdecl, exportc, dynlib.} =
    discard
