#use agent_chat chat_history event_service toast
import std/[algorithm, base64, hashes, json, math, monotimes, options, os, strutils, tables, times]
import results
import agent_chat, chat_history, config_provider, service, event_service, toast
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
    permissionToastImpl: proc(self: AcpProvider, message: string) {.gcsafe, raises: [].}
    initialized: bool
    supportsList: bool
    supportsLoad: bool
    supportsSteering: bool
    writeBusy: bool
    nextId: int
    nextPermissionId: uint64
    timeoutSeconds: float
    pendingLine: Future[string]
    readerRunning: bool
    initializing: Future[Result[void, AgentChatError]]
    pending: Table[int, Future[Result[JsonNode, AgentChatError]]]
    sentRequests: Table[int, bool]
    requestSessions: Table[int, string]
    requestForms: Table[int, seq[AcpPermission]]
    requestTimings: Table[int, AcpRequestTiming]
    replays: Table[string, AcpReplay]
    replayRequests: Table[int, AcpReplay]
    abandonedReplays: Table[int, AcpReplay]
    loads: Table[string, Future[Result[AgentChatSnapshot, AgentChatError]]]
    generation: uint64
    attachments: int
    sessionAttachments: Table[string, int]
    attachmentEpochs: Table[string, uint64]
    needsRestore: bool
    snapshots: Table[string, AcpReplay]
    creatingSessions: int
    earlyCommands: Table[string, seq[ChatCommand]]
    earlySettings: Table[string, seq[JsonNode]]
    permissions: Table[string, AcpPermission]
    children: Table[string, AcpReplay] ## Read-only subagent transcripts by synthetic session ID.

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
    sessionState: AcpReplay
    originRequestId: int
    waitRequestId: int
    message: ChatMessage
    responding: bool
    cancelled: bool
    automatic: bool
    summary: string
    mirrors: seq[AcpReplay] ## Other sessions showing the same pending request.
    localChoices: Table[string, tuple[optionId: string, key: JsonNode]]

  AcpRequestTiming = ref object
    pauseStarted: MonoTime
    paused: times.Duration
    pauseCount: int

  AcpSteeringEcho = ref object
    prompt: string
    text: string
    keys: seq[string]
    index: int
    updates: seq[JsonNode]
    matched: bool
    confirmed: bool

  AcpReplay = ref object
    title: string
    sessionId: string
    location: string
    revision: uint64
    activity: ChatActivity
    usage: ChatUsage
    commands: seq[ChatCommand]
    modelConfigId: string
    configUpdated, modeUpdated: bool
    modeGeneration: uint64
    status: string
    sending: bool
    turnStarted: bool
    cancelling: bool
    modelChanging: bool
    steering: bool
    steeringEcho: AcpSteeringEcho
    replaySent: bool
    replayAbandoned: bool
    cancelRequested: bool
    cancelEpoch: uint64
    permissions: seq[AcpPermission]
    allowedPermissions: seq[JsonNode]
    echoPrompt: string
    echoText: string
    echoKeys: seq[string]
    echoIndex: int
    echoActive: bool
    echoUpdates: seq[JsonNode]
    messages: seq[ChatMessage]
    toolIndices: Table[string, int]
    toolStates: Table[string, JsonNode]
    lastChunkKind: string
    lastChunkId: string
    textOpen: bool ## The last block of the last message accepts more streamed text.
    planIndex: int
    parentId: string ## Set for subagent transcripts.
    agentId: string
    canCancel: bool ## A subagent session the agent lets the client cancel.
    subagents: seq[ChatSubagent] ## Children of this session in spawn order.
    unboundSpawns: seq[string] ## Spawn tool calls not yet matched to an agent ID.
    spawnChildren: Table[string, string] ## Spawn tool call ID -> child session ID.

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

proc fileUri(path: string): string =
  let normalized = path.replace('\\', '/')
  result = if normalized.startsWith("/"): "file://" else: "file:///"
  for c in normalized:
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '.', '_', '~', '/', ':'}:
      result.add c
    else:
      result.add '%'
      result.add toHex(ord(c), 2)

proc promptText(prompt: ChatPrompt): string =
  for item in prompt.blocks:
    if item.kind == PromptText:
      result.add item.text

proc promptBlocksJson(prompt: ChatPrompt): JsonNode =
  ## Images are base64 encoded here, at send time only.
  result = newJArray()
  for item in prompt.blocks:
    case item.kind
    of PromptText:
      if item.text.strip().len > 0:
        result.add %*{"type": "text", "text": item.text}
    of PromptImage:
      result.add %*{"type": "image", "data": encode(item.data), "mimeType": item.mimeType}
    of PromptFile:
      var link = %*{"type": "resource_link", "uri": fileUri(item.path), "name": item.name}
      if item.mimeType.len > 0:
        link["mimeType"] = %item.mimeType
      result.add link

proc echoKey(content: JsonNode): string =
  ## Identity of a non-text prompt block, used to recognize the agent echoing it back.
  case content.stringField("type")
  of "image":
    let data = content{"data"}
    let text = if data != nil and data.kind == JString: data.getStr() else: ""
    "image:" & content.stringField("mimeType") & ":" & $text.len & ":" & $hash(text)
  of "resource_link":
    "link:" & content.stringField("uri")
  else:
    ""

proc echoKeys(blocks: JsonNode): seq[string] =
  for item in blocks:
    let key = echoKey(item)
    if key.len > 0:
      result.add key

proc echoAdvance(prompt: string, text: var string, keys: seq[string], index: var int,
    content: JsonNode): bool =
  ## Consumes one echoed user chunk if it continues the expected prompt: text first,
  ## then the attachments in order.
  if content == nil or content.kind != JObject:
    return false
  case content.stringField("type")
  of "text":
    if index > 0 or content{"text"} == nil or content["text"].kind != JString:
      return false
    let joined = text & content["text"].getStr()
    if prompt.startsWith(joined):
      text = joined
      return true
  of "image", "resource_link":
    if text == prompt and index < keys.len and echoKey(content) == keys[index]:
      inc index
      return true
  else:
    discard
  false

proc localPromptBlocks(id: string, prompt: ChatPrompt, blocks: JsonNode): seq[ChatBlock] =
  ## Local echo of a sent prompt. Never fails: unusable images become text placeholders.
  var wire = 0
  for item in prompt.blocks:
    let blockId = id & "-content" & (if result.len == 0: "" else: "-" & $result.len)
    case item.kind
    of PromptText:
      if item.text.strip().len > 0:
        result.add ChatBlock(id: blockId, kind: Text, text: item.text)
    of PromptImage:
      let image = newChatImage(item.mimeType, blocks[wire]["data"].getStr())
      if image.state == ImageFailed:
        result.add ChatBlock(id: blockId, kind: Text, text: "[image: " & item.name & "]")
      else:
        result.add ChatBlock(id: blockId, kind: Image, owned: image, text: item.name)
    of PromptFile:
      result.add ChatBlock(id: blockId, kind: Text, text: "[file: " & item.name & "]")
    if item.kind != PromptText or item.text.strip().len > 0:
      inc wire
  if result.len == 0:
    result.add ChatBlock(id: id & "-content", kind: Text)

proc parseAcpForm(schema: JsonNode): Result[seq[ChatFormField], AgentChatError] =
  template invalid(): untyped =
    return acpError[seq[ChatFormField]]("invalid-form",
      "The ACP form schema is invalid or uses unsupported constraints.")
  template present(node: JsonNode, key: string): bool =
    node.hasKey(key) and node[key].kind != JNull
  if schema == nil or schema.kind != JObject or
      (schema.hasKey("type") and schema.stringField("type") != "object"):
    invalid()
  let properties = if schema.hasKey("properties"): schema["properties"] else: newJObject()
  if properties.kind != JObject or properties.len > 64:
    invalid()
  for key, value in schema:
    if key notin ["type", "properties", "required", "title", "description", "_meta"]:
      invalid()
    if key in ["title", "description"] and value.kind != JNull and
        (value.kind != JString or value.getStr().len > 4096):
      invalid()
  var required = initTable[string, bool]()
  let requiredNode = schema{"required"}
  if requiredNode != nil and requiredNode.kind != JNull:
    if requiredNode.kind != JArray or requiredNode.len > properties.len:
      invalid()
    for item in requiredNode:
      if item.kind != JString or not properties.hasKey(item.getStr()) or
          required.hasKey(item.getStr()):
        invalid()
      required[item.getStr()] = true
  var fields: seq[ChatFormField]
  for id, spec in properties:
    if id.len == 0 or id.len > 256 or spec.kind != JObject:
      invalid()
    var field = ChatFormField(id: id, label: spec.stringField("title"),
      description: spec.stringField("description"), required: required.hasKey(id))
    for key, value in spec:
      if key in ["title", "description", "format"] and value.kind != JNull and
          (value.kind != JString or value.getStr().len > 4096):
        invalid()
      if key notin ["type", "title", "description", "format", "default",
          "minLength", "maxLength", "minimum", "maximum", "enum", "oneOf",
          "items", "minItems", "maxItems", "pattern", "_meta"]:
        invalid()
      if key == "pattern" and value.kind != JNull:
        invalid()
    let fieldType = spec.stringField("type")
    let choicesKey = if spec.present("enum"): "enum" else: "oneOf"
    case fieldType
    of "string":
      if spec.present("enum") or spec.present("oneOf"):
        if spec.present("enum") and spec.present("oneOf"):
          invalid()
        field.kind = FormSelect
      else:
        field.kind = FormText
    of "integer": field.kind = FormInteger
    of "number": field.kind = FormNumber
    of "boolean": field.kind = FormBoolean
    of "array": field.kind = FormMultiSelect
    else: invalid()
    for key, value in spec:
      if value.kind == JNull and key in ["title", "description", "format", "default",
          "minLength", "maxLength", "minimum", "maximum", "enum", "oneOf",
          "minItems", "maxItems", "pattern"]:
        continue
      if key in ["minLength", "maxLength", "minItems", "maxItems"]:
        if value.kind != JsonNodeKind.JInt or value.getBiggestInt() < 0 or value.getBiggestInt() > 16384:
          invalid()
        let bound = some(value.getInt())
        case key
        of "minLength":
          if field.kind notin {FormText, FormSelect}: invalid()
          field.minLength = bound
        of "maxLength":
          if field.kind notin {FormText, FormSelect}: invalid()
          field.maxLength = bound
        of "minItems":
          if field.kind != FormMultiSelect: invalid()
          field.minItems = bound
        of "maxItems":
          if field.kind != FormMultiSelect: invalid()
          field.maxItems = bound
        else: discard
      elif key in ["minimum", "maximum"]:
        if field.kind notin {FormInteger, FormNumber} or value.kind notin {JsonNodeKind.JInt, JsonNodeKind.JFloat}:
          invalid()
        if field.kind == FormInteger and value.kind != JsonNodeKind.JInt:
          invalid()
        if value.kind == JsonNodeKind.JInt and (value.getBiggestInt() < -9007199254740992'i64 or
            value.getBiggestInt() > 9007199254740992'i64):
          invalid()
        let number = if value.kind == JsonNodeKind.JInt: value.getBiggestInt().float64 else: value.getFloat()
        if classify(number) in {fcNan, fcInf, fcNegInf}:
          invalid()
        if key == "minimum": field.minimum = some(number)
        else: field.maximum = some(number)
      elif key == "format" and field.kind notin {FormText, FormSelect}:
        invalid()
      elif key in ["enum", "oneOf"] and field.kind != FormSelect:
        invalid()
      elif key == "items" and field.kind != FormMultiSelect:
        invalid()
    if (field.minLength.isSome and field.maxLength.isSome and field.minLength.get > field.maxLength.get) or
        (field.minItems.isSome and field.maxItems.isSome and field.minItems.get > field.maxItems.get) or
        (field.minimum.isSome and field.maximum.isSome and field.minimum.get > field.maximum.get):
      invalid()
    if field.kind in {FormSelect, FormMultiSelect}:
      var source = spec
      var variant = choicesKey
      if field.kind == FormMultiSelect:
        source = spec{"items"}
        if source == nil or source.kind != JObject:
          invalid()
        for key, _ in source:
          if key notin ["type", "enum", "anyOf", "_meta"]:
            invalid()
        if source.hasKey("enum") == source.hasKey("anyOf"):
          invalid()
        variant = if source.hasKey("enum"): "enum" else: "anyOf"
        if (variant == "enum" and source.stringField("type") != "string") or
            (variant == "anyOf" and source.hasKey("type")):
          invalid()
      let choices = source{variant}
      if choices == nil or choices.kind != JArray or choices.len > 128:
        invalid()
      var seen = initTable[string, bool]()
      for choice in choices:
        var option: ChatInteractionChoice
        if variant == "enum":
          if choice.kind != JString: invalid()
          option.id = choice.getStr()
          option.label = option.id
        else:
          if choice.kind != JObject or choice{"const"} == nil or choice["const"].kind != JString or
              choice{"title"} == nil or choice["title"].kind != JString:
            invalid()
          for key, value in choice:
            if key notin ["const", "title", "description", "_meta"] or
                (key == "description" and value.kind notin {JsonNodeKind.JString, JsonNodeKind.JNull}):
              invalid()
          option.id = choice["const"].getStr()
          option.label = choice["title"].getStr()
          option.description = choice.stringField("description")
        if option.id.len > 4096 or option.label.len > 4096 or
            option.description.len > 4096 or seen.hasKey(option.id):
          invalid()
        seen[option.id] = true
        field.choices.add option
    if spec.present("default"):
      field.defaultValue = spec["default"]
      var values = newJObject()
      values[id] = field.defaultValue
      if validateChatForm(@[field], values).len > 0:
        invalid()
    fields.add field
  Result[seq[ChatFormField], AgentChatError].ok(fields)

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

const
  MaxEmbeddedResourceChars = 16_000
  MaxContentFieldChars = 512

type
  AcpContentPiece = object
    text: string
    image: ChatImage ## Set for a valid inline image that can be rendered.
    separate: bool ## Non-text content gets its own block instead of merging into streamed text.

proc clipped(value: string, limit = MaxContentFieldChars): string =
  if value.len <= limit: value else: value[0 ..< limit] & "..."

proc describeSize(node: JsonNode): string =
  if node != nil and node.kind == JInt and node.getInt() >= 0:
    let size = node.getInt()
    if size >= 1024 * 1024: $(size div (1024 * 1024)) & " MB"
    elif size >= 1024: $(size div 1024) & " KB"
    else: $size & " B"
  else:
    ""

proc joinFacts(facts: varargs[string]): string =
  var parts: seq[string]
  for fact in facts:
    if fact.len > 0:
      parts.add fact
  parts.join(", ")

proc describeContent(content: JsonNode): AcpContentPiece =
  ## Content from the agent is untrusted: it is only ever shown as bounded plaintext.
  if content == nil or content.kind != JObject:
    return AcpContentPiece(text: "[Invalid content]", separate: true)
  let kind = content.stringField("type")
  case kind
  of "text":
    AcpContentPiece(text: content.stringField("text"))
  of "image":
    let data = content{"data"}
    let facts = joinFacts(content.stringField("mimeType").clipped(),
      if data != nil and data.kind == JString: $data.getStr().len & " base64 chars" else: "",
      content.stringField("uri").clipped())
    AcpContentPiece(text: "[Image not displayed" & (if facts.len > 0: ": " & facts else: "") & "]",
      separate: true)
  of "audio":
    let mime = content.stringField("mimeType").clipped()
    AcpContentPiece(text: "[Audio not displayed" & (if mime.len > 0: ": " & mime else: "") & "]",
      separate: true)
  of "resource_link":
    let title = block:
      let title = content.stringField("title")
      if title.len > 0: title else: content.stringField("name")
    var lines = @["[Resource] " & title.clipped()]
    let uri = content.stringField("uri")
    if uri.len > 0:
      lines.add uri.clipped()
    let facts = joinFacts(content.stringField("mimeType").clipped(), describeSize(content{"size"}))
    if facts.len > 0:
      lines.add facts
    let description = content.stringField("description")
    if description.len > 0:
      lines.add description.clipped(MaxEmbeddedResourceChars)
    AcpContentPiece(text: lines.join("\n"), separate: true)
  of "resource":
    let resource = content{"resource"}
    if resource == nil or resource.kind != JObject:
      return AcpContentPiece(text: "[Invalid embedded resource]", separate: true)
    let uri = resource.stringField("uri").clipped()
    let mime = resource.stringField("mimeType").clipped()
    let text = resource{"text"}
    if text != nil and text.kind == JString:
      var body = text.getStr()
      var note = ""
      if body.len > MaxEmbeddedResourceChars:
        body = body[0 ..< MaxEmbeddedResourceChars]
        note = "\n[Truncated]"
      AcpContentPiece(text: "[Embedded resource] " & joinFacts(uri, mime) & "\n" & body & note,
        separate: true)
    else:
      let blob = resource{"blob"}
      let size = if blob != nil and blob.kind == JString: $blob.getStr().len & " base64 chars" else: ""
      AcpContentPiece(text: "[Embedded binary resource not displayed] " & joinFacts(uri, mime, size),
        separate: true)
  else:
    AcpContentPiece(text: "[Unsupported content: " & kind.clipped() & "]", separate: true)

proc contentText(content: JsonNode): string =
  describeContent(content).text

const
  MaxStepFiles = 50
  MaxDiffLines = 20_000
  MaxDiffCells = 4_000_000
  MaxPatchChars = 2_000_000

proc stepKindFor(kind: string): ChatStepKind =
  case kind
  of "read": StepRead
  of "edit": StepEdit
  of "delete": StepDelete
  of "move": StepMove
  of "search": StepSearch
  of "execute": StepExecute
  of "fetch": StepFetch
  of "think": StepThink
  of "switch_mode": StepSwitchMode
  of "other": StepOther
  else: StepKindNone

proc textLines(text: string): seq[string] =
  if text.len == 0:
    return
  result = text.splitLines()
  if result.len > 0 and result[^1].len == 0:
    result.setLen(result.high)

proc changedLineCounts(oldText, newText: string): tuple[added, removed: int] =
  ## Exact line counts via the longest common subsequence; (-1, -1) when too large to compute.
  if oldText.len > MaxPatchChars or newText.len > MaxPatchChars:
    return (-1, -1)
  let a = oldText.textLines()
  let b = newText.textLines()
  if a.len > MaxDiffLines or b.len > MaxDiffLines:
    return (-1, -1)
  var start = 0
  while start < a.len and start < b.len and a[start] == b[start]:
    inc start
  var finishA = a.len
  var finishB = b.len
  while finishA > start and finishB > start and a[finishA - 1] == b[finishB - 1]:
    dec finishA
    dec finishB
  let n = finishA - start
  let m = finishB - start
  if n == 0 or m == 0:
    return (m, n)
  if n * m > MaxDiffCells:
    return (-1, -1)
  var previous = newSeq[int32](m + 1)
  var current = newSeq[int32](m + 1)
  for i in 1 .. n:
    for j in 1 .. m:
      current[j] = if a[start + i - 1] == b[start + j - 1]: previous[j - 1] + 1
        else: max(previous[j], current[j - 1])
    swap(previous, current)
  let common = previous[m].int
  (m - common, n - common)

proc patchFiles(text: string): seq[ChatFileRef] =
  ## Reads `*** Add/Update/Delete File:` patch sections, counting changed lines per file.
  if text.len == 0 or text.len > MaxPatchChars or "*** " notin text:
    return
  var lines = 0
  for line in text.splitLines():
    inc lines
    if lines > MaxDiffLines * 4 or result.len >= MaxStepFiles:
      break
    template startFile(prefix: string, kind: ChatFileChange, unknownCounts = false) =
      result.add ChatFileRef(path: line[prefix.len .. ^1].strip(), change: kind,
        added: if unknownCounts: -1 else: 0, removed: if unknownCounts: -1 else: 0)
    if line.startsWith("*** Add File: "):
      startFile("*** Add File: ", FileAdded)
    elif line.startsWith("*** Update File: "):
      startFile("*** Update File: ", FileModified)
    elif line.startsWith("*** Delete File: "):
      startFile("*** Delete File: ", FileDeleted, true)
    elif line.startsWith("*** Move to: ") and result.len > 0:
      result[^1].oldPath = result[^1].path
      result[^1].path = line["*** Move to: ".len .. ^1].strip()
      result[^1].change = FileRenamed
    elif result.len > 0 and result[^1].added >= 0:
      if line.startsWith("+"):
        inc result[^1].added
      elif line.startsWith("-"):
        inc result[^1].removed
  var valid: seq[ChatFileRef]
  for file in result:
    if file.path.len > 0:
      valid.add file
  result = valid

proc rawInputTexts(input: JsonNode): seq[string] =
  if input == nil:
    return
  case input.kind
  of JString:
    result.add input.getStr()
  of JObject:
    for _, value in input:
      if value.kind == JString:
        result.add value.getStr()
  else:
    discard

proc baseName(path: string): string =
  let index = max(path.rfind('/'), path.rfind('\\'))
  if index >= 0 and index < path.high: path[index + 1 .. ^1] else: path

proc stepFiles(state: JsonNode): seq[ChatFileRef] =
  ## Files from diff content, else patch text in the raw input, plus tool locations.
  let content = state{"content"}
  if content != nil and content.kind == JArray:
    for item in content:
      if result.len >= MaxStepFiles:
        break
      if item.kind != JObject or item.stringField("type") != "diff":
        continue
      let path = item.stringField("path")
      let newText = item{"newText"}
      if path.len == 0 or newText == nil or newText.kind != JString:
        continue
      let oldText = item{"oldText"}
      let isNew = oldText == nil or oldText.kind == JNull
      var file = ChatFileRef(path: path, change: if isNew: FileAdded else: FileModified)
      if isNew:
        file.added = newText.getStr().textLines().len
      elif oldText.kind == JString:
        (file.added, file.removed) = changedLineCounts(oldText.getStr(), newText.getStr())
      else:
        (file.added, file.removed) = (-1, -1)
      result.add file
  if result.len == 0:
    for text in rawInputTexts(state{"rawInput"}):
      result = patchFiles(text)
      if result.len > 0:
        break
  let locations = state{"locations"}
  if locations != nil and locations.kind == JArray:
    for location in locations:
      if location.kind != JObject:
        continue
      let path = location.stringField("path")
      if path.len == 0:
        continue
      let lineNode = location{"line"}
      let line = if lineNode != nil and lineNode.kind == JInt and lineNode.getInt() > 0:
        lineNode.getInt() else: 0
      var found = false
      for file in result.mitems:
        if file.path == path:
          if file.line == 0:
            file.line = line
          found = true
          break
      if not found and result.len < MaxStepFiles:
        result.add ChatFileRef(path: path, line: line, added: -1, removed: -1)

proc stepSubtitle(state: JsonNode, files: seq[ChatFileRef]): string =
  proc oneLine(text: string): string =
    result = text.strip().splitWhitespace().join(" ")
    if result.len > 120:
      result = result[0 ..< 120] & "..."
  if files.len == 1:
    return files[0].path.baseName()
  if files.len > 1:
    return $files.len & " files"
  let input = state{"rawInput"}
  if input == nil or input.kind != JObject:
    return ""
  for key in ["command", "cmd", "query", "pattern", "q", "url", "path", "filePath", "file_path"]:
    let value = input{key}
    if value == nil:
      continue
    if value.kind == JString and value.getStr().strip().len > 0:
      return oneLine(value.getStr())
    if value.kind == JArray:
      var parts: seq[string]
      for part in value:
        if part.kind == JString:
          parts.add part.getStr()
      if parts.len > 0:
        return oneLine(parts.join(" "))

proc filesSignature(content: ChatBlock): string =
  result = content.subtitle & "|" & $content.stepKind
  for file in content.files:
    result.add "|" & file.path & ":" & $file.line & ":" & $file.added & ":" & $file.removed &
      ":" & $file.change

proc toolDetails(state: JsonNode): string =
  prof("agentChatAcp.toolDetails")
  var parts: seq[string]
  let input = state{"rawInput"}
  if input != nil and input.kind != JNull:
    parts.add "Input:\n" & (if input.kind == JString: input.getStr() else: input.pretty())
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

proc permissionKey(params, details, options: JsonNode, choiceIndex: int): JsonNode =
  let input = details{"rawInput"}
  if input == nil or input.kind == JNull or
      (input.kind in {JsonNodeKind.JObject, JsonNodeKind.JArray} and input.len == 0) or
      (input.kind == JString and input.getStr().len == 0):
    return nil
  result = newJObject()
  for key, value in params:
    if key notin ["sessionId", "toolCall", "options"]:
      result[key] = value
  let operation = newJObject()
  for key, value in details:
    if key != "toolCallId":
      operation[key] = value
  result["toolCall"] = operation
  let normalized = newJArray()
  for option in options:
    let item = newJObject()
    for key, value in option:
      if key != "optionId":
        item[key] = value
    normalized.add item
  result["options"] = normalized
  result["choiceIndex"] = %choiceIndex

proc firstVisiblePermission(state: AcpReplay): string =
  for permission in state.permissions:
    if not permission.automatic:
      return permission.message.id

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

proc validConfigOptions(data: JsonNode): bool =
  let configs = data{"configOptions"}
  if configs == nil or configs.kind == JNull:
    return true
  if configs.kind != JArray:
    return false
  var ids: seq[string]
  for option in configs:
    if option.kind != JObject or option.stringField("id").len == 0 or
        option{"name"} == nil or option["name"].kind != JString or
        option.stringField("type").len == 0 or option.stringField("id") in ids:
      return false
    ids.add option.stringField("id")
    case option.stringField("type")
    of "boolean":
      if option{"currentValue"} == nil or option["currentValue"].kind != JBool:
        return false
    of "select":
      if option{"currentValue"} == nil or option["currentValue"].kind != JString or
          option{"options"} == nil or option["options"].kind != JArray:
        return false
      var values: seq[string]
      var grouped = false
      var flat = false
      for entry in option["options"]:
        if entry.kind != JObject:
          return false
        if entry.hasKey("group"):
          grouped = true
          if entry.stringField("group").len == 0 or entry{"name"} == nil or
              entry["name"].kind != JString or entry{"options"} == nil or
              entry["options"].kind != JArray:
            return false
          for choice in entry["options"]:
            if choice.kind != JObject or choice.stringField("value").len == 0 or
                choice{"name"} == nil or choice["name"].kind != JString:
              return false
            values.add choice.stringField("value")
        else:
          flat = true
          if entry.stringField("value").len == 0 or entry{"name"} == nil or
              entry["name"].kind != JString:
            return false
          values.add entry.stringField("value")
      if grouped and flat or option.stringField("currentValue") notin values:
        return false
    else:
      discard
  true

proc applyModels(replay: AcpReplay, data: JsonNode, preserveUpdates = false) =
  prof("agentChatAcp.applyModels")
  let configs = data{"configOptions"}
  if configs != nil and configs.kind == JArray and not (preserveUpdates and replay.configUpdated):
    replay.usage.hasConfigOptions = true
    var parsed: seq[ChatConfigOption]
    for option in configs:
      if option.kind != JObject:
        continue
      var config = ChatConfigOption(id: option.stringField("id"),
        name: option.stringField("name"), description: option.stringField("description"),
        category: option.stringField("category"), kind: option.stringField("type"),
        currentValue: option.stringField("currentValue"))
      if config.kind == "boolean" and option{"currentValue"} != nil and
          option["currentValue"].kind == JBool:
        config.currentValue = $option["currentValue"].getBool()
        config.choices = @[ChatConfigChoice(value: "false", name: "Off"),
          ChatConfigChoice(value: "true", name: "On")]
      let choices = option{"options"}
      if choices != nil and choices.kind == JArray:
        for choice in choices:
          if choice{"options"} != nil and choice["options"].kind == JArray:
            for item in choice["options"]:
              config.choices.add ChatConfigChoice(value: item.stringField("value"),
                name: item.stringField("name"), description: item.stringField("description"),
                group: choice.stringField("name"))
          else:
            config.choices.add ChatConfigChoice(value: choice.stringField("value"),
              name: choice.stringField("name"), description: choice.stringField("description"))
      var uniqueChoices: seq[ChatConfigChoice]
      var seenValues = initTable[string, bool]()
      for choice in config.choices:
        if not seenValues.hasKey(choice.value):
          seenValues[choice.value] = true
          uniqueChoices.add choice
      config.choices = uniqueChoices
      parsed.add config
    replay.usage.configOptions = parsed
  let modes = data{"modes"}
  if modes != nil and modes.kind == JObject:
    if not (preserveUpdates and replay.modeUpdated):
      replay.usage.currentMode = modes.stringField("currentModeId")
    replay.usage.modes = @[]
    let available = modes{"availableModes"}
    if available != nil and available.kind == JArray:
      for item in available:
        replay.usage.modes.add ChatConfigChoice(value: item.stringField("id"),
          name: item.stringField("name"), description: item.stringField("description"))
  var options: seq[ChatModelOption]
  var configModel = false
  for config in replay.usage.configOptions:
    if (config.category == "model" or config.id == "model") and config.kind == "select":
      configModel = true
      replay.usage.modelId = config.currentValue
      replay.modelConfigId = config.id
      replay.usage.model = config.currentValue
      for choice in config.choices:
        options.add ChatModelOption(id: choice.value, name: choice.name)
        if choice.value == config.currentValue and choice.name.len > 0:
          replay.usage.model = choice.name
      break
  let models = data{"models"}
  if not configModel and models != nil and models.kind == JObject:
    replay.usage.model = currentModelName(data)
    replay.usage.modelId = models.stringField("currentModelId")
    replay.modelConfigId = ""
    let available = models{"availableModels"}
    if available != nil and available.kind == JArray:
      for item in available:
        if item.stringField("modelId").len > 0:
          options.add ChatModelOption(id: item.stringField("modelId"),
            name: item.stringField("name"))
  elif not configModel and replay.modelConfigId.len > 0 and
      configs != nil and configs.kind == JArray:
    replay.modelConfigId = ""
    replay.usage.model = ""
    replay.usage.modelId = ""
    replay.usage.models = @[]
  if configModel or (models != nil and models.kind == JObject):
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

proc parseCommands(update: JsonNode): Result[seq[ChatCommand], AgentChatError] =
  let items = update{"availableCommands"}
  if items == nil or items.kind != JArray:
    return acpError[seq[ChatCommand]]("invalid-response", "ACP returned invalid available commands.")
  var commands: seq[ChatCommand]
  for item in items:
    if item.kind != JObject or item{"name"} == nil or item["name"].kind != JString or
        item{"description"} == nil or item["description"].kind != JString:
      return acpError[seq[ChatCommand]]("invalid-response", "ACP returned an invalid available command.")
    let input = item{"input"}
    var hint = ""
    if input != nil and input.kind != JNull:
      if input.kind != JObject or input{"hint"} == nil or input["hint"].kind != JString:
        return acpError[seq[ChatCommand]]("invalid-response", "ACP returned an invalid command input.")
      hint = input["hint"].getStr()
    commands.add ChatCommand(name: item["name"].getStr(),
      description: item["description"].getStr(), inputHint: hint)
  Result[seq[ChatCommand], AgentChatError].ok(commands)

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
          stepKind: if thought: StepThink else: StepKindNone,
          isThinking: thought,
          initiallyCollapsed: thought)])
      replay.textOpen = true
    var piece = describeContent(content)
    if content.stringField("type") == "image" and kind != "agent_thought_chunk":
      let data = content{"data"}
      if data != nil and data.kind == JString:
        let image = newChatImage(content.stringField("mimeType"), data.getStr())
        if image.state == ImageFailed:
          piece.text = "[Image not displayed: " & image.error & "]"
        else:
          piece.image = image
          piece.text = joinFacts(image.mimeType, $image.width & "x" & $image.height,
            content.stringField("uri").clipped())
    if kind == "agent_thought_chunk":
      replay.messages[^1].blocks[0].text.add piece.text
    elif not piece.separate:
      if not replay.textOpen:
        let blockId = replay.messages[^1].id & "-content-" & $replay.messages[^1].blocks.len
        replay.messages[^1].blocks.add ChatBlock(id: blockId, kind: Text)
        replay.textOpen = true
      replay.messages[^1].blocks[^1].text.add piece.text
    else:
      var item = ChatBlock(kind: if piece.image != nil: Image else: Text, text: piece.text,
        owned: piece.image)
      if replay.textOpen and replay.messages[^1].blocks[^1].text.len == 0:
        item.id = replay.messages[^1].blocks[^1].id
        replay.messages[^1].blocks[^1] = item
      else:
        item.id = replay.messages[^1].id & "-content-" & $replay.messages[^1].blocks.len
        replay.messages[^1].blocks.add item
      replay.textOpen = false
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
    let files = stepFiles(state)
    var stepKind = stepKindFor(state.stringField("kind"))
    if stepKind in {StepKindNone, StepOther}:
      for file in files:
        if file.change != FileChangeUnknown:
          stepKind = StepEdit
          break
    if stepKind == StepKindNone:
      stepKind = StepOther
    replay.messages[index].blocks[0].files = files
    replay.messages[index].blocks[0].stepKind = stepKind
    replay.messages[index].blocks[0].subtitle = stepSubtitle(state, files)
    let spawnInput = state{"rawInput"}
    if spawnInput != nil and spawnInput.kind == JObject and
        spawnInput.stringField("agent_type").len > 0:
      replay.messages[index].blocks[0].initiallyCollapsed = false
    if kind == "tool_call":
      replay.lastChunkKind = ""
  of "session_message", "session_message_chunk":
    ## Messages exchanged between sessions are not user messages; the provider names the sender.
    let raw = update{"content"}
    var items: seq[JsonNode]
    if raw != nil and raw.kind == JArray:
      for item in raw:
        items.add item
    elif raw != nil and raw.kind == JObject:
      items.add raw
    else:
      return acpError[void]("invalid-response", "ACP returned an invalid session message.")
    let messageId = update.stringField("messageId")
    if replay.messages.len == 0 or replay.lastChunkKind != "session_message" or
        messageId.len == 0 or replay.lastChunkId != messageId:
      let id = "acp-replay-" & $replay.messages.len
      let sender = update.stringField("_senderTitle")
      replay.messages.add ChatMessage(id: id, role: System,
        author: if sender.len > 0: "From " & sender else: "From another session",
        blocks: @[ChatBlock(id: id & "-content", kind: Text)])
    for item in items:
      if item.kind != JObject or item.stringField("type").len == 0:
        return acpError[void]("invalid-response", "ACP returned an invalid session message.")
      replay.messages[^1].blocks[0].text.add describeContent(item).text
    replay.lastChunkKind = "session_message"
    replay.lastChunkId = messageId
    replay.textOpen = false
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
          stepKind: StepPlan, initiallyCollapsed: true, isThinking: true)])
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
    if update{"configOptions"} == nil or update["configOptions"].kind != JArray or
        not validConfigOptions(update):
      return acpError[void]("invalid-response", "ACP returned invalid config options.")
    replay.applyModels(update)
    replay.configUpdated = true
  of "available_commands_update":
    let parsed = parseCommands(update)
    if parsed.isErr:
      return Result[void, AgentChatError].err(parsed.error)
    replay.commands = parsed.value
  of "current_mode_update":
    if update{"currentModeId"} == nil or update["currentModeId"].kind != JString:
      return acpError[void]("invalid-response", "ACP returned an invalid current mode.")
    replay.usage.currentMode = update.stringField("currentModeId")
    replay.modeUpdated = true
    inc replay.modeGeneration
  else:
    if kind.len == 0:
      return acpError[void]("invalid-response", "ACP returned a session update without a type.")
    let id = "acp-replay-" & $replay.messages.len
    replay.messages.add ChatMessage(id: id, role: System, author: "Agent",
      blocks: @[ChatBlock(id: id & "-content", kind: Text,
        text: "[Unsupported ACP update: " & kind & "]")])
    replay.lastChunkKind = ""
  Result[void, AgentChatError].ok()

const copilotMetaKey = "github.com/copilot"
const subagentSeparator = "#agent:"

proc copilotAgentId(params: JsonNode): string =
  ## Copilot tags subagent updates on the parent session with `_meta.<key>.agentId`.
  let id = params{"update", "_meta", copilotMetaKey, "agentId"}
  if id != nil and id.kind == JString: id.getStr() else: ""

const openCodeMetaKey = "opencode/child-session"

type SubagentTag = object
  ## Identifies which subagent a parent-session update belongs to.
  id: string
  parentId: string ## Empty or the root session if directly below the root.
  title: string
  role: string
  opencode: bool

proc openCodeTag(params: JsonNode): SubagentTag =
  ## OpenCode tags child updates with `_meta["opencode/child-session"] = {id, parentID, title}`.
  let meta = params{"update", "_meta", openCodeMetaKey}
  if meta == nil or meta.kind != JObject:
    return
  let id = meta{"id"}
  if id == nil or id.kind != JString or id.getStr().len == 0:
    return
  result.id = id.getStr()
  result.opencode = true
  let parentId = meta{"parentID"}
  if parentId != nil and parentId.kind == JString and parentId.getStr() != result.id:
    result.parentId = parentId.getStr()
  let title = meta{"title"}
  if title != nil and title.kind == JString:
    result.title = title.getStr()

proc subagentTag(params: JsonNode): SubagentTag =
  result = SubagentTag(id: copilotAgentId(params))
  if result.id.len == 0:
    result = openCodeTag(params)

proc subagentSessionId(parentId, agentId: string): string =
  parentId & subagentSeparator & agentId

proc rootSessionId(sessionId: string): string =
  let i = sessionId.find(subagentSeparator)
  if i < 0: sessionId else: sessionId[0 ..< i]

proc toolText(state: JsonNode): string =
  ## All plain text a tool call reported so far.
  let content = state{"content"}
  if content != nil and content.kind == JArray:
    for item in content:
      let text = item{"content", "text"}
      if text != nil and text.kind == JString:
        result.add text.getStr()
        result.add "\n"
  let raw = state{"rawOutput", "content"}
  if raw != nil and raw.kind == JString:
    result.add raw.getStr()

proc tokenAfter(text, marker: string): string =
  let start = text.find(marker)
  if start < 0:
    return ""
  var i = start + marker.len
  while i < text.len and text[i] == ' ':
    inc i
  while i < text.len and text[i] notin {' ', ',', '\n', '\r', '\t', ';'}:
    result.add text[i]
    inc i
  result = result.strip(chars = {'.', ')', '('})

proc parseSubagentState(text: string): ChatSubagentState =
  ## Reads the status a `read_agent` result reports ("status: idle", "status: running").
  case tokenAfter(text, "status:").toLowerAscii
  of "running", "in_progress", "pending", "busy": SubagentRunning
  of "idle", "completed", "done", "cancelled", "finished": SubagentIdle
  of "failed", "error": SubagentFailed
  else: SubagentUnknown

proc subagentOf(parent: AcpReplay, childId: string): int =
  for i, item in parent.subagents:
    if item.sessionId == childId:
      return i
  -1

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

  proc disconnect(self: AcpProvider, message = "Copilot ACP disconnected. Reopen the session to reconnect.",
      code = "disconnected") =
    let message = genericAcpMessage(message)
    inc self.generation
    self.initialized = false
    self.supportsList = false
    self.supportsLoad = false
    self.supportsSteering = false
    self.attachmentPolicy = ChatAttachmentPolicy()
    self.pendingLine = nil
    self.readerRunning = false
    self.writeBusy = false
    for pending in self.pending.values:
      if not pending.finished():
        pending.complete(acpError[JsonNode](code, message))
    self.pending.clear()
    self.sentRequests.clear()
    self.requestSessions.clear()
    for session in self.replays.values:
      for interaction in session.permissions:
        if interaction.automatic:
          continue
        inc session.revision
        self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
          revision: session.revision, kind: ChatMessageRemoved, messageId: interaction.message.id))
      session.permissions.setLen(0)
    self.replays.clear()
    self.replayRequests.clear()
    self.abandonedReplays.clear()
    self.loads.clear()
    if self.snapshots.len > 0 and self.attachments > 0:
      self.needsRestore = true
    for session in self.snapshots.values:
      for permission in session.permissions:
        if permission.automatic:
          continue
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
    for child in self.children.values:
      inc child.revision
      self.publishUpdate(AgentChatUpdate(sessionId: child.sessionId,
        revision: child.revision, kind: ChatStatusUpdated,
        presentationStatus: ChatDisconnected, status: message))
    self.children.clear()
    self.earlyCommands.clear()
    self.earlySettings.clear()
    for interaction in self.permissions.values:
      if interaction.originRequestId != 0:
        self.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageRemoved,
          messageId: interaction.message.id))
      elif interaction.sessionState != nil and interaction in interaction.sessionState.permissions:
        inc interaction.sessionState.revision
        self.publishUpdate(AgentChatUpdate(sessionId: interaction.sessionId,
          revision: interaction.sessionState.revision, kind: ChatMessageRemoved,
          messageId: interaction.message.id))
    self.permissions.clear()
    self.requestForms.clear()
    self.requestTimings.clear()
    if self.closeImpl != nil:
      self.closeImpl(self)

  proc applyUpdate(self: AcpProvider, state: AcpReplay, params: JsonNode):
      Result[void, AgentChatError]

  proc publishSubagents(self: AcpProvider, parent: AcpReplay) =
    inc parent.revision
    self.publishUpdate(AgentChatUpdate(sessionId: parent.sessionId, revision: parent.revision,
      kind: ChatSubagentsUpdated, subagents: parent.subagents))

  proc setChildActivity(self: AcpProvider, child: AcpReplay, activity: ChatActivity) =
    if child.activity != activity:
      child.activity = activity
      inc child.revision
      self.publishUpdate(AgentChatUpdate(sessionId: child.sessionId, revision: child.revision,
        kind: ChatActivityUpdated, activity: activity))

  proc setSubagentState(self: AcpProvider, parent: AcpReplay, childId: string,
      state: ChatSubagentState) =
    let index = parent.subagentOf(childId)
    if index < 0 or parent.subagents[index].state == state:
      return
    parent.subagents[index].state = state
    let child = self.children.getOrDefault(childId)
    if child != nil:
      self.setChildActivity(child,
        if state == SubagentRunning: ChatActivityActive else: ChatActivityIdle)
    self.publishSubagents(parent)

  proc shortAgentId(agentId: string): string =
    agentId[0 ..< min(8, agentId.len)]

  proc spawnRaw(parent: AcpReplay, toolId: string): JsonNode =
    let state = parent.toolStates.getOrDefault(toolId)
    if state == nil: nil else: state{"rawInput"}

  proc bindSpawn(self: AcpProvider, parent: AcpReplay, toolId, agentId: string)

  proc insertSubagentPrompt(self: AcpProvider, child: AcpReplay, prompt: string) =
    ## Shows the prompt the parent gave the subagent as the first transcript message.
    if prompt.len == 0 or
        (child.messages.len > 0 and child.messages[0].id == "acp-subagent-prompt"):
      return
    for _, position in child.toolIndices.mpairs:
      inc position
    if child.planIndex >= 0:
      inc child.planIndex
    let before = if child.messages.len > 0: child.messages[0].id else: ""
    let message = ChatMessage(id: "acp-subagent-prompt", role: User, author: "Parent agent",
      blocks: @[ChatBlock(id: "acp-subagent-prompt-content", kind: Text, text: prompt)])
    child.messages.insert(message, 0)
    inc child.revision
    self.publishUpdate(AgentChatUpdate(sessionId: child.sessionId, revision: child.revision,
      kind: ChatMessageInserted, message: message, beforeMessageId: before))

  proc bindToolChild(self: AcpProvider, parent: AcpReplay, toolId: string) =
    ## Subagent-backed tools (e.g. code search) tag their updates with their own tool call ID.
    ## The child lives exactly as long as that tool call.
    let childId = subagentSessionId(parent.sessionId, toolId)
    let index = parent.subagentOf(childId)
    let child = self.children.getOrDefault(childId)
    let state = parent.toolStates.getOrDefault(toolId)
    if index < 0 or child == nil or state == nil or not parent.toolIndices.hasKey(toolId):
      return
    if not parent.spawnChildren.hasKey(toolId):
      parent.spawnChildren[toolId] = childId
      let title = state.stringField("title")
      if title.len > 0:
        child.title = title
        parent.subagents[index].title = title
        inc child.revision
        self.publishUpdate(AgentChatUpdate(sessionId: childId, revision: child.revision,
          kind: ChatSessionTitleUpdated, title: title))
      let messageIndex = parent.toolIndices[toolId]
      parent.subagents[index].spawnMessageId = parent.messages[messageIndex].id
      parent.messages[messageIndex].blocks[0].sessionLink = childId
      inc parent.revision
      self.publishUpdate(AgentChatUpdate(sessionId: parent.sessionId,
        revision: parent.revision, kind: ChatMessageUpdated,
        messageId: parent.messages[messageIndex].id, message: parent.messages[messageIndex]))
      self.publishSubagents(parent)
    case state.stringField("status")
    of "completed": self.setSubagentState(parent, childId, SubagentIdle)
    of "failed": self.setSubagentState(parent, childId, SubagentFailed)
    else: discard

  proc ensureChild(self: AcpProvider, parent: AcpReplay, agentId: string,
      tag = SubagentTag(), owner: AcpReplay = nil): AcpReplay =
    let childId = subagentSessionId(parent.sessionId, agentId)
    result = self.children.getOrDefault(childId)
    if result != nil:
      return
    let holder = if owner != nil: owner else: parent
    let title = if tag.title.len > 0: tag.title else: "Subagent " & shortAgentId(agentId)
    result = AcpReplay(sessionId: childId, location: parent.location, planIndex: -1,
      parentId: holder.sessionId, agentId: agentId, title: title,
      status: "Subagent transcript (read-only).", activity: ChatActivityActive,
      toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
    self.children[childId] = result
    holder.subagents.add ChatSubagent(sessionId: childId, parentSessionId: holder.sessionId,
      agentId: agentId, title: title, role: tag.role, state: SubagentRunning)
    self.publishSubagents(holder)
    if tag.opencode:
      return
    if parent.toolIndices.hasKey(agentId):
      self.bindToolChild(parent, agentId)
      return
    # A blocking spawn reports no agent ID, so match it when exactly one is outstanding.
    var blocking: seq[string]
    for toolId in parent.unboundSpawns:
      let raw = spawnRaw(parent, toolId)
      if raw != nil and raw.kind == JObject and raw.stringField("mode") != "background":
        blocking.add toolId
    if blocking.len == 1:
      self.bindSpawn(parent, blocking[0], agentId)

  proc bindSpawn(self: AcpProvider, parent: AcpReplay, toolId, agentId: string) =
    let raw = spawnRaw(parent, toolId)
    if raw == nil or raw.kind != JObject:
      return
    let childId = subagentSessionId(parent.sessionId, agentId)
    if parent.spawnChildren.getOrDefault(toolId) == childId:
      return
    let pending = parent.unboundSpawns.find(toolId)
    if pending >= 0:
      parent.unboundSpawns.delete(pending)
    let child = self.ensureChild(parent, agentId)
    parent.spawnChildren[toolId] = childId
    var title = raw.stringField("description")
    if title.len == 0:
      title = raw.stringField("name")
    if title.len == 0:
      title = "Subagent " & shortAgentId(agentId)
    child.title = title
    inc child.revision
    self.publishUpdate(AgentChatUpdate(sessionId: childId, revision: child.revision,
      kind: ChatSessionTitleUpdated, title: title))
    let index = parent.subagentOf(childId)
    if index >= 0:
      parent.subagents[index].title = title
      parent.subagents[index].role = raw.stringField("agent_type")
      if parent.toolIndices.hasKey(toolId):
        let messageIndex = parent.toolIndices[toolId]
        parent.subagents[index].spawnMessageId = parent.messages[messageIndex].id
        parent.messages[messageIndex].blocks[0].sessionLink = childId
        inc parent.revision
        self.publishUpdate(AgentChatUpdate(sessionId: parent.sessionId,
          revision: parent.revision, kind: ChatMessageUpdated,
          messageId: parent.messages[messageIndex].id, message: parent.messages[messageIndex]))
    let prompt = raw.stringField("prompt")
    self.insertSubagentPrompt(child, prompt)
    self.publishSubagents(parent)

  proc applySpawnCompletion(self: AcpProvider, parent: AcpReplay, toolId: string) =
    ## A blocking spawn's tool call ends together with its subagent.
    let state = parent.toolStates.getOrDefault(toolId)
    let childId = parent.spawnChildren.getOrDefault(toolId)
    if state == nil or childId.len == 0:
      return
    let raw = state{"rawInput"}
    let status = state.stringField("status")
    if raw != nil and raw.kind == JObject and raw.stringField("mode") != "background" and
        status in ["completed", "failed"]:
      self.setSubagentState(parent, childId,
        if status == "failed": SubagentFailed else: SubagentIdle)

  proc matchBlockingSpawns(self: AcpProvider, parent: AcpReplay) =
    ## Blocking spawns report no agent ID. Pair them with the children no spawn claimed, in order,
    ## once the counts agree so a wrong pairing is never guessed.
    var claimed: seq[string]
    for childId in parent.spawnChildren.values:
      claimed.add childId
    var children: seq[string]
    for agent in parent.subagents:
      if agent.sessionId notin claimed:
        children.add agent.agentId
    var spawns: seq[string]
    for toolId in parent.unboundSpawns:
      let raw = spawnRaw(parent, toolId)
      if raw != nil and raw.kind == JObject and raw.stringField("mode") != "background":
        spawns.add toolId
    if spawns.len == 0 or spawns.len != children.len:
      return
    for i, toolId in spawns:
      self.bindSpawn(parent, toolId, children[i])
      self.applySpawnCompletion(parent, toolId)

  proc bindOpenCodeSpawn(self: AcpProvider, owner: AcpReplay, toolId, childId: string) =
    let child = self.children.getOrDefault(childId)
    let state = owner.toolStates.getOrDefault(toolId)
    let index = owner.subagentOf(childId)
    if child == nil or state == nil or index < 0:
      return
    let raw = state{"rawInput"}
    var changed = false
    if raw != nil and raw.kind == JObject:
      let role = raw.stringField("agent")
      if role.len > 0 and owner.subagents[index].role != role:
        owner.subagents[index].role = role
        changed = true
      self.insertSubagentPrompt(child, raw.stringField("prompt"))
    if owner.toolIndices.hasKey(toolId):
      let messageIndex = owner.toolIndices[toolId]
      if owner.messages[messageIndex].blocks[0].sessionLink != childId:
        owner.subagents[index].spawnMessageId = owner.messages[messageIndex].id
        owner.messages[messageIndex].blocks[0].sessionLink = childId
        inc owner.revision
        self.publishUpdate(AgentChatUpdate(sessionId: owner.sessionId,
          revision: owner.revision, kind: ChatMessageUpdated,
          messageId: owner.messages[messageIndex].id, message: owner.messages[messageIndex]))
        changed = true
    if changed:
      self.publishSubagents(owner)
    case state.stringField("status")
    of "completed": self.setSubagentState(owner, childId, SubagentIdle)
    of "failed": self.setSubagentState(owner, childId, SubagentFailed)
    else: discard

  proc syncOpenCodeSpawns(self: AcpProvider, owner: AcpReplay) =
    ## OpenCode spawns are `subagent` tool calls without a child ID. Pair them with the children
    ## no spawn claimed: by description first (the child's title), then by order once counts agree.
    var free: seq[string]
    var claimed: seq[string]
    for childId in owner.spawnChildren.values:
      claimed.add childId
    for agent in owner.subagents:
      if agent.sessionId notin claimed:
        free.add agent.sessionId
    var tools: seq[(int, string)]
    for id, index in owner.toolIndices:
      let state = owner.toolStates.getOrDefault(id)
      if state != nil and state.stringField("name") == "subagent":
        tools.add (index, id)
    tools.sort()
    var unmatched: seq[string]
    for (_, toolId) in tools:
      if owner.spawnChildren.hasKey(toolId):
        continue
      let raw = spawnRaw(owner, toolId)
      let description = if raw != nil and raw.kind == JObject: raw.stringField("description") else: ""
      var found = -1
      if description.len > 0:
        for i, childId in free:
          let index = owner.subagentOf(childId)
          if index >= 0 and owner.subagents[index].title == description:
            found = i
            break
      if found >= 0:
        owner.spawnChildren[toolId] = free[found]
        free.delete(found)
      else:
        unmatched.add toolId
    if unmatched.len > 0 and unmatched.len == free.len:
      for i, toolId in unmatched:
        owner.spawnChildren[toolId] = free[i]
    for (_, toolId) in tools:
      let childId = owner.spawnChildren.getOrDefault(toolId)
      if childId.len > 0:
        self.bindOpenCodeSpawn(owner, toolId, childId)

  proc linkSessionContent(self: AcpProvider, parent: AcpReplay, toolId: string)

  proc trackSubagents(self: AcpProvider, parent: AcpReplay, toolId: string) =
    ## Derives subagent bindings and state from the parent's own spawn and `read_agent` calls.
    self.linkSessionContent(parent, toolId)
    let state = parent.toolStates.getOrDefault(toolId)
    if state == nil:
      return
    if state.stringField("name") == "subagent":
      self.syncOpenCodeSpawns(parent)
      return
    if self.children.hasKey(subagentSessionId(parent.sessionId, toolId)):
      self.bindToolChild(parent, toolId)
      return
    let raw = state{"rawInput"}
    if raw == nil or raw.kind != JObject:
      return
    if raw.stringField("agent_type").len > 0:
      let agentId = tokenAfter(toolText(state), "agent_id:")
      if agentId.len > 0:
        self.bindSpawn(parent, toolId, agentId)
      elif not parent.spawnChildren.hasKey(toolId) and toolId notin parent.unboundSpawns:
        parent.unboundSpawns.add toolId
      self.applySpawnCompletion(parent, toolId)
      self.matchBlockingSpawns(parent)
    else:
      let agentId = raw.stringField("agent_id")
      if agentId.len > 0 and state.stringField("status") == "completed":
        let reported = parseSubagentState(toolText(state))
        if reported != SubagentUnknown:
          self.setSubagentState(parent, subagentSessionId(parent.sessionId, agentId), reported)

  proc rescanSubagents(self: AcpProvider, parent: AcpReplay) =
    var tools: seq[(int, string)]
    for id, index in parent.toolIndices:
      tools.add (index, id)
    tools.sort()
    for (_, id) in tools:
      self.trackSubagents(parent, id)
    var descendants: seq[AcpReplay]
    for child in self.children.values:
      if child.sessionId.startsWith(parent.sessionId & subagentSeparator):
        descendants.add child
    for child in descendants:
      self.syncOpenCodeSpawns(child)

  proc applyChildUpdate(self: AcpProvider, parent: AcpReplay, tag: SubagentTag,
      params: JsonNode): Result[void, AgentChatError] =
    let update = params{"update"}
    if update == nil or update.kind != JObject:
      return acpError[void]("invalid-response", "ACP returned an invalid session update.")
    # Nested OpenCode children hang below the child named by `parentID`, if already known.
    var owner = parent
    if tag.opencode and tag.parentId.len > 0 and tag.parentId != parent.sessionId:
      let outer = self.children.getOrDefault(subagentSessionId(parent.sessionId, tag.parentId))
      if outer != nil:
        owner = outer
    let existed = self.children.hasKey(subagentSessionId(parent.sessionId, tag.id))
    let child = self.ensureChild(parent, tag.id, tag, owner)
    let applied = self.applyUpdate(child, %*{"sessionId": child.sessionId, "update": update})
    # A malformed subagent update must not take the whole connection down.
    if applied.isErr:
      log lvlWarn, "Ignoring invalid subagent update: ", applied.error.message
    elif tag.opencode:
      let toolId = update.stringField("toolCallId")
      let state = child.toolStates.getOrDefault(toolId)
      if state != nil and state.stringField("name") == "subagent":
        self.syncOpenCodeSpawns(child)
    if tag.opencode and not existed:
      self.syncOpenCodeSpawns(owner)
    Result[void, AgentChatError].ok()

  proc cancelPermissions(self: AcpProvider, state: AcpReplay):
      Future[Result[void, AgentChatError]] {.async: (raises: []).}

  proc cancelPermissionsLater(self: AcpProvider, state: AcpReplay) {.async: (raises: []).} =
    let cancelled = await self.cancelPermissions(state)
    if cancelled.isErr:
      self.disconnect(cancelled.error.message)

  proc sessionState(self: AcpProvider, sessionId: string): AcpReplay =
    result = self.snapshots.getOrDefault(sessionId)
    if result == nil:
      result = self.replays.getOrDefault(sessionId)
    if result == nil:
      result = self.children.getOrDefault(sessionId)

  proc isLoading(self: AcpProvider, state: AcpReplay): bool =
    ## True while `state` or an ancestor is being replayed by session/load.
    var current = state
    var depth = 0
    while current != nil and depth < 64:
      if self.replays.getOrDefault(current.sessionId) == current:
        return true
      if current.parentId.len == 0:
        return false
      current = self.sessionState(current.parentId)
      inc depth
    false

  proc sessionLabel(self: AcpProvider, sessionId: string): string =
    let state = self.sessionState(sessionId)
    if state == nil:
      return ""
    if state.parentId.len > 0:
      let parent = self.sessionState(state.parentId)
      if parent != nil:
        let index = parent.subagentOf(sessionId)
        if index >= 0:
          return parent.subagents[index].title
    state.title

  proc optionalString(update: JsonNode, key: string, value: var string): bool =
    ## True when the patch names `key`; null clears it.
    if not update.hasKey(key):
      return false
    value = if update[key].kind == JString: update[key].getStr() else: ""
    true

  proc applySubagentUpdate(self: AcpProvider, outer: AcpReplay, update: JsonNode):
      Result[void, AgentChatError] =
    ## Standard ACP `subagent_update`: announces a child session or patches its fields.
    let childId = update.stringField("sessionId")
    if childId.len == 0 or childId == outer.sessionId or self.snapshots.hasKey(childId) or
        self.replays.hasKey(childId):
      log lvlWarn, "Ignoring invalid subagent announcement: ", childId
      return Result[void, AgentChatError].ok()
    var child = self.children.getOrDefault(childId)
    var created = false
    if child == nil:
      if self.children.len >= 256:
        log lvlWarn, "Ignoring subagent announcement: too many subagents"
        return Result[void, AgentChatError].ok()
      child = AcpReplay(sessionId: childId, location: outer.location, planIndex: -1,
        parentId: outer.sessionId, agentId: childId,
        status: "Subagent transcript (read-only).", activity: ChatActivityUnknown,
        toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
      self.children[childId] = child
      outer.subagents.add ChatSubagent(sessionId: childId, parentSessionId: outer.sessionId,
        agentId: childId, title: "Subagent " & shortAgentId(childId))
      created = true
    elif child.parentId != outer.sessionId:
      log lvlWarn, "Ignoring subagent update that would change the parent of ", childId
      return Result[void, AgentChatError].ok()
    let index = outer.subagentOf(childId)
    if index < 0:
      return Result[void, AgentChatError].ok()
    let before = outer.subagents[index]
    var entry = before
    # State and capabilities replayed by session/load are historical, never current.
    let historical = self.isLoading(outer)
    var text: string
    if optionalString(update, "title", text):
      entry.title = if text.len > 0: text else: "Subagent " & shortAgentId(childId)
    if optionalString(update, "description", text):
      entry.description = text
    if optionalString(update, "cwd", text):
      entry.cwd = text
    if update.hasKey("capabilities") and not historical:
      let capabilities = update["capabilities"]
      entry.canCancel = capabilities.kind == JObject and capabilities{"cancel"} != nil and
        capabilities["cancel"].kind == JObject
    if update.hasKey("state") and not historical:
      let reported = update["state"]
      entry.state = SubagentUnknown
      entry.stopReason = ""
      if reported.kind == JObject:
        case reported.stringField("state")
        of "running": entry.state = SubagentRunning
        of "requires_action": entry.state = SubagentRequiresAction
        of "idle":
          entry.stopReason = reported.stringField("stopReason")
          entry.state = if entry.stopReason == "error": SubagentFailed else: SubagentIdle
        else: discard
    outer.subagents[index] = entry
    child.canCancel = entry.canCancel
    if child.title.len == 0 or child.title == before.title:
      if child.title != entry.title:
        child.title = entry.title
        inc child.revision
        self.publishUpdate(AgentChatUpdate(sessionId: childId, revision: child.revision,
          kind: ChatSessionTitleUpdated, title: child.title))
    if created or entry != before:
      self.publishSubagents(outer)
      inc child.revision
      self.publishUpdate(AgentChatUpdate(sessionId: childId, revision: child.revision,
        kind: ChatSubagentsUpdated, subagents: @[entry]))
    self.setChildActivity(child, case entry.state
      of SubagentRunning, SubagentRequiresAction: ChatActivityActive
      of SubagentIdle, SubagentFailed: ChatActivityIdle
      else: ChatActivityUnknown)
    if entry.state == SubagentIdle and entry.stopReason == "cancelled" and
        before.stopReason != "cancelled" and child.permissions.len > 0:
      asyncSpawn self.cancelPermissionsLater(child)
    Result[void, AgentChatError].ok()

  proc linkSessionContent(self: AcpProvider, parent: AcpReplay, toolId: string) =
    ## A tool call can reference a child session in its content for display.
    let state = parent.toolStates.getOrDefault(toolId)
    if state == nil or not parent.toolIndices.hasKey(toolId):
      return
    let content = state{"content"}
    if content == nil or content.kind != JArray:
      return
    for item in content:
      if item.kind == JObject and item.stringField("type") == "session":
        let id = item.stringField("sessionId")
        if self.children.hasKey(id):
          let messageIndex = parent.toolIndices[toolId]
          if parent.messages[messageIndex].blocks[0].sessionLink != id:
            parent.messages[messageIndex].blocks[0].sessionLink = id
            inc parent.revision
            self.publishUpdate(AgentChatUpdate(sessionId: parent.sessionId,
              revision: parent.revision, kind: ChatMessageUpdated,
              messageId: parent.messages[messageIndex].id,
              message: parent.messages[messageIndex]))
          return

  proc applyStandardChildUpdate(self: AcpProvider, child: AcpReplay, params: JsonNode):
      Result[void, AgentChatError] =
    let update = params{"update"}
    if update == nil or update.kind != JObject:
      return acpError[void]("invalid-response", "ACP returned an invalid session update.")
    let applied = self.applyUpdate(child, params)
    # A malformed subagent update must not take the whole connection down.
    if applied.isErr:
      log lvlWarn, "Ignoring invalid subagent update: ", applied.error.message
    elif update.stringField("sessionUpdate") in ["tool_call", "tool_call_update"]:
      self.trackSubagents(child, update.stringField("toolCallId"))
    Result[void, AgentChatError].ok()

  proc handleUpdate(self: AcpProvider, params: JsonNode, replay: AcpReplay):
      Result[void, AgentChatError] =
    prof("agentChatAcp.handleUpdate")
    if params == nil or params.kind != JObject or params.stringField("sessionId").len == 0:
      return acpError[void]("invalid-response", "ACP returned an invalid session update.")
    let sessionId = params.stringField("sessionId")
    let tag = subagentTag(params)
    if tag.id.len > 0:
      var parent = self.snapshots.getOrDefault(sessionId)
      if parent == nil:
        parent = self.replays.getOrDefault(sessionId)
      if parent == nil and replay != nil and replay.sessionId == sessionId:
        parent = replay
      if parent != nil and not parent.replayAbandoned:
        return self.applyChildUpdate(parent, tag, params)
    let incoming = params{"update"}
    let incomingKind = if incoming != nil and incoming.kind == JObject:
      incoming.stringField("sessionUpdate") else: ""
    if incomingKind in ["session_message", "session_message_chunk"]:
      let sender = self.sessionLabel(incoming.stringField("senderSessionId"))
      if sender.len > 0:
        incoming["_senderTitle"] = %sender
    if incomingKind == "subagent_update":
      var outer = self.sessionState(sessionId)
      if outer == nil and replay != nil and replay.sessionId == sessionId:
        outer = replay
      if outer != nil and not outer.replayAbandoned:
        return self.applySubagentUpdate(outer, incoming)
      return Result[void, AgentChatError].ok()
    let standardChild = self.children.getOrDefault(sessionId)
    if standardChild != nil:
      return self.applyStandardChildUpdate(standardChild, params)
    let loading = self.replays.getOrDefault(sessionId)
    if loading != nil:
      if loading.replayAbandoned:
        return Result[void, AgentChatError].ok()
      return loading.applyReplay(params)
    if replay != nil and sessionId == replay.sessionId:
      return replay.applyReplay(params)
    if not self.snapshots.hasKey(sessionId):
      if self.creatingSessions > 0 and params{"update"}.stringField("sessionUpdate") == "available_commands_update":
        let parsed = parseCommands(params["update"])
        if parsed.isErr:
          return Result[void, AgentChatError].err(parsed.error)
        if self.earlyCommands.hasKey(sessionId) or self.earlyCommands.len < 64:
          self.earlyCommands[sessionId] = parsed.value
        else:
          return acpError[void]("invalid-response", "ACP sent too many unknown session command updates.")
      elif self.creatingSessions > 0 and params{"update"}.stringField("sessionUpdate") in
          ["config_option_update", "current_mode_update"]:
        if not self.earlySettings.hasKey(sessionId) and self.earlySettings.len >= 64:
          return acpError[void]("invalid-response", "ACP sent too many unknown session settings updates.")
        discard self.earlySettings.mgetOrPut(sessionId, @[])
        if self.earlySettings[sessionId].len >= 128:
          return acpError[void]("invalid-response", "ACP sent too many early session settings updates.")
        self.earlySettings[sessionId].add params
      return Result[void, AgentChatError].ok()
    let state = self.snapshots[sessionId]
    let update = params{"update"}
    let kind = update.stringField("sessionUpdate")
    let steeringEcho = state.steeringEcho
    if steeringEcho != nil and not steeringEcho.matched and kind == "user_message_chunk":
      if echoAdvance(steeringEcho.prompt, steeringEcho.text, steeringEcho.keys,
          steeringEcho.index, update{"content"}):
        steeringEcho.updates.add params
        if steeringEcho.text == steeringEcho.prompt and
            steeringEcho.index == steeringEcho.keys.len:
          steeringEcho.matched = true
          if steeringEcho.confirmed:
            state.steeringEcho = nil
        return Result[void, AgentChatError].ok()
      state.steeringEcho = nil
      for item in steeringEcho.updates:
        let applied = self.handleUpdate(item, nil)
        if applied.isErr:
          return applied
    if state.echoActive:
      if kind == "user_message_chunk" and echoAdvance(state.echoPrompt, state.echoText,
          state.echoKeys, state.echoIndex, update{"content"}):
        state.echoUpdates.add params
        if state.echoText == state.echoPrompt and state.echoIndex == state.echoKeys.len:
          state.echoActive = false
          state.echoUpdates.setLen(0)
        return Result[void, AgentChatError].ok()
      if kind notin ["available_commands_update", "current_mode_update",
          "config_option_update", "session_info_update", "usage_update"]:
        state.echoActive = false
        let buffered = move(state.echoUpdates)
        state.echoUpdates = @[]
        for item in buffered:
          let applied = self.handleUpdate(item, nil)
          if applied.isErr:
            return applied
    let applied = self.applyUpdate(state, params)
    if applied.isOk and kind in ["tool_call", "tool_call_update"]:
      self.trackSubagents(state, update.stringField("toolCallId"))
    return applied

  proc applyUpdate(self: AcpProvider, state: AcpReplay, params: JsonNode):
      Result[void, AgentChatError] =
    let sessionId = state.sessionId
    let update = params{"update"}
    let kind = update.stringField("sessionUpdate")
    let oldSessionTitle = state.title
    let oldUsage = state.usage
    let oldCommands = state.commands
    let oldCount = state.messages.len
    var index = -1
    case kind
    of "user_message_chunk", "agent_message_chunk", "agent_thought_chunk",
        "session_message", "session_message_chunk":
      if oldCount > 0:
        index = oldCount - 1
    of "tool_call_update":
      index = state.toolIndices.getOrDefault(update.stringField("toolCallId"), -1)
    of "plan":
      index = state.planIndex
    else:
      discard
    var oldText, oldTitle, oldSignature: string
    var oldStatus = StepUnknown
    var oldBlockCount, oldLastLen = 0
    if index >= 0:
      oldBlockCount = state.messages[index].blocks.len
      oldLastLen = state.messages[index].blocks[^1].text.len
      oldSignature = filesSignature(state.messages[index].blocks[0])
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
    if state.commands != oldCommands:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatCommandsUpdated, commands: state.commands))
    if state.title != oldSessionTitle:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatSessionTitleUpdated, title: state.title))
    if state.messages.len > oldCount:
      index = state.messages.high
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatMessageInserted, message: state.messages[index],
        beforeMessageId: state.firstVisiblePermission()))
    elif index >= 0 and (state.messages[index].blocks[0].text != oldText or
        filesSignature(state.messages[index].blocks[0]) != oldSignature or
        state.messages[index].blocks.len != oldBlockCount or
        state.messages[index].blocks[^1].text.len != oldLastLen or
        state.messages[index].blocks[0].stepStatus != oldStatus or
        state.messages[index].blocks[0].title != oldTitle):
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
        kind: ChatMessageUpdated, messageId: state.messages[index].id,
        message: state.messages[index]))
    Result[void, AgentChatError].ok()

  proc flushSteeringEcho(self: AcpProvider, state: AcpReplay): Result[void, AgentChatError] =
    let echo = state.steeringEcho
    state.steeringEcho = nil
    if echo != nil and not (echo.matched and echo.confirmed):
      for item in echo.updates:
        let applied = self.handleUpdate(item, nil)
        if applied.isErr:
          return applied
    Result[void, AgentChatError].ok()

  proc emitActivity(self: AcpProvider, state: AcpReplay, activity: ChatActivity) =
    if state.activity != activity:
      state.activity = activity
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: state.sessionId,
        revision: state.revision, kind: ChatActivityUpdated, activity: activity))

  proc respondingStatus(self: AcpProvider): string =
    if self.supportsSteering: "Copilot is responding. Send another message to steer."
    else: "Copilot is responding."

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
      if not permission.automatic:
        messages.add permission.message
    AgentChatSnapshot(messages: messages, revision: state.revision, title: state.title,
      activity: state.activity, status: genericAcpMessage(state.status), usage: state.usage,
      commands: state.commands, subagents: state.subagents, parentSessionId: state.parentId,
      canCancel: state.canCancel)

  proc sendMessage(self: AcpProvider, message: JsonNode,
      allowed: proc(): bool {.gcsafe, raises: [].} = nil,
      onWritten: proc() {.gcsafe, raises: [].} = nil):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let generation = self.generation
    try:
      while self.writeBusy and self.available and generation == self.generation:
        await sleepAsync(10)
      if not self.available or generation != self.generation or self.connection == nil or
          not self.aliveImpl(self):
        return acpError[void]("disconnected", "Copilot ACP connection closed.")
      self.writeBusy = true
      defer:
        if generation == self.generation:
          self.writeBusy = false
      if allowed != nil and not allowed():
        return acpError[void]("stale-permission", "The permission request is no longer available.")
      let write = self.connection.send($message & "\n")
      if write == nil:
        return acpError[void]("disconnected", "Copilot ACP input is closed.")
      if onWritten != nil:
        onWritten()
      await write
      if not self.available or generation != self.generation or not self.aliveImpl(self):
        return acpError[void]("disconnected", "Copilot ACP connection closed while writing.")
      return Result[void, AgentChatError].ok()
    except CancelledError:
      return acpError[void]("cancelled", "Copilot ACP write was cancelled.")
    except CatchableError:
      return acpError[void]("disconnected", "Copilot ACP connection closed while writing.")

  proc trackRequestForm(self: AcpProvider, requestId: int, permission: AcpPermission) =
    permission.waitRequestId = requestId
    self.requestForms.mgetOrPut(requestId, @[]).add permission
    let timing = self.requestTimings.getOrDefault(requestId)
    if timing != nil:
      if timing.pauseCount == 0:
        timing.pauseStarted = getMonoTime()
      inc timing.pauseCount

  proc interactionState(self: AcpProvider, sessionId: string): AcpReplay =
    result = self.snapshots.getOrDefault(sessionId)
    if result == nil:
      result = self.replays.getOrDefault(sessionId)
    if result == nil:
      result = self.children.getOrDefault(sessionId)

  proc isAttached(self: AcpProvider, sessionId: string): bool =
    ## A subagent is attached while it or any ancestor session is shown in a view.
    var id = sessionId
    var depth = 0
    while id.len > 0 and depth < 64:
      if self.sessionAttachments.getOrDefault(id) > 0:
        return true
      let child = self.children.getOrDefault(id)
      if child == nil:
        return false
      id = child.parentId
      inc depth
    false

  proc mirrorPermission(self: AcpProvider, permission: AcpPermission, state: AcpReplay,
      toolId: string) =
    ## Also shows the request in the session a user may be looking at instead: the parent of
    ## a subagent, or the subagent that owns the tool call a parent-session request names.
    var target: AcpReplay
    if state.parentId.len > 0:
      target = self.sessionState(state.parentId)
    elif toolId.len > 0:
      for child in self.children.values:
        if not child.toolStates.hasKey(toolId):
          continue
        var current = child
        var depth = 0
        while current != nil and depth < 64:
          if current.parentId == state.sessionId:
            target = child
            break
          current = self.sessionState(current.parentId)
          inc depth
        if target != nil:
          break
    if target == nil or target == state:
      return
    target.permissions.add permission
    permission.mirrors.add target
    inc target.revision
    self.publishUpdate(AgentChatUpdate(sessionId: target.sessionId, revision: target.revision,
      kind: ChatMessageInserted, message: permission.message))

  proc removePermission(self: AcpProvider, permission: AcpPermission) =
    if self.permissions.getOrDefault(permission.key) != permission:
      return
    self.permissions.del(permission.key)
    for mirror in permission.mirrors:
      for i, item in mirror.permissions:
        if item == permission:
          mirror.permissions.delete(i)
          break
      inc mirror.revision
      self.publishUpdate(AgentChatUpdate(sessionId: mirror.sessionId, revision: mirror.revision,
        kind: ChatMessageRemoved, messageId: permission.message.id))
    permission.mirrors.setLen(0)
    if permission.waitRequestId != 0:
      let requestId = permission.waitRequestId
      var forms = self.requestForms.getOrDefault(requestId)
      for i, item in forms:
        if item == permission:
          forms.delete(i)
          break
      if forms.len == 0:
        self.requestForms.del(requestId)
      else:
        self.requestForms[requestId] = forms
      let timing = self.requestTimings.getOrDefault(requestId)
      if timing != nil and timing.pauseCount > 0:
        dec timing.pauseCount
        if timing.pauseCount == 0:
          timing.paused += getMonoTime() - timing.pauseStarted
    if permission.originRequestId != 0:
      self.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageRemoved,
        messageId: permission.message.id))
      return
    let state = if permission.sessionState != nil: permission.sessionState
      else: self.interactionState(permission.sessionId)
    if state == nil:
      return
    for i, item in state.permissions:
      if item == permission:
        state.permissions.delete(i)
        break
    if permission.automatic:
      return
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: state.sessionId, revision: state.revision,
      kind: ChatMessageRemoved, messageId: permission.message.id))
    if state.permissions.len == 0 and state.turnStarted and not state.cancelRequested:
      self.emitStatus(state, self.respondingStatus())

  proc permissionResult(id: JsonNode, choice: string): JsonNode =
    if choice.len == 0:
      %*{"jsonrpc": "2.0", "id": id, "result": {"outcome": {"outcome": "cancelled"}}}
    else:
      %*{"jsonrpc": "2.0", "id": id,
        "result": {"outcome": {"outcome": "selected", "optionId": choice}}}

  proc cancelInteraction(self: AcpProvider, permission: AcpPermission,
      agentCancelled = false, claimed = false): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    try:
      if not claimed:
        if permission.cancelled:
          while self.permissions.getOrDefault(permission.key) == permission:
            await sleepAsync(10)
          return Result[void, AgentChatError].ok()
        permission.cancelled = true
      while permission.responding and self.permissions.getOrDefault(permission.key) == permission:
        await sleepAsync(10)
      if self.permissions.getOrDefault(permission.key) != permission:
        return Result[void, AgentChatError].ok()
      permission.responding = true
      let reply =
        if agentCancelled:
          %*{"jsonrpc": "2.0", "id": permission.requestId,
            "error": {"code": -32800, "message": "Request cancelled"}}
        elif permission.message.blocks[0].isForm:
          %*{"jsonrpc": "2.0", "id": permission.requestId, "result": {"action": "cancel"}}
        else:
          permissionResult(permission.requestId, "")
      let sent = await self.sendMessage(reply)
      permission.responding = false
      if sent.isErr:
        return sent
      self.removePermission(permission)
      return Result[void, AgentChatError].ok()
    except CancelledError:
      return acpError[void]("cancelled", "Cancelling the ACP interaction was interrupted.")

  proc cancelPermissions(self: AcpProvider, state: AcpReplay):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    while state.permissions.len > 0:
      let permission = state.permissions[0]
      let sent = await self.cancelInteraction(permission)
      if sent.isErr:
        return sent
    return Result[void, AgentChatError].ok()

  proc respondAcpPermission(provider: AgentChatProvider, session: AgentChatSessionRef,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[Result[void, AgentChatError]] {.async: (raises: []).}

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
    var allowIndices: seq[int]
    var hasAllowAlways = false
    var seen = initTable[string, bool]()
    if valid:
      for index, option in options.elems:
        let optionId = option.stringField("optionId")
        let name = option.stringField("name")
        let kind = option.stringField("kind")
        let label = case kind
          of "allow_once": "Allow once"
          of "allow_always": "Allow always"
          of "reject_once": "Reject once"
          of "reject_always": "Reject always"
          else: ""
        if optionId.len == 0 or label.len == 0 or seen.hasKey(optionId) or
            (option.hasKey("name") and option["name"].kind != JString):
          valid = false
          break
        seen[optionId] = true
        choices.add ChatInteractionChoice(id: optionId, label: if name.len > 0: name else: label)
        if kind == "allow_once":
          allowIndices.add index
        elif kind == "allow_always":
          hasAllowAlways = true
    let state = block:
      let known = self.snapshots.getOrDefault(sessionId)
      if known != nil: known else: self.children.getOrDefault(sessionId)
    if not valid:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "Invalid permission request"}})
    if self.permissions.hasKey($id):
      return acpError[void]("invalid-response", "Copilot ACP reused a pending permission request ID.")
    if state == nil:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32002, "message": "Unknown session", "data": {"sessionId": sessionId}}})
    if not state.turnStarted and state.parentId.len == 0:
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
    var localChoices: Table[string, tuple[optionId: string, key: JsonNode]]
    var automaticOption = ""
    if not hasAllowAlways:
      for index in allowIndices:
        let key = permissionKey(params, details, options, index)
        if key == nil:
          continue
        let option = options[index]
        var localId = "__nev_allow_always_" & $index
        while seen.hasKey(localId):
          localId.add "_"
        seen[localId] = true
        localChoices[localId] = (option.stringField("optionId"), key)
        var localLabel = "Allow always (this session)"
        if allowIndices.len > 1:
          let name = option.stringField("name")
          localLabel.add ": " & (if name.len > 0: name else: option.stringField("optionId"))
        choices.add ChatInteractionChoice(id: localId, label: localLabel)
        if key in state.allowedPermissions and automaticOption.len == 0:
          automaticOption = option.stringField("optionId")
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
    let permission = AcpPermission(requestId: id, key: $id, sessionId: sessionId, sessionState: state,
      localChoices: localChoices,
      summary: if title.len > 0: title elif kind.len > 0: kind else: toolId,
      automatic: automaticOption.len > 0 and self.isAttached(sessionId),
      message: ChatMessage(id: messageId, role: System, author: "Agent",
        blocks: @[ChatBlock(id: messageId & "-choice", kind: Interaction,
          title: "Permission requested" & (if kind.len > 0: ": " & kind else: ""),
          text: text, choices: choices, overlay: true)]))
    self.permissions[permission.key] = permission
    state.permissions.add permission
    if permission.automatic:
      let session = AgentChatSessionRef(sessionId: sessionId, location: state.location)
      let sent = await respondAcpPermission(self, session, messageId, messageId & "-choice",
        ChatInteractionResponse(choiceId: automaticOption))
      if sent.isErr and sent.error.code notin ["cancelled", "unknown-permission"]:
        return sent
      return Result[void, AgentChatError].ok()
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
      kind: ChatMessageInserted, message: permission.message))
    self.emitStatus(state, "Copilot is waiting for permission.")
    self.mirrorPermission(permission, state, toolId)
    return Result[void, AgentChatError].ok()

  proc receiveSessionForm(self: AcpProvider, request: JsonNode):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let id = request{"id"}
    let params = request{"params"}
    if id == nil or id.kind notin {JsonNodeKind.JString, JsonNodeKind.JInt}:
      return acpError[void]("invalid-response", "ACP returned an invalid elicitation request ID.")
    if self.permissions.hasKey($id):
      return acpError[void]("invalid-response", "ACP reused a pending interaction request ID.")
    if params == nil or params.kind != JObject or params.stringField("mode") != "form" or
        params{"message"} == nil or params["message"].kind != JString or
        params["message"].getStr().len > 32768 or params.stringField("sessionId").len == 0 or
        params.hasKey("requestId") or
        (params.hasKey("toolCallId") and params["toolCallId"].kind notin {JsonNodeKind.JString, JsonNodeKind.JNull}):
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "Invalid session form request"}})
    let fields = parseAcpForm(params{"requestedSchema"})
    if fields.isErr:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": fields.error.message}})
    let sessionId = params.stringField("sessionId")
    let state = self.interactionState(sessionId)
    if state == nil or state.replayAbandoned or not self.isAttached(sessionId):
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32002, "message": "Unknown or unattached session",
          "data": {"sessionId": sessionId}}})
    if state.cancelRequested:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "result": {"action": "cancel"}})
    let schema = params["requestedSchema"]
    var text = params["message"].getStr()
    let description = schema.stringField("description")
    if description.len > 0:
      text.add "\n\n" & description
    let toolId = params.stringField("toolCallId")
    if toolId.len > 0:
      text.add "\n\nTool call: " & toolId
    let title = schema.stringField("title")
    inc self.nextPermissionId
    let messageId = "acp-form-" & $self.nextPermissionId
    let permission = AcpPermission(requestId: id, key: $id, sessionId: sessionId, sessionState: state,
      message: ChatMessage(id: messageId, role: System, author: self.source,
        blocks: @[ChatBlock(id: messageId & "-form", kind: Interaction,
          title: self.source & ": " & (if title.len > 0: title else: "Information requested"),
          text: text, isForm: true, formFields: fields.value, overlay: true,
          allowReject: true, allowCancel: true)]))
    self.permissions[permission.key] = permission
    state.permissions.add permission
    for requestId, replay in self.replayRequests:
      if replay == state and self.sentRequests.getOrDefault(requestId):
        self.trackRequestForm(requestId, permission)
        break
    inc state.revision
    self.publishUpdate(AgentChatUpdate(sessionId: sessionId, revision: state.revision,
      kind: ChatMessageInserted, message: permission.message))
    if state.turnStarted:
      self.emitStatus(state, "ACP agent is waiting for information.")
    self.mirrorPermission(permission, state, toolId)
    return Result[void, AgentChatError].ok()

  proc receiveRequestForm(self: AcpProvider, request: JsonNode):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let id = request{"id"}
    let params = request{"params"}
    if id == nil or id.kind notin {JsonNodeKind.JString, JsonNodeKind.JInt}:
      return acpError[void]("invalid-response", "ACP returned an invalid elicitation request ID.")
    if self.permissions.hasKey($id):
      return acpError[void]("invalid-response", "ACP reused a pending interaction request ID.")
    if params == nil or params.kind != JObject or params.stringField("mode") != "form" or
        params{"message"} == nil or params["message"].kind != JString or
        params["message"].getStr().len > 32768 or params.hasKey("sessionId") or
        params.hasKey("toolCallId") or params{"requestId"} == nil or
        params["requestId"].kind != JsonNodeKind.JInt or params["requestId"].getBiggestInt() <= 0:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "Invalid request-scoped form"}})
    let origin = params["requestId"].getInt()
    if not self.pending.hasKey(origin) or not self.sentRequests.getOrDefault(origin) or
        self.requestSessions.hasKey(origin):
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": "Unknown client request"}})
    let fields = parseAcpForm(params{"requestedSchema"})
    if fields.isErr:
      return await self.sendMessage(%*{"jsonrpc": "2.0", "id": id,
        "error": {"code": -32602, "message": fields.error.message}})
    let schema = params["requestedSchema"]
    var text = params["message"].getStr()
    let description = schema.stringField("description")
    if description.len > 0:
      text.add "\n\n" & description
    let title = schema.stringField("title")
    inc self.nextPermissionId
    let messageId = "acp-form-" & $self.nextPermissionId
    let interaction = AcpPermission(requestId: id, key: $id, originRequestId: origin,
      message: ChatMessage(id: messageId, role: System, author: self.source,
        blocks: @[ChatBlock(id: messageId & "-form", kind: Interaction,
          title: self.source & ": " & (if title.len > 0: title else: "Information requested"),
          text: text, isForm: true, formFields: fields.value, overlay: true,
          allowReject: true, allowCancel: true)]))
    self.permissions[interaction.key] = interaction
    self.trackRequestForm(origin, interaction)
    self.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageInserted, message: interaction.message))
    return Result[void, AgentChatError].ok()

  proc cancelRequestForms(self: AcpProvider, forms: seq[AcpPermission], generation: uint64)
      {.async: (raises: []).} =
    for form in forms:
      let sent = await self.cancelInteraction(form, claimed = true)
      if sent.isErr:
        if generation == self.generation:
          self.disconnect(sent.error.message)
        return

  proc retireRequestForms(self: AcpProvider, requestId: int) =
    var forms: seq[AcpPermission]
    for form in self.requestForms.getOrDefault(requestId):
      if not form.cancelled:
        form.cancelled = true
        forms.add form
    if forms.len > 0:
      asyncSpawn self.cancelRequestForms(forms, self.generation)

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
      elif response.stringField("method") == "elicitation/create":
        let params = response{"params"}
        var received: Result[void, AgentChatError]
        if params.stringField("mode") != "form":
          received = await self.sendMessage(%*{"jsonrpc": "2.0", "id": response["id"],
            "error": {"code": -32602, "message": "Elicitation mode not supported"}})
        elif params != nil and params.kind == JObject and params.hasKey("requestId"):
          received = await self.receiveRequestForm(response)
        else:
          received = await self.receiveSessionForm(response)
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
          let sent = await self.cancelInteraction(permission, agentCancelled = true)
          if sent.isErr:
            return Result[bool, AgentChatError].err(sent.error)
    elif response.stringField("method") == "session/update":
      let applied = self.handleUpdate(response{"params"}, replay)
      if applied.isErr:
        return Result[bool, AgentChatError].err(applied.error)
    return Result[bool, AgentChatError].ok(true)

  proc nextLine(self: AcpProvider): Future[string] {.raises: [IOError].} =
    if self.pendingLine == nil:
      self.pendingLine = self.connection.recvLine()
    self.pendingLine

  proc dispatchIncomingMethod(self: AcpProvider, message: JsonNode,
      generation: uint64) {.async: (raises: []).} =
    let handled = await self.handleMessage(message, nil)
    if generation == self.generation and handled.isErr:
      self.disconnect(handled.error.message)

  proc drainIncoming(self: AcpProvider, generation: uint64) {.async: (raises: []).} =
    try:
      while generation == self.generation and self.available:
        if not self.aliveImpl(self):
          self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
          return
        let line = self.nextLine()
        if not line.finished():
          await sleepAsync(10)
          continue
        self.pendingLine = nil
        let parsed = parseAcpJson(line.read())
        if parsed.isErr:
          self.disconnect(parsed.error.message, parsed.error.code)
          return
        let response = parsed.value
        if response.kind != JObject or response.stringField("jsonrpc") != "2.0":
          self.disconnect("Copilot ACP returned an invalid JSON-RPC message.")
          return
        if response.hasKey("method"):
          if response.stringField("method") == "session/update" and not response.hasKey("id"):
            let applied = self.handleUpdate(response{"params"}, nil)
            if applied.isErr:
              self.disconnect(applied.error.message, applied.error.code)
              return
          else:
            asyncSpawn self.dispatchIncomingMethod(response, generation)
        else:
          if not response.hasKey("id") or response["id"].kind != JInt or
              response.hasKey("result") == response.hasKey("error"):
            self.disconnect("Copilot ACP returned an invalid JSON-RPC response.")
            return
          let id = response["id"].getInt()
          let pending = self.pending.getOrDefault(id)
          if pending == nil:
            let abandoned = self.abandonedReplays.getOrDefault(id)
            if abandoned != nil:
              self.abandonedReplays.del(id)
              if self.replays.getOrDefault(abandoned.sessionId) == abandoned:
                self.replays.del(abandoned.sessionId)
            if id <= 0 or id > self.nextId:
              self.disconnect("Copilot ACP returned an unexpected response.")
              return
          else:
            self.retireRequestForms(id)
            self.pending.del(id)
            self.sentRequests.del(id)
            self.requestSessions.del(id)
            self.requestTimings.del(id)
            let replay = self.replayRequests.getOrDefault(id)
            if replay != nil:
              self.replayRequests.del(id)
              self.replays.del(replay.sessionId)
            if response.hasKey("error"):
              let error = response["error"]
              if error.kind != JObject or error{"code"} == nil or error["code"].kind != JInt:
                pending.complete(acpError[JsonNode]("invalid-response", "Copilot ACP returned an invalid JSON-RPC error."))
                self.disconnect()
                return
              let code = error["code"].getInt()
              if code == -32000:
                pending.complete(acpError[JsonNode]("authentication-required",
                  "The ACP agent requires authentication. Sign in with its CLI and refresh."))
              else:
                pending.complete(acpError[JsonNode]("rpc-error",
                  "Copilot ACP request failed (JSON-RPC code " & $code & ")."))
            else:
              if replay != nil:
                if response["result"].kind != JObject or not validConfigOptions(response["result"]):
                  pending.complete(acpError[JsonNode]("invalid-response", "ACP returned an invalid session load response."))
                  self.disconnect()
                  return
                replay.applyModels(response["result"], preserveUpdates = true)
                self.snapshots[replay.sessionId] = replay
              pending.complete(Result[JsonNode, AgentChatError].ok(response["result"]))
          # Let the completed operation establish its turn boundary before later updates.
          await sleepAsync(1)
    except CancelledError:
      if generation == self.generation:
        self.disconnect("Copilot ACP reader was cancelled.")
    except CatchableError:
      if generation == self.generation:
        self.disconnect("Copilot ACP connection closed.")

  proc startReader(self: AcpProvider) =
    if not self.readerRunning:
      self.readerRunning = true
      asyncSpawn self.drainIncoming(self.generation)

  proc tickAcp(provider: AgentChatProvider) =
    prof("agentChatAcp.tickAcp")
    let self = AcpProvider(provider)
    if not self.initialized:
      return
    if not self.aliveImpl(self):
      self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
      return
    self.startReader()

  proc expireRequest(self: AcpProvider, id: int,
      pending: Future[Result[JsonNode, AgentChatError]], generation: uint64) {.async: (raises: []).} =
    try:
      let started = getMonoTime()
      let timeout = max(1, int(self.timeoutSeconds * 1000))
      while generation == self.generation and self.pending.getOrDefault(id) == pending:
        let timing = self.requestTimings.getOrDefault(id)
        let now = getMonoTime()
        var paused = if timing == nil: initDuration() else: timing.paused
        if timing != nil and timing.pauseCount > 0:
          paused += now - timing.pauseStarted
        let elapsed = (now - started - paused).inMilliseconds
        if elapsed >= timeout:
          self.retireRequestForms(id)
          self.pending.del(id)
          self.sentRequests.del(id)
          self.requestSessions.del(id)
          self.requestTimings.del(id)
          let replay = self.replayRequests.getOrDefault(id)
          if replay != nil and replay.replaySent:
            replay.replayAbandoned = true
            self.abandonedReplays[id] = replay
          self.replayRequests.del(id)
          pending.complete(acpError[JsonNode]("timeout", "Copilot ACP request timed out."))
          return
        await sleepAsync(min(50, max(1, timeout - int(elapsed))))
    except CancelledError:
      discard

  proc writeRequest(self: AcpProvider, message: JsonNode, id: int,
      pending: Future[Result[JsonNode, AgentChatError]], generation: uint64,
      onSent: proc() {.gcsafe, raises: [].},
      allowed: proc(): bool {.gcsafe, raises: [].}) {.async: (raises: []).} =
    let sent = await self.sendMessage(message,
      allowed = proc(): bool =
        self.pending.getOrDefault(id) == pending and (allowed == nil or allowed()),
      onWritten = proc() =
        self.sentRequests[id] = true
        let replay = self.replayRequests.getOrDefault(id)
        if replay != nil:
          replay.replaySent = true
        if onSent != nil:
          onSent()
        self.startReader())
    if sent.isErr and generation == self.generation:
      if self.pending.getOrDefault(id) == pending:
        self.retireRequestForms(id)
        self.pending.del(id)
        self.sentRequests.del(id)
        self.requestSessions.del(id)
        self.requestTimings.del(id)
        self.replayRequests.del(id)
        pending.complete(Result[JsonNode, AgentChatError].err(sent.error))
      if sent.error.code != "stale-permission":
        self.disconnect(sent.error.message)

  proc request(self: AcpProvider, methodName: string, params: JsonNode,
      timed = true, onSent: proc() {.gcsafe, raises: [].} = nil,
      allowed: proc(): bool {.gcsafe, raises: [].} = nil, replay: AcpReplay = nil):
      Future[Result[JsonNode, AgentChatError]] {.async: (raises: []).} =
    # A client never sends requests for a subagent session; only session/cancel is allowed,
    # and that is a notification.
    if self.children.hasKey(params.stringField("sessionId")):
      return acpError[JsonNode]("restricted", "Subagent sessions are read-only.")
    inc self.nextId
    let id = self.nextId
    let generation = self.generation
    let pending = newFuture[Result[JsonNode, AgentChatError]]()
    self.pending[id] = pending
    if params.stringField("sessionId").len > 0:
      self.requestSessions[id] = params.stringField("sessionId")
    if timed:
      self.requestTimings[id] = AcpRequestTiming()
    if replay != nil:
      self.replayRequests[id] = replay
    let request = %*{"jsonrpc": "2.0", "id": id, "method": methodName, "params": params}
    try:
      asyncSpawn self.writeRequest(request, id, pending, generation, onSent, allowed)
      if timed:
        asyncSpawn self.expireRequest(id, pending, generation)
      return await pending
    except CancelledError:
      self.retireRequestForms(id)
      self.pending.del(id)
      self.sentRequests.del(id)
      self.requestSessions.del(id)
      self.requestTimings.del(id)
      let replay = self.replayRequests.getOrDefault(id)
      if replay != nil and replay.replaySent:
        replay.replayAbandoned = true
        self.abandonedReplays[id] = replay
      self.replayRequests.del(id)
      return acpError[JsonNode]("cancelled", "Copilot ACP request was cancelled.")
    except CatchableError:
      if generation == self.generation:
        self.disconnect()
      return acpError[JsonNode]("disconnected", "Copilot ACP transport failed.")

  proc initializeConnection(self: AcpProvider):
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
      let capabilities = %*{"elicitation": {"form": {}},
        "session": {"configOptions": {"boolean": {}}}, "subagents": {}}
      let init = await self.request("initialize", %*{
        "protocolVersion": 1, "clientCapabilities": capabilities,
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
      let steering = value{"_meta", "steering", "supported"}
      self.supportsSteering = steering != nil and steering.kind == JBool and steering.getBool()
      let image = value{"agentCapabilities", "promptCapabilities", "image"}
      self.attachmentPolicy = ChatAttachmentPolicy(
        allowImages: image != nil and image.kind == JBool and image.getBool(),
        allowFiles: true) # resource_link is always allowed by the protocol
      self.initialized = true
    return Result[void, AgentChatError].ok()

  proc ensureInitialized(self: AcpProvider):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    if not self.available:
      return acpError[void]("disconnected", "Copilot ACP provider is shut down.")
    if self.initializing == nil:
      self.initializing = self.initializeConnection()
    let initializing = self.initializing
    try:
      let initialized = await initializing
      if self.initializing == initializing:
        self.initializing = nil
      return initialized
    except CancelledError:
      return acpError[void]("cancelled", "Copilot ACP initialization was cancelled.")
    except CatchableError as e:
      self.disconnect("Copilot ACP initialization failed: " & e.msg)
      return acpError[void]("disconnected", "Copilot ACP initialization failed: " & e.msg)

  proc listAcpSessions(provider: AgentChatProvider, cursor: string,
      limit: int): Future[Result[AgentChatSessionPage, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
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
    let initialized = await self.ensureInitialized()
    if initialized.isErr:
      return Result[AgentChatSession, AgentChatError].err(initialized.error)
    inc self.creatingSessions
    defer:
      dec self.creatingSessions
      if self.creatingSessions == 0:
        self.earlyCommands.clear()
        self.earlySettings.clear()
    let response = await self.request("session/new", %*{
      "cwd": location, "mcpServers": []})
    if response.isErr:
      return Result[AgentChatSession, AgentChatError].err(response.error)
    let id = response.value.stringField("sessionId")
    if id.len == 0 or self.snapshots.hasKey(id) or not validConfigOptions(response.value):
      return acpError[AgentChatSession]("invalid-response",
        "ACP returned an invalid or duplicate session ID.")
    let created = AcpReplay(sessionId: id, location: location, planIndex: -1,
      status: "Connected to Copilot ACP.", activity: ChatActivityIdle,
      toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
    created.applyModels(response.value)
    if self.earlySettings.hasKey(id):
      for update in self.earlySettings[id]:
        let applied = created.applyReplay(update)
        if applied.isErr:
          return Result[AgentChatSession, AgentChatError].err(applied.error)
      self.earlySettings.del(id)
    if self.earlyCommands.hasKey(id):
      created.commands = self.earlyCommands[id]
      self.earlyCommands.del(id)
    self.snapshots[id] = created
    return Result[AgentChatSession, AgentChatError].ok(
      AgentChatSession(id: id, title: id, location: location))

  proc loadAcpSessionImpl(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[AgentChatSnapshot, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if session.sessionId.len == 0 or session.location.len == 0 or not session.location.isAbsolute:
      return acpError[AgentChatSnapshot]("invalid-session", "ACP session requires an ID and absolute working directory.")
    let child = self.children.getOrDefault(session.sessionId)
    if child != nil:
      var snapshot = child.currentSnapshot()
      snapshot.parentTitle = self.sessionLabel(child.parentId)
      return Result[AgentChatSnapshot, AgentChatError].ok(snapshot)
    if subagentSeparator in session.sessionId:
      return acpError[AgentChatSnapshot]("unsupported",
        "Subagent transcripts are only available while the parent session is live.")
    if self.available and self.initialized and not self.needsRestore and self.aliveImpl(self) and
        self.snapshots.hasKey(session.sessionId):
      let state = self.snapshots[session.sessionId]
      if state.location != session.location:
        return acpError[AgentChatSnapshot]("invalid-session", "ACP session location changed.")
      return Result[AgentChatSnapshot, AgentChatError].ok(state.currentSnapshot())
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
    if self.replays.hasKey(key):
      return acpError[AgentChatSnapshot]("load-pending",
        "An earlier ACP session load has not finished.")
    let replay = AcpReplay(sessionId: session.sessionId, location: session.location, planIndex: -1,
      status: "Connected to Copilot ACP.",
      toolIndices: initTable[string, int](), toolStates: initTable[string, JsonNode]())
    self.replays[key] = replay
    defer:
      if not replay.replayAbandoned and self.replays.getOrDefault(key) == replay:
        self.replays.del(key)
    let response = await self.request("session/load", %*{
      "sessionId": session.sessionId, "cwd": session.location, "mcpServers": []}, replay = replay)
    if response.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(response.error)
    self.rescanSubagents(replay)
    return Result[AgentChatSnapshot, AgentChatError].ok(replay.currentSnapshot())

  proc loadAcpSession(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[AgentChatSnapshot, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if self.loads.hasKey(session.sessionId):
      let replay = self.replays.getOrDefault(session.sessionId)
      if replay != nil and replay.location != session.location:
        return acpError[AgentChatSnapshot]("invalid-session", "ACP session location changed.")
      try:
        let loaded = await self.loads[session.sessionId]
        if loaded.isOk and self.snapshots.hasKey(session.sessionId) and
            self.snapshots[session.sessionId].location != session.location:
          return acpError[AgentChatSnapshot]("invalid-session", "ACP session location changed.")
        return loaded
      except CancelledError:
        return acpError[AgentChatSnapshot]("cancelled", "ACP session load was cancelled.")
      except CatchableError as e:
        return acpError[AgentChatSnapshot]("disconnected", "ACP session load failed: " & e.msg)
    let loading = loadAcpSessionImpl(provider, session)
    self.loads[session.sessionId] = loading
    try:
      return await loading
    except CancelledError:
      return acpError[AgentChatSnapshot]("cancelled", "ACP session load was cancelled.")
    except CatchableError as e:
      return acpError[AgentChatSnapshot]("disconnected", "ACP session load failed: " & e.msg)
    finally:
      if self.loads.getOrDefault(session.sessionId) == loading:
        self.loads.del(session.sessionId)

  proc steerAcpPrompt(self: AcpProvider, session: AgentChatSessionRef, state: AcpReplay,
      prompt: ChatPrompt): Future[Result[void, AgentChatError]] {.async: (raises: []).}

  proc sendAcpPrompt(provider: AgentChatProvider, session: AgentChatSessionRef,
      prompt: ChatPrompt): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    if session.sessionId.len == 0 or prompt.isEmpty:
      return acpError[void]("invalid-prompt", "A session and nonempty prompt are required.")
    if self.unsupportedAttachment(prompt):
      return acpError[void]("unsupported-attachment",
        "The agent does not accept the attached content.")
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Open and load the Copilot session before sending a prompt.")
    if state.sending and self.supportsSteering and state.turnStarted and
        not state.cancelling and not state.cancelRequested and not state.steering:
      return await self.steerAcpPrompt(session, state, prompt)
    if state.sending or state.cancelling or state.modelChanging or state.steering:
      return acpError[void]("prompt-pending", "A prompt is already running for this Copilot session.")
    state.sending = true
    state.cancelRequested = false
    let epoch = self.attachmentEpochs.getOrDefault(session.sessionId)
    try:
      if not self.initialized or not self.aliveImpl(self):
        self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
        return acpError[void]("disconnected", "Copilot ACP process exited before prompt submission.")
      if self.snapshots.getOrDefault(session.sessionId) != state or
          self.sessionAttachments.getOrDefault(session.sessionId) == 0 or
          self.attachmentEpochs.getOrDefault(session.sessionId) != epoch:
        return acpError[void]("disconnected", "Copilot session was detached before prompt submission.")
      if state.cancelRequested:
        return Result[void, AgentChatError].ok()
      let wireBlocks = promptBlocksJson(prompt)
      let response = await self.request("session/prompt", %*{
        "sessionId": session.sessionId, "prompt": wireBlocks},
        timed = false, onSent = proc() =
          state.turnStarted = true
          let id = "acp-replay-" & $state.messages.len
          state.messages.add ChatMessage(id: id, role: User, author: "You",
            blocks: localPromptBlocks(id, prompt, wireBlocks))
          state.lastChunkKind = ""
          state.planIndex = -1
          state.echoPrompt = promptText(prompt)
          state.echoText = ""
          state.echoKeys = echoKeys(wireBlocks)
          state.echoIndex = 0
          state.echoActive = true
          state.echoUpdates = @[]
          inc state.revision
          self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
            revision: state.revision, kind: ChatMessageInserted, message: state.messages[^1]))
          self.emitStatus(state, self.respondingStatus())
          self.emitActivity(state, ChatActivityActive),
        allowed = proc(): bool =
          not state.cancelRequested and self.snapshots.getOrDefault(session.sessionId) == state and
            self.sessionAttachments.getOrDefault(session.sessionId) > 0 and
            self.attachmentEpochs.getOrDefault(session.sessionId) == epoch)
      if response.isErr and response.error.code == "stale-permission":
        if state.cancelRequested:
          return Result[void, AgentChatError].ok()
        return acpError[void]("disconnected", "Copilot session was detached before prompt submission.")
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
      state.echoActive = false
      let buffered = move(state.echoUpdates)
      state.echoUpdates = @[]
      for item in buffered:
        let applied = self.handleUpdate(item, nil)
        if applied.isErr:
          self.disconnect(applied.error.message)
          return applied
      if not state.steering:
        let flushed = self.flushSteeringEcho(state)
        if flushed.isErr:
          self.disconnect(flushed.error.message)
          return flushed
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

  proc steerAcpPrompt(self: AcpProvider, session: AgentChatSessionRef, state: AcpReplay,
      prompt: ChatPrompt): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let flushed = self.flushSteeringEcho(state)
    if flushed.isErr:
      self.disconnect(flushed.error.message)
      return flushed
    state.steering = true
    var ownsSteering = true
    let epoch = self.attachmentEpochs.getOrDefault(session.sessionId)
    let cancelEpoch = state.cancelEpoch
    let generation = self.generation
    let wireBlocks = promptBlocksJson(prompt)
    let echo = AcpSteeringEcho(prompt: promptText(prompt), keys: echoKeys(wireBlocks))
    try:
      let response = await self.request("_session/steering", %*{
        "sessionId": session.sessionId, "prompt": wireBlocks,
        "_meta": {"steering": {"idleBehavior": "promptRequired"}}},
        onSent = proc() = state.steeringEcho = echo,
        allowed = proc(): bool =
          self.snapshots.getOrDefault(session.sessionId) == state and
            self.sessionAttachments.getOrDefault(session.sessionId) > 0 and
            self.attachmentEpochs.getOrDefault(session.sessionId) == epoch and
            state.cancelEpoch == cancelEpoch and not state.cancelRequested and
            state.sending and state.turnStarted)
      if generation != self.generation or self.snapshots.getOrDefault(session.sessionId) != state:
        return acpError[void]("disconnected", "ACP disconnected while steering.")
      if response.isErr and response.error.code != "stale-permission":
        if state.steeringEcho == echo:
          let restored = self.flushSteeringEcho(state)
          if restored.isErr:
            self.disconnect(restored.error.message)
            return restored
        if response.error.code == "timeout":
          return acpError[void]("timeout", "Steering timed out; the agent may have received the message.")
        return Result[void, AgentChatError].err(response.error)
      let outcome = if response.isOk: response.value.stringField("outcome") else: "promptRequired"
      if outcome in ["injected", "startedNewTurn"]:
        let id = "acp-replay-" & $state.messages.len
        state.messages.add ChatMessage(id: id, role: User, author: "You",
          blocks: localPromptBlocks(id, prompt, wireBlocks))
        state.lastChunkKind = ""
        inc state.revision
        self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
          revision: state.revision, kind: ChatMessageInserted, message: state.messages[^1],
          beforeMessageId: state.firstVisiblePermission()))
        echo.confirmed = true
        if echo.matched and state.steeringEcho == echo:
          state.steeringEcho = nil
        if not state.sending and state.steeringEcho == echo:
          let restored = self.flushSteeringEcho(state)
          if restored.isErr:
            self.disconnect(restored.error.message)
            return restored
        if outcome == "startedNewTurn":
          return acpError[void]("untracked-turn",
            "The agent started an untracked turn instead of steering; its completion cannot be observed.")
        return Result[void, AgentChatError].ok()
      if outcome != "promptRequired" or
          (response.isOk and response.value.stringField("reason") != "noRunningTurn"):
        if state.steeringEcho == echo:
          let restored = self.flushSteeringEcho(state)
          if restored.isErr:
            self.disconnect(restored.error.message)
            return restored
        return acpError[void]("invalid-response", "ACP returned an invalid steering response.")
      if state.steeringEcho == echo:
        let restored = self.flushSteeringEcho(state)
        if restored.isErr:
          self.disconnect(restored.error.message)
          return restored
      let deadline = epochTime() + self.timeoutSeconds
      while state.sending or state.cancelling:
        if generation != self.generation or self.snapshots.getOrDefault(session.sessionId) != state:
          return acpError[void]("disconnected", "ACP disconnected while steering.")
        if state.cancelEpoch != cancelEpoch:
          return acpError[void]("cancelled", "The turn was cancelled before steering could be sent.")
        if epochTime() >= deadline:
          return acpError[void]("prompt-pending", "The previous ACP turn has not finished.")
        await sleepAsync(10)
      if state.cancelEpoch != cancelEpoch:
        return acpError[void]("cancelled", "The turn was cancelled before steering could be sent.")
      if self.attachmentEpochs.getOrDefault(session.sessionId) != epoch or
          self.sessionAttachments.getOrDefault(session.sessionId) == 0:
        return acpError[void]("disconnected", "The session was detached before steering could be sent.")
      state.steering = false
      ownsSteering = false
      return await sendAcpPrompt(self, session, prompt)
    except CancelledError:
      return acpError[void]("cancelled", "Steering was cancelled.")
    finally:
      if ownsSteering:
        state.steering = false

  proc cancelAcpTurn(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or not self.initialized or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    let child = self.children.getOrDefault(session.sessionId)
    if child != nil:
      if not child.canCancel or child.location != session.location:
        return acpError[void]("unsupported", "The agent does not allow cancelling this subagent.")
      let sent = await self.sendMessage(%*{"jsonrpc": "2.0", "method": "session/cancel",
        "params": {"sessionId": session.sessionId}})
      if sent.isErr:
        self.disconnect(sent.error.message)
        return sent
      # Pending requests of the cancelled session are answered as cancelled.
      return await self.cancelPermissions(child)
    let state = self.snapshots.getOrDefault(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    if not state.sending:
      return acpError[void]("no-active-turn", "There is no active Copilot turn to cancel.")
    if state.cancelRequested:
      return Result[void, AgentChatError].ok()
    inc state.cancelEpoch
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

  proc formResponse(permission: AcpPermission, response: ChatInteractionResponse):
      Result[JsonNode, AgentChatError] =
    let content = permission.message.blocks[0]
    if response.choiceId.len > 0 or response.freeform.len > 0 or
        (response.rejected and response.cancelled) or
        ((response.rejected or response.cancelled) and response.formValues != nil):
      return acpError[JsonNode]("invalid-response", "Invalid ACP form response.")
    if response.rejected:
      return Result[JsonNode, AgentChatError].ok(
        %*{"jsonrpc": "2.0", "id": permission.requestId, "result": {"action": "decline"}})
    if response.cancelled:
      return Result[JsonNode, AgentChatError].ok(
        %*{"jsonrpc": "2.0", "id": permission.requestId, "result": {"action": "cancel"}})
    if response.formValues == nil or validateChatForm(content.formFields, response.formValues).len > 0:
      return acpError[JsonNode]("invalid-response", "The ACP form values are invalid.")
    Result[JsonNode, AgentChatError].ok(%*{"jsonrpc": "2.0", "id": permission.requestId,
      "result": {"action": "accept", "content": response.formValues}})

  proc respondAcpConnectionForm(provider: AgentChatProvider, messageId, blockId: string,
      response: ChatInteractionResponse): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    var interaction: AcpPermission
    for candidate in self.permissions.values:
      if candidate.originRequestId != 0 and candidate.message.id == messageId and
          candidate.message.blocks[0].id == blockId:
        interaction = candidate
        break
    if interaction == nil:
      return acpError[void]("unknown-interaction", "The ACP form is no longer pending.")
    let reply = formResponse(interaction, response)
    if reply.isErr:
      return Result[void, AgentChatError].err(reply.error)
    if interaction.responding or interaction.cancelled:
      return acpError[void]("interaction-pending", "A response to this form is already being sent.")
    interaction.responding = true
    try:
      let sent = await self.sendMessage(reply.value, allowed = proc(): bool =
        not interaction.cancelled and self.permissions.getOrDefault(interaction.key) == interaction and
          self.pending.hasKey(interaction.originRequestId))
      if sent.isErr:
        if sent.error.code == "stale-permission":
          return acpError[void]("cancelled", sent.error.message)
        self.disconnect(sent.error.message)
        return sent
      self.removePermission(interaction)
      return Result[void, AgentChatError].ok()
    finally:
      interaction.responding = false

  proc respondAcpPermission(provider: AgentChatProvider, session: AgentChatSessionRef,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    if not self.available or not self.initialized or self.needsRestore:
      return acpError[void]("disconnected", "Copilot ACP is disconnected.")
    let state = self.interactionState(session.sessionId)
    if state == nil or state.location != session.location or
        not self.isAttached(session.sessionId):
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    var permission: AcpPermission
    for candidate in state.permissions:
      if candidate.message.id == messageId and candidate.message.blocks[0].id == blockId:
        permission = candidate
        break
    if permission == nil or state.cancelRequested:
      return acpError[void]("unknown-permission", "This Copilot permission request is no longer pending.")
    let content = permission.message.blocks[0]
    var reply: JsonNode
    var rememberedKey: JsonNode
    if content.isForm:
      let form = formResponse(permission, response)
      if form.isErr:
        return Result[void, AgentChatError].err(form.error)
      reply = form.value
    else:
      if response.cancelled or response.rejected or response.freeform.len > 0 or
          response.formValues != nil or response.choiceId.len == 0:
        return acpError[void]("invalid-response", "Choose one of the offered Copilot permission options.")
      var valid = false
      for choice in content.choices:
        if choice.id == response.choiceId:
          valid = true
          break
      if not valid:
        return acpError[void]("invalid-response", "Choose one of the offered Copilot permission options.")
      var optionId = response.choiceId
      if permission.localChoices.hasKey(optionId):
        let local = permission.localChoices[optionId]
        optionId = local.optionId
        rememberedKey = local.key
      reply = permissionResult(permission.requestId, optionId)
    if permission.responding:
      return acpError[void]("permission-pending", "A response to this permission request is already being sent.")
    permission.responding = true
    try:
      let sent = await self.sendMessage(reply,
        allowed = proc(): bool =
          not state.cancelRequested and not permission.cancelled and
            (not content.isForm or self.isAttached(session.sessionId)) and
            self.permissions.getOrDefault(permission.key) == permission)
      if sent.isErr:
        if sent.error.code == "stale-permission":
          return acpError[void]("cancelled", sent.error.message)
        self.disconnect(sent.error.message)
        return sent
      let owner = if permission.sessionState != nil: permission.sessionState else: state
      if not permission.automatic and rememberedKey != nil and
          rememberedKey notin owner.allowedPermissions:
        owner.allowedPermissions.add rememberedKey.copy()
      if permission.automatic:
        self.permissionToastImpl(self, "Automatically allowed: " & permission.summary)
      self.removePermission(permission)
      return Result[void, AgentChatError].ok()
    finally:
      permission.responding = false

  proc setAcpConfigOption(provider: AgentChatProvider, session: AgentChatSessionRef,
      configId, value: string): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    let state = self.interactionState(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "ACP session is not attached.")
    var valid = false
    var booleanOption = false
    var currentValue = ""
    for config in state.usage.configOptions:
      if config.id == configId and config.kind in ["select", "boolean"]:
        booleanOption = config.kind == "boolean"
        currentValue = config.currentValue
        for choice in config.choices:
          if choice.value == value:
            valid = true
            break
    if not valid:
      return acpError[void]("invalid-option", "Choose an advertised config option and value.")
    if currentValue == value:
      return Result[void, AgentChatError].ok()
    if state.modelChanging:
      return acpError[void]("prompt-pending", "ACP session is busy.")
    if not self.initialized or not self.aliveImpl(self):
      self.disconnect("ACP process exited. Reopen the session to reconnect.")
      return acpError[void]("disconnected", "ACP process exited.")
    state.modelChanging = true
    defer: state.modelChanging = false
    var params = %*{"sessionId": session.sessionId, "configId": configId}
    if booleanOption:
      params["type"] = %"boolean"
      params["value"] = %(value == "true")
    else:
      params["value"] = %value
    let response = await self.request("session/set_config_option", params,
      allowed = proc(): bool =
        self.snapshots.getOrDefault(session.sessionId) == state and
          self.sessionAttachments.getOrDefault(session.sessionId) > 0)
    if response.isErr:
      return Result[void, AgentChatError].err(response.error)
    if self.snapshots.getOrDefault(session.sessionId) != state:
      return acpError[void]("disconnected", "ACP disconnected while changing the option.")
    if response.value.kind != JObject or response.value{"configOptions"} == nil or
        response.value["configOptions"].kind != JArray or not validConfigOptions(response.value):
      return acpError[void]("invalid-response", "ACP returned invalid config options.")
    let oldUsage = state.usage
    state.applyModels(response.value)
    if state.usage != oldUsage:
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
        revision: state.revision, kind: ChatUsageUpdated, usage: state.usage))
    Result[void, AgentChatError].ok()

  proc setAcpMode(provider: AgentChatProvider, session: AgentChatSessionRef,
      modeId: string): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    let state = self.interactionState(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "ACP session is not attached.")
    for config in state.usage.configOptions:
      if config.category == "mode" or config.id == "mode":
        return await setAcpConfigOption(provider, session, config.id, modeId)
    if state.usage.hasConfigOptions:
      return acpError[void]("unsupported", "The agent did not advertise a mode config option.")
    var valid = false
    for mode in state.usage.modes:
      if mode.value == modeId:
        valid = true
        break
    if not valid:
      return acpError[void]("invalid-mode", "Choose an advertised mode.")
    if state.modelChanging:
      return acpError[void]("prompt-pending", "ACP session is busy.")
    if not self.initialized or not self.aliveImpl(self):
      self.disconnect("ACP process exited. Reopen the session to reconnect.")
      return acpError[void]("disconnected", "ACP process exited.")
    state.modelChanging = true
    defer: state.modelChanging = false
    let previousMode = state.usage.currentMode
    let modeGeneration = state.modeGeneration
    if state.usage.currentMode == modeId:
      return Result[void, AgentChatError].ok()
    let response = await self.request("session/set_mode", %*{
      "sessionId": session.sessionId, "modeId": modeId},
      allowed = proc(): bool =
        self.snapshots.getOrDefault(session.sessionId) == state and
          self.sessionAttachments.getOrDefault(session.sessionId) > 0)
    if response.isErr:
      return Result[void, AgentChatError].err(response.error)
    if self.snapshots.getOrDefault(session.sessionId) != state:
      return acpError[void]("disconnected", "ACP disconnected while changing the mode.")
    if response.value.kind != JObject:
      return acpError[void]("invalid-response", "ACP returned an invalid mode response.")
    if state.modeGeneration == modeGeneration and previousMode != modeId:
      state.usage.currentMode = modeId
      inc state.revision
      self.publishUpdate(AgentChatUpdate(sessionId: session.sessionId,
        revision: state.revision, kind: ChatUsageUpdated, usage: state.usage))
    Result[void, AgentChatError].ok()

  proc setAcpModel(provider: AgentChatProvider, session: AgentChatSessionRef,
      modelId: string): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let self = AcpProvider(provider)
    let state = self.interactionState(session.sessionId)
    if state == nil or state.location != session.location or
        self.sessionAttachments.getOrDefault(session.sessionId) == 0:
      return acpError[void]("invalid-session", "Copilot session is not attached.")
    if state.modelConfigId.len > 0:
      return await setAcpConfigOption(provider, session, state.modelConfigId, modelId)
    var known = false
    for option in state.usage.models:
      if option.id == modelId:
        known = true
        break
    if not known:
      return acpError[void]("invalid-model", "Choose one of the offered Copilot models.")
    if state.sending or state.cancelling or state.modelChanging:
      return acpError[void]("prompt-pending", "Copilot session is busy.")
    state.modelChanging = true
    defer: state.modelChanging = false
    if not self.initialized or not self.aliveImpl(self):
      self.disconnect("Copilot ACP process exited. Reopen the session to reconnect.")
      return acpError[void]("disconnected", "Copilot ACP process exited.")
    let response = await self.request("session/set_model", %*{"sessionId": session.sessionId,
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

  proc cancelDetachedForms(self: AcpProvider, forms: seq[AcpPermission])
      {.async: (raises: []).} =
    let generation = self.generation
    for form in forms:
      let cancelled = await self.cancelInteraction(form, claimed = true)
      if cancelled.isErr:
        if generation == self.generation:
          self.disconnect(cancelled.error.message)
        return

  proc detachAcp(provider: AgentChatProvider, session: AgentChatSessionRef) =
    let self = AcpProvider(provider)
    self.attachments = max(0, self.attachments - 1)
    let count = self.sessionAttachments.getOrDefault(session.sessionId)
    if count > 0:
      if count == 1:
        self.sessionAttachments.del(session.sessionId)
        self.attachmentEpochs.mgetOrPut(session.sessionId, 0).inc
        let state = self.snapshots.getOrDefault(session.sessionId)
        if state != nil:
          var forms: seq[AcpPermission]
          for item in state.permissions:
            if item.message.blocks[0].isForm and not item.cancelled:
              item.cancelled = true
              forms.add item
          if forms.len > 0:
            asyncSpawn self.cancelDetachedForms(forms)
      else:
        self.sessionAttachments[session.sessionId] = count - 1
    if self.attachments == 0:
      self.needsRestore = false

  proc shutdownAcp(provider: AgentChatProvider) =
    provider.available = false
    AcpProvider(provider).disconnect()

  proc newAcpProvider(config: AcpProviderConfig): AcpProvider =
    AcpProvider(instanceId: config.instanceId, source: config.source,
      available: true, capabilities: {ListSessions, CreateSession, LoadSession, SendPrompt, CancelTurn, RespondToInteraction, SetModel, SetConfigOption, SetMode},
      command: config.command, args: config.args, requiresStart: true, autoStart: config.autoStart,
      isStartedImpl: proc(provider: AgentChatProvider): bool = AcpProvider(provider).initialized,
      timeoutSeconds: 30,
      startImpl: startProcess, aliveImpl: processAlive, closeImpl: closeProcess,
      permissionToastImpl: proc(self: AcpProvider, message: string) =
        getServiceChecked(ToastService).showToast(self.source, message, "info"),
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
          prompt: ChatPrompt): AgentChatFuture[void] =
        sendAcpPrompt(provider, session, prompt),
      cancelTurnImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef): AgentChatFuture[void] =
        cancelAcpTurn(provider, session),
      respondToInteractionImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
        respondAcpPermission(provider, session, messageId, blockId, response),
      respondToConnectionInteractionImpl: proc(provider: AgentChatProvider,
          messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
        respondAcpConnectionForm(provider, messageId, blockId, response),
      setModelImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          modelId: string): AgentChatFuture[void] =
        setAcpModel(provider, session, modelId),
      setConfigOptionImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          configId, value: string): AgentChatFuture[void] =
        setAcpConfigOption(provider, session, configId, value),
      setModeImpl: proc(provider: AgentChatProvider, session: AgentChatSessionRef,
          modeId: string): AgentChatFuture[void] =
        setAcpMode(provider, session, modeId),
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
