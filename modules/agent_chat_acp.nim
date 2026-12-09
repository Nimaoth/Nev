#use agent_chat chat_history event_service
import std/[json, os, strutils, tables, times]
import results
import agent_chat, chat_history, config_provider, service, event_service
import misc/jsonex as jsonex
import misc/[async_process, connection, custom_async, event, id]
import nuigi/debug/profiler

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}

type
  AcpProvider = ref object of AgentChatProvider
    command: string
    args: seq[string]
    process: AsyncProcess
    connection: Connection
    startImpl: proc(self: AcpProvider): Result[void, AgentChatError] {.gcsafe, raises: [].}
    aliveImpl: proc(self: AcpProvider): bool {.gcsafe, raises: [].}
    closeImpl: proc(self: AcpProvider) {.gcsafe, raises: [].}
    initialized: bool
    supportsList: bool
    supportsLoad: bool
    busy: bool
    writeBusy: bool
    promptInFlight: bool
    nextId: int
    nextPermissionId: uint64
    timeoutSeconds: float
    pendingLine: Future[string]
    generation: uint64
    attachments: int
    sessionAttachments: Table[string, int]
    attachmentEpochs: Table[string, uint64]
    needsRestore: bool
    snapshots: Table[string, AcpReplay]
    permissions: Table[string, AcpPermission]

  AcpProviderConfig = object
    instanceId: string
    source: string
    command: string
    args: seq[string]
    autoStart: bool

  AcpProviderManager = ref object
    store: ConfigStore
    configListener: Id
    providers: seq[AcpProvider]
    ready: bool
    registerImpl: proc(provider: AcpProvider): bool {.gcsafe, raises: [].}
    unregisterImpl: proc(instanceId: string): bool {.gcsafe, raises: [].}

  AcpPermission = ref object
    requestId: JsonNode
    key: string
    sessionId: string
    message: ChatMessage
    responding: bool
    cancelled: bool

  AcpReplay = ref object
    title: string
    sessionId: string
    location: string
    revision: uint64
    activity: ChatActivity
    usage: ChatUsage
    modelConfigId: string
    status: string
    sending: bool
    turnStarted: bool
    cancelling: bool
    cancelRequested: bool
    permissions: seq[AcpPermission]
    echoPrompt: string
    echoText: string
    echoUpdates: seq[JsonNode]
    messages: seq[ChatMessage]
    toolIndices: Table[string, int]
    toolStates: Table[string, JsonNode]
    lastChunkKind: string
    lastChunkId: string
    planIndex: int

proc genericAcpMessage(message: string): string =
  message.replace("Copilot ACP", "ACP agent").replace("Copilot", "ACP agent")

proc acpError[T](code, message: string): Result[T, AgentChatError] =
  Result[T, AgentChatError].err(AgentChatError(code: code,
    message: genericAcpMessage(message)))

proc parseAcpProviderConfigs(data: jsonex.JsonNodeEx):
    Result[seq[AcpProviderConfig], AgentChatError] =
  prof("agentChatAcp.parseProviderConfigs")
  if data == nil or data.kind != jsonex.JsonexNodeKind.JObject:
    return acpError[seq[AcpProviderConfig]]("invalid-config",
      "agent-chat.acp.providers must be an object keyed by provider ID.")
  var configs: seq[AcpProviderConfig]
  for id, item in jsonex.getFields(data):
    if id.len == 0:
      return acpError[seq[AcpProviderConfig]]("invalid-config",
        "ACP provider ID must not be empty.")
    if item == nil or item.kind != jsonex.JsonexNodeKind.JObject:
      return acpError[seq[AcpProviderConfig]]("invalid-config",
        "ACP provider '" & id & "' must be an object.")
    let fields = jsonex.getFields(item)
    let nameNode = fields.getOrDefault("name")
    let commandNode = fields.getOrDefault("command")
    if nameNode == nil or nameNode.kind != jsonex.JsonexNodeKind.JString or jsonex.getStr(nameNode).len == 0 or
        commandNode == nil or commandNode.kind != jsonex.JsonexNodeKind.JString or jsonex.getStr(commandNode).len == 0:
      return acpError[seq[AcpProviderConfig]]("invalid-config",
        "ACP provider '" & id & "' requires non-empty name and command strings.")
    var config = AcpProviderConfig(instanceId: id, source: jsonex.getStr(nameNode),
      command: jsonex.getStr(commandNode))
    let argsNode = fields.getOrDefault("args")
    if argsNode != nil:
      if argsNode.kind != jsonex.JsonexNodeKind.JArray:
        return acpError[seq[AcpProviderConfig]]("invalid-config",
          "ACP provider '" & id & "' args must be an array of strings.")
      for arg in jsonex.getElems(argsNode):
        if arg == nil or arg.kind != jsonex.JsonexNodeKind.JString:
          return acpError[seq[AcpProviderConfig]]("invalid-config",
            "ACP provider '" & id & "' args must be an array of strings.")
        config.args.add jsonex.getStr(arg)
    let autoStartNode = fields.getOrDefault("autoStart")
    if autoStartNode != nil and autoStartNode.kind != jsonex.JsonexNodeKind.JBool:
      return acpError[seq[AcpProviderConfig]]("invalid-config",
        "ACP provider '" & id & "' autoStart must be a boolean.")
    config.autoStart = autoStartNode != nil and jsonex.getBool(autoStartNode)
    configs.add config
  Result[seq[AcpProviderConfig], AgentChatError].ok(configs)

proc stringField(node: JsonNode, key: string): string =
  if node != nil and node.kind == JObject and node.hasKey(key) and
      node[key].kind == JString:
    node[key].getStr()
  else:
    ""

proc parseAcpJson(text: string): Result[JsonNode, AgentChatError] =
  prof("agentChatAcp.parseJson")
  try:
    Result[JsonNode, AgentChatError].ok(parseJson(text))
  except CatchableError:
    acpError[JsonNode]("invalid-json", "Copilot ACP returned invalid JSON.")

proc parseAcpSessions(data: JsonNode): Result[AgentChatSessionPage, AgentChatError] =
  prof("agentChatAcp.parseSessions")
  if data == nil or data.kind != JObject or data{"sessions"} == nil or
      data["sessions"].kind != JArray:
    return acpError[AgentChatSessionPage]("invalid-response", "ACP returned an invalid session list.")
  var page: AgentChatSessionPage
  for item in data["sessions"]:
    let id = item.stringField("sessionId")
    let cwd = item.stringField("cwd")
    if id.len == 0 or cwd.len == 0 or not cwd.isAbsolute:
      return acpError[AgentChatSessionPage]("invalid-response",
        "ACP returned a session without an ID or absolute working directory.")
    let title = item.stringField("title")
    var updatedAt = 0.0
    var updated = item.stringField("updatedAt")
    if updated.len > 0:
      try:
        let fraction = updated.find('.')
        if fraction >= 0:
          var finish = fraction + 1
          while finish < updated.len and updated[finish] in Digits:
            inc finish
          let digits = finish - fraction - 1
          if digits notin 1..9:
            return acpError[AgentChatSessionPage]("invalid-response",
              "ACP returned a session with an invalid update time.")
          updated.insert(repeat('0', 9 - digits), finish)
        let format = if fraction >= 0: "yyyy-MM-dd'T'HH:mm:ss'.'fffffffffzzz"
          else: "yyyy-MM-dd'T'HH:mm:sszzz"
        updatedAt = parseTime(updated, format, utc()).toUnixFloat()
      except ValueError:
        return acpError[AgentChatSessionPage]("invalid-response",
          "ACP returned a session with an invalid update time.")
    page.sessions.add AgentChatSession(id: id,
      title: if title.len > 0: title else: id, location: cwd, updatedAt: updatedAt)
  let cursor = data{"nextCursor"}
  if cursor != nil and cursor.kind != JNull:
    if cursor.kind != JString or cursor.getStr().len == 0:
      return acpError[AgentChatSessionPage]("invalid-response", "ACP returned an invalid session cursor.")
    page.nextCursor = cursor.getStr()
  Result[AgentChatSessionPage, AgentChatError].ok(page)

proc contentText(content: JsonNode): string =
  if content == nil or content.kind != JObject:
    return "[Invalid content]"
  case content.stringField("type")
  of "text":
    content.stringField("text")
  of "image":
    "[Image not displayed]"
  of "audio":
    "[Audio not displayed]"
  of "resource_link":
    "[Resource] " & content.stringField("uri")
  of "resource":
    let resource = content{"resource"}
    let text = resource.stringField("text")
    if text.len > 0: text else: "[Embedded resource] " & resource.stringField("uri")
  else:
    "[Unsupported content: " & content.stringField("type") & "]"

proc toolDetails(state: JsonNode): string =
  prof("agentChatAcp.toolDetails")
  var parts: seq[string]
  let input = state{"rawInput"}
  if input != nil and input.kind != JNull:
    parts.add "Input:\n" & input.pretty()
  let locations = state{"locations"}
  if locations != nil and locations.kind == JArray:
    for location in locations:
      let path = location.stringField("path")
      if path.len > 0:
        var text = path
        if location{"line"} != nil and location["line"].kind == JInt:
          text.add ":" & $location["line"].getInt()
        parts.add text
  let content = state{"content"}
  if content != nil and content.kind == JArray:
    for item in content:
      case item.stringField("type")
      of "content":
        parts.add contentText(item{"content"})
      of "diff":
        parts.add "Diff: " & item.stringField("path") & "\nBefore:\n" &
          item.stringField("oldText") & "\nAfter:\n" & item.stringField("newText")
      of "terminal":
        parts.add "[Terminal output unavailable]"
      else:
        parts.add "[Unsupported tool content: " & item.stringField("type") & "]"
  let output = state{"rawOutput"}
  if (content == nil or content.kind != JArray or content.len == 0) and
      output != nil and output.kind != JNull:
    parts.add "Output:\n" & output.pretty()
  parts.join("\n\n")

proc currentModelName(data: JsonNode): string =
  prof("agentChatAcp.currentModelName")
  if data == nil or data.kind != JObject:
    return ""
  let models = data{"models"}
  if models != nil and models.kind == JObject:
    let current = models.stringField("currentModelId")
    let available = models{"availableModels"}
    if available != nil and available.kind == JArray:
      for item in available:
        if item.stringField("modelId") == current and item.stringField("name").len > 0:
          return item.stringField("name")
    if current.len > 0:
      return current
  let options = data{"configOptions"}
  if options != nil and options.kind == JArray:
    for option in options:
      if option.stringField("category") == "model" or option.stringField("id") == "model":
        let current = option.stringField("currentValue")
        let choices = option{"options"}
        if choices != nil and choices.kind == JArray:
          for choice in choices:
            if choice.stringField("value") == current and choice.stringField("name").len > 0:
              return choice.stringField("name")
        return current
  ""

proc applyModels(replay: AcpReplay, data: JsonNode) =
  prof("agentChatAcp.applyModels")
  let name = currentModelName(data)
  if name.len == 0:
    return
  replay.usage.model = name
  var options: seq[ChatModelOption]
  let models = data{"models"}
  if models != nil and models.kind == JObject:
    replay.usage.modelId = models.stringField("currentModelId")
    replay.modelConfigId = ""
    let available = models{"availableModels"}
    if available != nil and available.kind == JArray:
      for item in available:
        if item.stringField("modelId").len > 0:
          options.add ChatModelOption(id: item.stringField("modelId"),
            name: item.stringField("name"))
  else:
    let configs = data{"configOptions"}
    if configs != nil and configs.kind == JArray:
      for option in configs:
        if option.stringField("category") == "model" or option.stringField("id") == "model":
          replay.usage.modelId = option.stringField("currentValue")
          replay.modelConfigId = option.stringField("id")
          let choices = option{"options"}
          if choices != nil and choices.kind == JArray:
            for choice in choices:
              if choice.stringField("value").len > 0:
                options.add ChatModelOption(id: choice.stringField("value"),
                  name: choice.stringField("name"))
          break
  if options.len > 0:
    var unique: seq[ChatModelOption]
    for option in options:
      var duplicate = false
      for existing in unique:
        if existing.id == option.id or (option.name.len > 0 and existing.name == option.name):
          duplicate = true
          break
      if not duplicate:
        unique.add option
    replay.usage.models = unique

proc applyReplay(replay: AcpReplay, params: JsonNode): Result[void, AgentChatError] =
  prof("agentChatAcp.applyReplay")
  if params == nil or params.kind != JObject or params.stringField("sessionId") != replay.sessionId or
      params{"update"} == nil or params["update"].kind != JObject:
    return acpError[void]("invalid-response", "ACP returned an invalid session update during replay.")
  let update = params["update"]
  let kind = update.stringField("sessionUpdate")
  case kind
  of "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
    let content = update{"content"}
    if content == nil or content.kind != JObject or content.stringField("type").len == 0 or
        (content.stringField("type") == "text" and
         (content{"text"} == nil or content["text"].kind != JString)):
      return acpError[void]("invalid-response", "ACP returned an invalid message chunk.")
    let messageId = update.stringField("messageId")
    if replay.messages.len == 0 or replay.lastChunkKind != kind or replay.lastChunkId != messageId:
      if kind == "user_message_chunk":
        replay.planIndex = -1
      let id = "acp-replay-" & $replay.messages.len
      let role = if kind == "user_message_chunk": User else: Assistant
      let thought = kind == "agent_thought_chunk"
      replay.messages.add ChatMessage(id: id, role: role,
        author: if role == User: "You" else: "Agent",
        blocks: @[ChatBlock(id: id & "-content",
          kind: if thought: Output else: Text,
          title: if thought: "Thinking" else: "",
          isThinking: thought,
          initiallyCollapsed: thought)])
    replay.messages[^1].blocks[0].text.add contentText(content)
    replay.lastChunkKind = kind
    replay.lastChunkId = messageId
  of "tool_call", "tool_call_update":
    let id = update.stringField("toolCallId")
    if id.len == 0 or (kind == "tool_call_update" and not replay.toolIndices.hasKey(id)) or
        (kind == "tool_call" and replay.toolIndices.hasKey(id)):
      return acpError[void]("invalid-response", "ACP returned an invalid tool call during replay.")
    if kind == "tool_call":
      let messageId = "acp-replay-" & $replay.messages.len
      replay.toolIndices[id] = replay.messages.len
      replay.toolStates[id] = newJObject()
      replay.messages.add ChatMessage(id: messageId, role: Tool, author: "Agent",
        blocks: @[ChatBlock(id: messageId & "-content", kind: Output, initiallyCollapsed: true)])
    let state = replay.toolStates[id]
    for key, value in update:
      if key != "sessionUpdate" and key != "toolCallId" and value.kind != JNull:
        state[key] = value
    let index = replay.toolIndices[id]
    var title = state.stringField("title")
    if title.len == 0:
      title = "Tool call"
    let status = state.stringField("status")
    replay.messages[index].blocks[0].stepStatus = case status
      of "pending", "in_progress": StepPending
      of "completed": StepCompleted
      of "failed": StepFailed
      else: StepUnknown
    if replay.turnStarted:
      if replay.messages[index].blocks[0].startedAt == 0:
        replay.messages[index].blocks[0].startedAt = epochTime()
      if status in ["completed", "failed"] and
          replay.messages[index].blocks[0].finishedAt == 0:
        replay.messages[index].blocks[0].finishedAt = epochTime()
    replay.messages[index].blocks[0].title = title
    replay.messages[index].blocks[0].text = toolDetails(state)
    if kind == "tool_call":
      replay.lastChunkKind = ""
  of "plan":
    let entries = update{"entries"}
    if entries == nil or entries.kind != JArray:
      return acpError[void]("invalid-response", "ACP returned an invalid plan.")
    var lines: seq[string]
    for entry in entries:
      lines.add "[" & entry.stringField("status") & "] " & entry.stringField("content")
    if replay.planIndex < 0:
      let id = "acp-replay-" & $replay.messages.len
      replay.planIndex = replay.messages.len
      replay.messages.add ChatMessage(id: id, role: Assistant, author: "Agent",
        blocks: @[ChatBlock(id: id & "-content", kind: Output, title: "Plan",
          initiallyCollapsed: true, isThinking: true)])
      replay.lastChunkKind = ""
    replay.messages[replay.planIndex].blocks[0].text = lines.join("\n")
  of "session_info_update":
    let title = update{"title"}
    if title != nil and title.kind == JString:
      replay.title = title.getStr()
  of "usage_update":
    let size = update{"size"}
    let used = update{"used"}
    if size != nil and size.kind in {JsonNodeKind.JInt, JsonNodeKind.JFloat}:
      replay.usage.contextSize = size.getInt().int64
    if used != nil and used.kind in {JsonNodeKind.JInt, JsonNodeKind.JFloat}:
      replay.usage.contextUsed = used.getInt().int64
    let cost = update{"cost"}
    if cost != nil and cost.kind == JObject and cost{"amount"} != nil and
        cost["amount"].kind in {JsonNodeKind.JInt, JsonNodeKind.JFloat}:
      replay.usage.hasCost = true
      replay.usage.cost = cost["amount"].getFloat()
      replay.usage.currency = cost.stringField("currency")
  of "config_option_update":
    replay.applyModels(update)
  of "available_commands_update", "current_mode_update":
    discard
  else:
    if kind.len == 0:
      return acpError[void]("invalid-response", "ACP returned a session update without a type.")
    let id = "acp-replay-" & $replay.messages.len
    replay.messages.add ChatMessage(id: id, role: System, author: "Agent",
      blocks: @[ChatBlock(id: id & "-content", kind: Text,
        text: "[Unsupported ACP update: " & kind & "]")])
    replay.lastChunkKind = ""
  Result[void, AgentChatError].ok()

when implModule:
  import misc/custom_logger
  logCategory "agent-chat-acp"

  var gAcpManager: AcpProviderManager
  var gAcpStartupListener: Id

  proc closeProcess(self: AcpProvider) =
    if self.process != nil:
      try:
        self.process.terminate()
      except OSError as e:
        log lvlError, "Failed to terminate ACP process: ", e.msg
      self.process.destroy()
      self.process = nil
    self.connection = nil

  proc resolveAcpCommand(command: string): Result[string, AgentChatError] =
    when defined(windows):
      try:
        let resolved = findExe(command, followSymlinks = false)
        if resolved.len > 0:
          return Result[string, AgentChatError].ok(resolved)
      except OSError as e:
        return acpError[string]("command-resolution-failed",
          "Could not resolve the ACP command: " & e.msg)
    Result[string, AgentChatError].ok(command)

  proc startProcess(self: AcpProvider): Result[void, AgentChatError] =
    let resolved = resolveAcpCommand(self.command)
    if resolved.isErr:
      return Result[void, AgentChatError].err(resolved.error)
    when defined(windows):
      let command = resolved.value.toLowerAscii().strip(leading = false, chars = {' ', '.'})
      if command.endsWith(".cmd") or command.endsWith(".bat"):
        const unsafe = {'&', '|', '<', '>', '^', '%', '!', '"', '\r', '\n', '\0'}
        if resolved.value.find(unsafe) >= 0:
          return acpError[void]("unsafe-command",
            "The ACP batch command path contains characters that cannot be passed safely.")
        for arg in self.args:
          if arg.find(unsafe) >= 0:
            return acpError[void]("unsafe-argument",
              "An ACP batch command argument contains characters that cannot be passed safely.")
    self.process = startAsyncProcess(resolved.value, self.args, autoRestart = false,
      autoStart = false, killOnExit = true)
    var started = false
    try:
      started = self.process.start()
    except CatchableError as e:
      log lvlError, "Failed to start ACP process: ", e.msg
    if not started:
      self.process.destroy()
      self.process = nil
      return acpError[void]("start-failed", "Could not start the configured ACP command. Check its installation and settings.")
    self.connection = newAsyncProcessConnection(self.process)
    Result[void, AgentChatError].ok()

  proc processAlive(self: AcpProvider): bool =
    try:
      self.process != nil and self.process.isAlive
    except OSError as e:
      log lvlError, "Failed to check ACP process: ", e.msg
      false

  proc disconnect(self: AcpProvider, message = "Copilot ACP disconnected. Reopen the session to reconnect.") =
    let message = genericAcpMessage(message)
    inc self.generation
    self.initialized = false
    self.supportsList = false
    self.supportsLoad = false
    self.pendingLine = nil
    if self.snapshots.len > 0 and self.attachments > 0:
      self.needsRestore = true
    for session in self.snapshots.values:
      for permission in session.permissions:
        inc session.revision
        self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
          revision: session.revision, kind: ChatMessageRemoved, messageId: permission.message.id))
      session.permissions.setLen(0)
      if session.activity != ChatActivityUnknown:
        session.activity = ChatActivityUnknown
        inc session.revision
        self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
          revision: session.revision, kind: ChatActivityUpdated, activity: ChatActivityUnknown))
      inc session.revision
      self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
        revision: session.revision, kind: ChatStatusUpdated,
        presentationStatus: ChatDisconnected, status: message))
    self.snapshots.clear()
    self.permissions.clear()
    if self.closeImpl != nil:
      self.closeImpl(self)

  proc handleUpdate(self: AcpProvider, params: JsonNode, replay: AcpReplay):
      Result[void, AgentChatError] =
    prof("agentChatAcp.handleUpdate")
    if params == nil or params.kind != JObject or params.stringField("sessionId").len == 0:
      return acpError[void]("invalid-response", "ACP returned an invalid session update.")
    let sessionId = params.stringField("sessionId")
    if replay != nil and sessionId == replay.sessionId:
      return replay.applyReplay(params)
    if not self.snapshots.hasKey(sessionId):
      return Result[void, AgentChatError].ok()
    let state = self.snapshots[sessionId]
    let update = params{"update"}
    let kind = update.stringField("sessionUpdate")
    if state.echoPrompt.len > 0:
      if kind == "user_message_chunk":
        let content = update{"content"}
        if content != nil and content.kind == JObject and
            content.stringField("type") == "text" and content{"text"} != nil and
            content["text"].kind == JString:
          let text = state.echoText & content["text"].getStr()
          if state.echoPrompt.startsWith(text):
            state.echoText = text
            state.echoUpdates.add params
            if text == state.echoPrompt:
              state.echoPrompt = ""
              state.echoUpdates.setLen(0)
            return Result[void, AgentChatError].ok()
      if kind notin ["available_commands_update", "current_mode_update",
          "config_option_update", "session_info_update", "usage_update"]:
        state.echoPrompt = ""
        let buffered = move(state.echoUpdates)
        state.echoUpdates = @[]
        for item in buffered:
          let applied = self.handleUpdate(item, nil)
          if applied.isErr:
            return applied
    let oldSessionTitle = state.title
    let oldUsage = state.usage
    let oldCount = state.messages.len
    var index = -1
    case kind
    of "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
      if oldCount > 0:
        index = oldCount - 1
    of "tool_call_update":
      index = state.toolIndices.getOrDefault(update.stringField("toolCallId"), -1)
    of "plan":
      index = state.planIndex
    else:
      discard
    var oldText, oldTitle: string
    var oldStatus = StepUnknown
    if index >= 0:
      oldText = state.messages[index].blocks[0].text
      oldTitle = state.messages[index].blocks[0].title
      oldStatus = state.messages[index].blocks[0].stepStatus
    let applied = state.applyReplay(params)
    if applied.isErr:
      return applied
    if state.usage != oldUsage:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatUsageUpdated, usage: state.usage))
    if state.title != oldSessionTitle:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatSessionTitleUpdated, title: state.title))
    if state.messages.len > oldCount:
      index = state.messages.high
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatMessageInserted, message: state.messages[index],
        beforeMessageId: if state.permissions.len > 0: state.permissions[0].message.id else: ""))
    elif index >= 0 and (state.messages[index].blocks[0].text != oldText or
        state.messages[index].blocks[0].stepStatus != oldStatus or
        state.messages[index].blocks[0].title != oldTitle):
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatMessageUpdated, messageId: state.messages[index].id,
        message: state.messages[index]))
    Result[void, AgentChatError].ok()

  proc emitActivity(self: AcpProvider, state: AcpReplay, activity: ChatActivity) =
    if state.activity != activity:
      state.activity = activity
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: state.sessionId,
        revision: state.revision, kind: ChatActivityUpdated, activity: activity))

  proc emitStatus(self: AcpProvider, state: AcpReplay, status: string,
      presentationStatus = ChatReady) =
    let status = genericAcpMessage(status)
    state.status = status
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: state.sessionId,
      revision: state.revision, kind: ChatStatusUpdated, status: status,
      presentationStatus: presentationStatus))

  proc currentSnapshot(state: AcpReplay): AgentChatSnapshot =
    prof("agentChatAcp.currentSnapshot")
    var messages = state.messages
    for permission in state.permissions:
      messages.add permission.message
    AgentChatSnapshot(messages: messages, revision: state.revision, title: state.title,
      activity: state.activity, status: genericAcpMessage(state.status), usage: state.usage)

  proc sendMessage(self: AcpProvider, message: JsonNode,
      allowed: proc(): bool {.gcsafe, raises: [].} = nil):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let generation = self.generation
    try:
      while self.writeBusy and self.available and generation == self.generation:
        await sleepAsync(10)
      if not self.available or generation != self.generation or self.connection == nil or
          not self.aliveImpl(self):
        return acpError[void]("disconnected", "Copilot ACP connection closed.")
      self.writeBusy = true
      defer: self.writeBusy = false
      if allowed != nil and not allowed():
        return acpError[void]("stale-permission", "The permission request is no longer available.")
      let write = self.connection.send($message & "\n")
      if write == nil:
        return acpError[void]("disconnected", "Copilot ACP input is closed.")
      await write
      if not self.available or generation != self.generation or not self.aliveImpl(self):
        return acpError[void]("disconnected", "Copilot ACP connection closed while writing.")
      return Result[void, AgentChatError].ok()
    except CancelledError:
      return acpError[void]("cancelled", "Copilot ACP write was cancelled.")
    except CatchableError:
      return acpError[void]("disconnected", "Copilot ACP connection closed while writing.")

  proc removePermission(self: AcpProvider, permission: AcpPermission) =
    if self.permissions.getOrDefault(permission.key) != permission:
      return
    self.permissions.del(permission.key)
    let state = self.snapshots.getOrDefault(permission.sessionId)
    if state == nil:
      return
    for i, item in state.permissions:
      if item == permission:
        state.permissions.delete(i)
        break
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: state.sessionId, revision: state.revision,
      kind: ChatMessageRemoved, messageId: permission.message.id))
    if state.permissions.len == 0 and state.turnStarted and not state.cancelRequested:
      self.emitStatus(state, "Copilot is responding.")

  proc permissionResult(id: JsonNode, choice: string): JsonNode =
    if choice.len == 0:
      %*{"jsonrpc": "2.0", "id": id, "result": {"outcome": {"outcome": "cancelled"}}}
    else:
      %*{"jsonrpc": "2.0", "id": id,
        "result": {"outcome": {"outcome": "selected", "optionId": choice}}}

  proc cancelPermissions(self: AcpProvider, state: AcpReplay):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    while state.permissions.len > 0:
      let permission = state.permissions[0]
      try:
        while (permission.responding or permission.cancelled) and
            self.permissions.getOrDefault(permission.key) == permission:
          await sleepAsync(10)
      except CancelledError:
        return acpError[void]("cancelled", "Cancelling Copilot permissions was interrupted.")
      if self.permissions.getOrDefault(permission.key) != permission:
        continue
      permission.responding = true
      let sent = await self.sendMessage(permissionResult(permission.requestId, ""))
      permission.responding = false
      if sent.isErr:
        return sent
      self.removePermission(permission)
    return Result[void, AgentChatError].ok()

  proc receivePermission(self: AcpProvider, request: JsonNode):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let id = request["id"]
    let params = request{"params"}
    let sessionId = params.stringField("sessionId")
    let tool = if params != nil: params{"toolCall"} else: nil
    let options = if params != nil: params{"options"} else: nil
    var valid = id.kind in {JsonNodeKind.JString, JsonNodeKind.JInt} and sessionId.len > 0 and
      tool != nil and tool.kind == JObject and tool.stringField("toolCallId").len > 0 and
      options != nil and options.kind == JArray and options.len > 0
    var choices: seq[ChatInteractionChoice]
    var seen = initTable[string, bool]()
    if valid:
      for option in options:
        let optionId = option.stringField("optionId")
        let name = option.stringField("name")
        let kind = option.stringField("kind")
        let label = case kind
          of "allow_once": "Allow once"
          of "allow_always": "Allow always"
          of "reject_once": "Reject once"
          of "reject_always": "Reject always"
          else: ""
        if optionId.len == 0 or name.len == 0 or label.len == 0 or seen.hasKey(optionId):
          valid = false
          break
        seen[optionId] = true
        choices.add ChatInteractionChoice(id: optionId, label: label & ": " & name)
    let state = self.snapshots.getOrDefault(sessionId)
    if not valid:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "Invalid permission request"}})
    if self.permissions.hasKey($id):
      return acpError[void]("invalid-response", "Copilot ACP reused a pending permission request ID.")
    if state == nil:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32002, "message": "Unknown session", "data": {"sessionId": sessionId}}})
    if not state.turnStarted:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "No active prompt turn"}})
    if state.cancelRequested:
      return await self.sendMessage(permissionResult(id, ""))
    var details = newJObject()
    let toolId = tool.stringField("toolCallId")
    if state.toolStates.hasKey(toolId):
      for key, value in state.toolStates[toolId]:
        details[key] = value
    for key, value in tool:
      if value.kind != JNull:
        details[key] = value
    var text = "Tool call: " & toolId
    let kind = details.stringField("kind")
    if kind.len > 0:
      text.add "\nKind: " & kind
    let title = details.stringField("title")
    if title.len > 0:
      text.add "\n" & title
    let extra = toolDetails(details)
    if extra.len > 0:
      text.add "\n\n" & extra
    else:
      text.add "\nNo operation details provided."
    inc self.nextPermissionId
    let messageId = "acp-permission-" & $self.nextPermissionId
    let permission = AcpPermission(requestId: id, key: $id, sessionId: sessionId,
      message: ChatMessage(id: messageId, role: System, author: "Agent",
        blocks: @[ChatBlock(id: messageId & "-choice", kind: Interaction,
          title: "Permission requested" & (if kind.len > 0: ": " & kind else: ""),
          text: text, choices: choices, overlay: true)]))
    self.permissions[permission.key] = permission
    state.permissions.add permission
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
      kind: ChatMessageInserted, message: permission.message))
    self.emitStatus(state, "Copilot is waiting for permission.")
    return Result[void, AgentChatError].ok()

  proc handleMessage(self: AcpProvider, response: JsonNode, replay: AcpReplay):
      Future[Result[bool, AgentChatError]] {.async: (raises: []).} =
    if response.kind != JObject or response.stringField("jsonrpc") != "2.0":
      return acpError[bool]("invalid-response", "Copilot ACP returned an invalid JSON-RPC message.")
    if not response.hasKey("method"):
      return Result[bool, AgentChatError].ok(false)
    if response.hasKey("id"):
      if response.stringField("method") == "session/request_permission":
        let received = await self.receivePermission(response)
        if received.isErr:
          return Result[bool, AgentChatError].err(received.error)
      else:
        let sent = await self.sendMessage(%*{"jsonrpc": "2.0", "id": response["id"],
          "error": {"code": -32601, "message": "Method not supported"}})
        if sent.isErr:
          return Result[bool, AgentChatError].err(sent.error)
    elif response.stringField("method") == "$/cancel_request":
      let id = response{"params", "id"}
      if id != nil and id.kind in {JsonNodeKind.JString, JsonNodeKind.JInt}:
        let permission = self.permissions.getOrDefault($id)
        if permission != nil:
          permission.cancelled = true
          try:
            while permission.responding and self.permissions.getOrDefault(permission.key) == permission:
              await sleepAsync(10)
          except CancelledError:
            return acpError[bool]("cancelled", "Copilot permission cancellation was interrupted.")
          if self.permissions.getOrDefault(permission.key) != permission:
            return Result[bool, AgentChatError].ok(true)
          permission.responding = true
          let sent = await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
            "error": {"code": -32800, "message": "Request cancelled"}})
          permission.responding = false
          if sent.isErr:
            return Result[bool, AgentChatError].err(sent.error)
          self.removePermission(permission)
    elif response.stringField("method") == "session/update":
      let applied = self.handleUpdate(response{"params"}, replay)
      if applied.isErr:
        return Result[bool, AgentChatError].err(applied.error)
    return Result[bool, AgentChatError].ok(true)

  proc nextLine(self: AcpProvider): Future[string] {.raises: [IOError].} =
    if self.pendingLine == nil:
      self.pendingLine = self.connection.recvLine()
    self.pendingLine

  proc drainIncoming(self: AcpProvider) {.async: (raises: []).} =
    defer: self.busy = false
    let generation = self.generation
    try:
      for i in 0 ..< 100:
        if generation != self.generation:
          return
        let line = self.nextLine()
        if not line.finished():
          return
        self.pendingLine = nil
        let parsed = parseAcpJson(line.read())
        if parsed.isErr:
          self.disconnect(parsed.error.message)
          return
        let handled = await self.handleMessage(parsed.value, nil)
        if generation != self.generation:
          return
        if handled.isErr:
          self.disconnect(handled.error.message)
          return
        if not handled.value:
          self.disconnect("Copilot ACP returned an unexpected response.")
          return
    except CatchableError:
      if generation == self.generation:
        self.disconnect("Copilot ACP connection closed.")

  proc tickAcp(provider: AgentChatProvider) =
    prof("agentChatAcp.tickAcp")
    let self = AcpProvider(provider)
    if not self.initialized or self.busy:
      return
    if not self.aliveImpl(self):
      self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
      return
    self.busy = true
    asyncSpawn self.drainIncoming()

  proc request(self: AcpProvider, methodName: string, params: JsonNode,
      replay: AcpReplay = nil, timed = true,
      onSent: proc() {.gcsafe, raises: [].} = nil):
      Future[Result[JsonNode, AgentChatError]] {.async: (raises: []).} =
    inc self.nextId
    let id = self.nextId
    let generation = self.generation
    let request = %*{"jsonrpc": "2.0", "id": id, "method": methodName, "params": params}
    try:
      let sent = await self.sendMessage(request)
      if sent.isErr:
        self.disconnect(sent.error.message)
        return Result[JsonNode, AgentChatError].err(sent.error)
      if onSent != nil:
        onSent()
      let deadline = epochTime() + self.timeoutSeconds
      while true:
        if generation != self.generation:
          return acpError[JsonNode]("disconnected", "Copilot ACP connection closed.")
        if not self.available:
          self.disconnect()
          return acpError[JsonNode]("disconnected", "Copilot ACP provider is shut down.")
        if timed and epochTime() >= deadline:
          self.disconnect()
          return acpError[JsonNode]("timeout", "Copilot ACP request timed out.")
        let line = self.nextLine()
        while not line.finished():
          if generation != self.generation:
            return acpError[JsonNode]("disconnected", "Copilot ACP connection closed.")
          if not self.available or not self.aliveImpl(self):
            self.disconnect()
            return acpError[JsonNode]("disconnected", "Copilot ACP process exited.")
          if timed and epochTime() >= deadline:
            self.disconnect()
            return acpError[JsonNode]("timeout", "Copilot ACP request timed out.")
          await sleepAsync(10)
        self.pendingLine = nil
        let text = line.read()
        let parsed = parseAcpJson(text)
        if parsed.isErr:
          self.disconnect()
          return Result[JsonNode, AgentChatError].err(parsed.error)
        let response = parsed.value
        let handled = await self.handleMessage(response, replay)
        if handled.isErr:
          self.disconnect()
          return Result[JsonNode, AgentChatError].err(handled.error)
        if handled.value:
          continue
        if not response.hasKey("id") or response["id"].kind != JInt or
            response["id"].getInt() != id or
            response.hasKey("result") == response.hasKey("error"):
          self.disconnect()
          return acpError[JsonNode]("invalid-response", "Copilot ACP returned an invalid JSON-RPC response.")
        if response.hasKey("error"):
          let error = response["error"]
          if error.kind != JObject or error{"code"} == nil or error["code"].kind != JInt:
            self.disconnect()
            return acpError[JsonNode]("invalid-response", "Copilot ACP returned an invalid JSON-RPC error.")
          let code = error["code"].getInt()
          if code == -32000:
            return acpError[JsonNode]("authentication-required",
              "The ACP agent requires authentication. Sign in with its CLI and refresh.")
          return acpError[JsonNode]("rpc-error", "Copilot ACP request failed (JSON-RPC code " & $code & ").")
        return Result[JsonNode, AgentChatError].ok(response["result"])
    except IOError:
      self.disconnect()
      return acpError[JsonNode]("disconnected", "Copilot ACP connection closed.")
    except CancelledError:
      self.disconnect()
      return acpError[JsonNode]("cancelled", "Copilot ACP request was cancelled.")
    except CatchableError:
      self.disconnect()
      return acpError[JsonNode]("disconnected", "Copilot ACP transport failed.")

  proc ensureInitialized(self: AcpProvider):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    if self.initialized and not self.aliveImpl(self):
      self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
    if self.needsRestore:
      return acpError[void]("disconnected",
        "Copilot ACP disconnected. Close all Copilot sessions, then reopen one to reconnect.")
    if not self.initialized:
      let started = self.startImpl(self)
      if started.isErr:
        return started
      let init = await self.request("initialize", %*{
        "protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": "nev", "version": "0.1.0"}})
      if init.isErr:
        self.disconnect()
        return Result[void, AgentChatError].err(init.error)
      let value = init.value
      if value.kind != JObject or value{"protocolVersion"} == nil or
          value["protocolVersion"].kind != JInt or value["protocolVersion"].getInt() != 1:
        self.disconnect()
        return acpError[void]("unsupported-version", "Copilot ACP did not negotiate protocol version 1.")
      let caps = value{"agentCapabilities", "sessionCapabilities", "list"}
      self.supportsList = caps != nil and caps.kind == JObject
      let load = value{"agentCapabilities", "loadSession"}
      self.supportsLoad = load != nil and load.kind == JBool and load.getBool()
      self.initialized = true
    return Result[void, AgentChatError].ok()

  proc acquire(self: AcpProvider, failDuringPrompt = false,
      cancelled: proc(): bool {.gcsafe, raises: [].} = nil):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    while self.busy and self.available:
      if cancelled != nil and cancelled():
        return acpError[void]("cancelled", "Queued Copilot prompt cancelled.")
      if failDuringPrompt and self.promptInFlight:
        return acpError[void]("prompt-pending",
          "Copilot is responding. Try again after the current turn finishes.")
      try:
        await sleepAsync(10)
      except CancelledError:
        return acpError[void]("cancelled", "Copilot ACP request was cancelled.")
    if not self.available:
      return acpError[void]("disconnected", "Copilot ACP provider is shut down.")
    if cancelled != nil and cancelled():
      return acpError[void]("cancelled", "Queued Copilot prompt cancelled.")
    if self.needsRestore:
      return acpError[void]("disconnected",
        "Copilot ACP disconnected. Close all Copilot sessions, then reopen one to reconnect.")
    self.busy = true
    return Result[void, AgentChatError].ok()

  proc listAcpSessions(provider: AgentChatProvider, cursor: string,
      limit: int): Future[Result[AgentChatSessionPage, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    let acquired = await self.acquire(failDuringPrompt = true)
    if acquired.isErr:
      return Result[AgentChatSessionPage, AgentChatError].err(acquired.error)
    defer: self.busy = false
    let initialized = await self.ensureInitialized()
    if initialized.isErr:
      return Result[AgentChatSessionPage, AgentChatError].err(initialized.error)
    if not self.supportsList:
      return acpError[AgentChatSessionPage]("unsupported", "This ACP agent does not support listing sessions.")
    var params = newJObject()
    if cursor.len > 0:
      params["cursor"] = %cursor
    let response = await self.request("session/list", params)
    if response.isErr:
      return Result[AgentChatSessionPage, AgentChatError].err(response.error)
    return parseAcpSessions(response.value)

  proc createAcpSession(provider: AgentChatProvider, location: string):
      Future[Result[AgentChatSession, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if location.len == 0 or not location.isAbsolute:
      return acpError[AgentChatSession]("invalid-location",
        "ACP requires an absolute working directory.")
    let acquired = await self.acquire(failDuringPrompt = true)
    if acquired.isErr:
      return Result[AgentChatSession, AgentChatError].err(acquired.error)
    defer: self.busy = false
    let initialized = await self.ensureInitialized()
    if initialized.isErr:
      return Result[AgentChatSession, AgentChatError].err(initialized.error)
    let response = await self.request("session/new", %*{
      "cwd": location, "mcpServers": []})
    if response.isErr:
      return Result[AgentChatSession, AgentChatError].err(response.error)
    let id = response.value.stringField("sessionId")
    if id.len == 0 or self.snapshots.hasKey(id):
      return acpError[AgentChatSession]("invalid-response",
        "ACP returned an invalid or duplicate session ID.")
    let created = AcpReplay(sessionId: id, location: location, planIndex: -1,
      status: "Connected to Copilot ACP.", activity: ChatActivityIdle,
      toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
    created.applyModels(response.value)
    self.snapshots[id] = created
    return Result[AgentChatSession, AgentChatError].ok(
      AgentChatSession(id: id, title: id, location: location))

  proc loadAcpSession(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[AgentChatSnapshot, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if session.sessionId.len == 0 or session.location.len == 0 or not session.location.isAbsolute:
      return acpError[AgentChatSnapshot]("invalid-session", "ACP session requires an ID and absolute working directory.")
    if self.available and self.initialized and not self.needsRestore and self.aliveImpl(self) and
        self.snapshots.hasKey(session.sessionId):
      let state = self.snapshots[session.sessionId]
      if state.location != session.location:
        return acpError[AgentChatSnapshot]("invalid-session", "ACP session location changed.")
      return Result[AgentChatSnapshot, AgentChatError].ok(state.currentSnapshot())
    let acquired = await self.acquire(failDuringPrompt = true)
    if acquired.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(acquired.error)
    defer: self.busy = false
    let initialized = await self.ensureInitialized()
    if initialized.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(initialized.error)
    if not self.supportsLoad:
      return acpError[AgentChatSnapshot]("unsupported", "This ACP agent does not support loading session history.")
    let key = session.sessionId
    if self.snapshots.hasKey(key):
      let state = self.snapshots[key]
      if state.location != session.location:
        return acpError[AgentChatSnapshot]("invalid-session", "ACP session location changed.")
      return Result[AgentChatSnapshot, AgentChatError].ok(state.currentSnapshot())
    let replay = AcpReplay(sessionId: session.sessionId, location: session.location, planIndex: -1,
      status: "Connected to Copilot ACP.",
      toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
    let response = await self.request("session/load", %*{
      "sessionId": session.sessionId, "cwd": session.location, "mcpServers": []}, replay)
    if response.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(response.error)
    if response.value.kind != JObject:
      self.disconnect()
      return acpError[AgentChatSnapshot]("invalid-response", "ACP returned an invalid session load response.")
    replay.applyModels(response.value)
    let snapshot = replay.currentSnapshot()
    self.snapshots[key] = replay
    return Result[AgentChatSnapshot, AgentChatError].ok(snapshot)

  proc sendAcpPrompt(provider: AgentChatProvider, session: AgentChatSessionRef,
      prompt: string): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    if session.sessionId.len == 0 or prompt.strip().len == 0:
      return acpError[void]("invalid-prompt", "A session and nonempty prompt are required.")
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Open and load the Copilot session before sending a prompt.")
    if state.sending or state.cancelling:
      return acpError[void]("prompt-pending", "A prompt is already running for this Copilot session.")
    state.sending = true
    state.cancelRequested = false
    let epoch = self.attachmentEpochs.getOrDefault(session.sessionId)
    try:
      let acquired = await self.acquire(cancelled = proc(): bool = state.cancelRequested)
      if acquired.isErr:
        if acquired.error.code == "cancelled" and state.cancelRequested:
          return Result[void, AgentChatError].ok()
        return Result[void, AgentChatError].err(acquired.error)
      defer: self.busy = false
      if not self.initialized or not self.aliveImpl(self):
        self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
        return acpError[void]("disconnected", "Copilot ACP process exited before prompt submission.")
      if self.snapshots.getOrDefault(session.sessionId) != state or
          self.sessionAttachments.getOrDefault(session.sessionId) == 0 or
          self.attachmentEpochs.getOrDefault(session.sessionId) != epoch:
        return acpError[void]("disconnected", "Copilot session was detached before prompt submission.")
      if state.cancelRequested:
        return Result[void, AgentChatError].ok()
      self.promptInFlight = true
      defer: self.promptInFlight = false
      state.turnStarted = true
      let response = await self.request("session/prompt", %*{
        "sessionId": session.sessionId, "prompt": [{"type": "text", "text": prompt}]},
        timed = false, onSent = proc() =
          let id = "acp-replay-" & $state.messages.len
          state.messages.add ChatMessage(id: id, role: User, author: "You",
            blocks: @[ChatBlock(id: id & "-content", kind: Text, text: prompt)])
          state.lastChunkKind = ""
          state.planIndex = -1
          state.echoPrompt = prompt
          state.echoText = ""
          state.echoUpdates = @[]
          inc state.revision
          self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
            revision: state.revision, kind: ChatMessageInserted, message: state.messages[^1]))
          self.emitStatus(state, "Copilot is responding.")
          self.emitActivity(state, ChatActivityActive))
      if self.snapshots.getOrDefault(session.sessionId) != state:
        if response.isErr:
          return Result[void, AgentChatError].err(response.error)
        return acpError[void]("disconnected", "Copilot ACP disconnected during the prompt.")
      let permissionsCancelled = await self.cancelPermissions(state)
      if permissionsCancelled.isErr:
        self.disconnect(permissionsCancelled.error.message)
        return permissionsCancelled
      if self.snapshots.getOrDefault(session.sessionId) != state:
        return acpError[void]("disconnected", "Copilot ACP disconnected during the prompt.")
      state.echoPrompt = ""
      let buffered = move(state.echoUpdates)
      state.echoUpdates = @[]
      for item in buffered:
        let applied = self.handleUpdate(item, nil)
        if applied.isErr:
          self.disconnect(applied.error.message)
          return applied
      state.lastChunkKind = ""
      self.emitActivity(state, ChatActivityIdle)
      if response.isErr:
        self.emitStatus(state, response.error.message, ChatFailed)
        return Result[void, AgentChatError].err(response.error)
      let reason = response.value.stringField("stopReason")
      case reason
      of "end_turn":
        self.emitStatus(state, "Connected to Copilot ACP.")
      of "cancelled":
        self.emitStatus(state, "Copilot turn was cancelled.")
      of "max_tokens", "max_turn_requests", "refusal":
        self.emitStatus(state, "Copilot turn ended: " & reason & ".")
      else:
        self.disconnect("Copilot ACP returned an invalid prompt response.")
        return acpError[void]("invalid-response", "Copilot ACP returned an invalid prompt response.")
      return Result[void, AgentChatError].ok()
    finally:
      state.turnStarted = false
      state.sending = false
      if not state.cancelling:
        state.cancelRequested = false

  proc cancelAcpTurn(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or not self.initialized or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    if not state.sending:
      return acpError[void]("no-active-turn", "There is no active Copilot turn to cancel.")
    if state.cancelRequested:
      return Result[void, AgentChatError].ok()
    state.cancelRequested = true
    if not state.turnStarted:
      self.emitStatus(state, "Queued Copilot prompt cancelled.")
      return Result[void, AgentChatError].ok()
    state.cancelling = true
    try:
      let sent = await self.sendMessage(%*{"jsonrpc": "2.0", "method": "session/cancel",
        "params": {"sessionId": session.sessionId}})
      if sent.isErr:
        self.disconnect(sent.error.message)
        return sent
      if self.snapshots.getOrDefault(session.sessionId) != state:
        return acpError[void]("disconnected", "Copilot ACP disconnected during cancellation.")
      if state.sending:
        self.emitStatus(state, "Cancelling Copilot turn...")
      let cancelled = await self.cancelPermissions(state)
      if cancelled.isErr:
        self.disconnect(cancelled.error.message)
        return cancelled
      return Result[void, AgentChatError].ok()
    finally:
      state.cancelling = false
      if not state.sending:
        state.cancelRequested = false

  proc respondAcpPermission(provider: AgentChatProvider, session: AgentChatSessionRef,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or not self.initialized or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    var permission: AcpPermission
    for candidate in state.permissions:
      if candidate.message.id == messageId and candidate.message.blocks[0].id == blockId:
        permission = candidate
        break
    if permission == nil or state.cancelRequested:
      return acpError[void]("unknown-permission", "This Copilot permission request is no longer pending.")
    if response.cancelled or response.rejected or response.freeform.len > 0 or response.choiceId.len == 0:
      return acpError[void]("invalid-response", "Choose one of the offered Copilot permission options.")
    var valid = false
    for choice in permission.message.blocks[0].choices:
      if choice.id == response.choiceId:
        valid = true
        break
    if not valid:
      return acpError[void]("invalid-response", "Choose one of the offered Copilot permission options.")
    if permission.responding:
      return acpError[void]("permission-pending", "A response to this permission request is already being sent.")
    permission.responding = true
    try:
      let sent = await self.sendMessage(permissionResult(permission.requestId, response.choiceId),
        allowed = proc(): bool =
          not state.cancelRequested and not permission.cancelled and
            self.permissions.getOrDefault(permission.key) == permission)
      if sent.isErr:
        if sent.error.code == "stale-permission":
          return acpError[void]("cancelled", sent.error.message)
        self.disconnect(sent.error.message)
        return sent
      self.removePermission(permission)
      return Result[void, AgentChatError].ok()
    finally:
      permission.responding = false

  proc setAcpModel(provider: AgentChatProvider, session: AgentChatSessionRef,
      modelId: string): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    var known = false
    for option in state.usage.models:
      if option.id == modelId:
        known = true
        break
    if not known:
      return acpError[void]("invalid-model", "Choose one of the offered Copilot models.")
    let acquired = await self.acquire(failDuringPrompt = true)
    if acquired.isErr:
      return acquired
    defer: self.busy = false
    if not self.initialized or not self.aliveImpl(self):
      self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
      return acpError[void]("disconnected", "Copilot ACP process exited.")
    let response =
      if state.modelConfigId.len > 0:
        await self.request("session/set_config_option", %*{"sessionId": session.sessionId,
          "configId": state.modelConfigId, "value": modelId})
      else:
        await self.request("session/set_model", %*{"sessionId": session.sessionId,
          "modelId": modelId})
    if response.isErr:
      return Result[void, AgentChatError].err(response.error)
    if self.snapshots.getOrDefault(session.sessionId) != state:
      return acpError[void]("disconnected", "Copilot ACP disconnected while changing the model.")
    let oldUsage = state.usage
    state.applyModels(response.value)
    if state.usage.modelId != modelId:
      state.usage.modelId = modelId
      for option in state.usage.models:
        if option.id == modelId:
          state.usage.model = if option.name.len > 0: option.name else: option.id
    if state.usage != oldUsage:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
        revision: state.revision, kind: ChatUsageUpdated, usage: state.usage))
    Result[void, AgentChatError].ok()

  proc attachAcp(provider: AgentChatProvider, session: AgentChatSessionRef) =
    let self = AcpProvider(provider)
    inc self.attachments
    self.sessionAttachments.mgetOrPut(session.sessionId, 0).inc

  proc detachAcp(provider: AgentChatProvider, session: AgentChatSessionRef) =
    let self = AcpProvider(provider)
    self.attachments = max(0, self.attachments - 1)
    let count = self.sessionAttachments.getOrDefault(session.sessionId)
    if count > 0:
      if count == 1:
        self.sessionAttachments.del(session.sessionId)
        self.attachmentEpochs.mgetOrPut(session.sessionId, 0).inc
      else:
        self.sessionAttachments[session.sessionId] = count - 1
    if self.attachments == 0:
      self.needsRestore = false

  proc shutdownAcp(provider: AgentChatProvider) =
    provider.available = false
    AcpProvider(provider).disconnect()

  proc newAcpProvider(config: AcpProviderConfig): AcpProvider =
    AcpProvider(instanceId: config.instanceId, source: config.source,
      available: true, capabilities: {ListSessions, CreateSession, LoadSession, SendPrompt, CancelTurn, RespondToInteraction, SetModel},
      command: config.command, args: config.args, requiresStart: true, autoStart: config.autoStart,
      isStartedImpl: proc(provider: AgentChatProvider): bool = AcpProvider(provider).initialized,
      timeoutSeconds: 30,
      startImpl: startProcess, aliveImpl: processAlive, closeImpl: closeProcess,
      listSessionsImpl: proc(provider: AgentChatProvider, cursor: string,
          limit: int): AgentChatFuture[AgentChatSessionPage] =
        listAcpSessions(provider, cursor, limit),
      createSessionImpl: proc(provider: AgentChatProvider,
          location: string): AgentChatFuture[AgentChatSession] =
        createAcpSession(provider, location),
      loadSessionImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
        loadAcpSession(provider, session),
      sendPromptImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          prompt: string): AgentChatFuture[void] =
        sendAcpPrompt(provider, session, prompt),
      cancelTurnImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef): AgentChatFuture[void] =
        cancelAcpTurn(provider, session),
      respondToInteractionImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
        respondAcpPermission(provider, session, messageId, blockId, response),
      setModelImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          modelId: string): AgentChatFuture[void] =
        setAcpModel(provider, session, modelId),
      attachSessionImpl: attachAcp,
      detachSessionImpl: detachAcp,
      tickImpl: tickAcp,
      shutdownImpl: shutdownAcp)

  proc reconcileAcpProviders(self: AcpProviderManager) =
    let configured = self.store.get("agent-chat.acp.providers", jsonex.JsonNodeEx, nil)
    var providerConfigs: seq[AcpProviderConfig]
    if configured == nil:
      providerConfigs.add AcpProviderConfig(instanceId: "copilot-acp",
        source: "Copilot ACP", command: getEnv("NEV_COPILOT_CLI_PATH", "copilot"),
        args: @["--acp", "--stdio"])
    else:
      let parsed = parseAcpProviderConfigs(configured)
      if parsed.isErr:
        log lvlError, "Invalid ACP provider configuration: ", parsed.error.message
        return
      providerConfigs = parsed.value
    var configs = initTable[string, AcpProviderConfig]()
    for providerConfig in providerConfigs:
      configs[providerConfig.instanceId] = providerConfig

    var index = 0
    while index < self.providers.len:
      let provider = self.providers[index]
      let config = configs.getOrDefault(provider.instanceId)
      if not configs.hasKey(provider.instanceId) or provider.source != config.source or
          provider.command != config.command or provider.args != config.args:
        if self.unregisterImpl(provider.instanceId):
          self.providers.delete(index)
        else:
          log lvlError, "Failed to unregister ACP provider: ", provider.instanceId
          configs.del(provider.instanceId)
          inc index
      else:
        let changed = config.autoStart != provider.autoStart
        provider.autoStart = config.autoStart
        configs.del(provider.instanceId)
        if changed:
          provider.providerChanged()
        inc index

    for providerConfig in providerConfigs:
      if not configs.hasKey(providerConfig.instanceId):
        continue
      let provider = newAcpProvider(providerConfig)
      if not self.registerImpl(provider):
        log lvlError, "Failed to register ACP provider: ", provider.source
      else:
        self.providers.add provider

  proc newAcpProviderManager(store: ConfigStore,
      registerImpl: proc(provider: AcpProvider): bool {.gcsafe, raises: [].},
      unregisterImpl: proc(instanceId: string): bool {.gcsafe, raises: [].}): AcpProviderManager =
    let self = AcpProviderManager(store: store, registerImpl: registerImpl,
      unregisterImpl: unregisterImpl)
    self.configListener = store.onConfigChanged.subscribe proc(key: string) =
      if self.ready and (key.len == 0 or key == "agent-chat" or
          key == "agent-chat.acp" or key == "agent-chat.acp.providers" or
          key.startsWith("agent-chat.acp.providers.")):
        self.reconcileAcpProviders()
    self

  proc start(self: AcpProviderManager) =
    if not self.ready:
      self.ready = true
      self.reconcileAcpProviders()

  proc shutdown(self: AcpProviderManager) =
    self.ready = false
    self.store.onConfigChanged.unsubscribe(self.configListener)
    for provider in self.providers:
      provider.available = false
    for provider in self.providers:
      if not self.unregisterImpl(provider.instanceId):
        log lvlError, "Failed to unregister ACP provider: ", provider.instanceId
    self.providers.setLen(0)

  proc init_module_agent_chat_acp*() {.cdecl, exportc, dynlib.} =
    let manager = newAcpProviderManager(getServiceChecked(ConfigService).runtime,
      proc(provider: AcpProvider): bool = provider.registerProvider(),
      proc(instanceId: string): bool = instanceId.unregisterProvider())
    let listener = newId()
    getServiceChecked(EventService).listen(listener, "app/initialized",
      proc(event, data: string) =
        manager.start())
    {.cast(gcsafe).}:
      gAcpManager = manager
      gAcpStartupListener = listener

  proc shutdown_module_agent_chat_acp*() {.cdecl, exportc, dynlib.} =
    {.cast(gcsafe).}:
      getServiceChecked(EventService).stopListen(gAcpStartupListener)
      if gAcpManager != nil:
        gAcpManager.shutdown()
        gAcpManager = nil
