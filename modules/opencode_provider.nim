#use agent_chat chat_history
import std/[json, os, strutils, tables, uri]
from std/times import epochTime
import results
import agent_chat, chat_history
import misc/custom_async

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}

type
  OpenCodeProvider = ref object of AgentChatProvider
    baseUrl: string
    bearerToken: string
    username: string
    password: string
    servicePassword: string
    discoverService: bool
    serviceFile: string
    readServiceImpl: proc(path: string): Result[string, AgentChatError]
      {.gcsafe, raises: [].}
    getJsonImpl: proc(provider: OpenCodeProvider, url: string):
      Future[Result[string, AgentChatError]].Raising([]) {.gcsafe, raises: [].}
    postJsonImpl: proc(provider: OpenCodeProvider, url, body: string):
      Future[Result[string, AgentChatError]].Raising([]) {.gcsafe, raises: [].}
    sessions: Table[string, OpenCodeSession]

  OpenCodeSession = ref object
    session: AgentChatSessionRef
    attachedViews: int
    messages: seq[ChatMessage]
    revision: uint64
    refresh: AgentChatFuture[AgentChatSnapshot]
    nextPoll: float
    sending: bool
    status: string
    activity: ChatActivity
    activityEpoch: uint64
    permissions: seq[ChatMessage]
    permissionEpoch: uint64
    responding: Table[string, bool]

  OpenCodeServiceRegistration = object
    baseUrl: string
    password: string
    version: string
    pid: BiggestInt

  OpenCodeHistoryPage = object
    messages: seq[ChatMessage]
    nextCursor: string

const permissionMessagePrefix = "opencode-permission:"

proc openCodeError[T](code, message: string): Result[T, AgentChatError] =
  Result[T, AgentChatError].err(AgentChatError(code: code, message: message))

proc jsonString(node: JsonNode, key: string): string =
  if node != nil and node.kind == JObject and node.hasKey(key) and
      node[key].kind == JString:
    result = node[key].getStr()

proc parseOpenCodePermissions(body, sessionId: string):
    Result[seq[ChatMessage], AgentChatError] =
  try:
    let data = parseJson(body){"data"}
    if data == nil or data.kind != JArray:
      return openCodeError[seq[ChatMessage]]("invalid-response",
        "OpenCode returned invalid permission requests.")
    var messages: seq[ChatMessage]
    var seen = initTable[string, bool]()
    for request in data:
      let id = request.jsonString("id")
      let action = request.jsonString("action")
      let resources = request{"resources"}
      if id.len == 0 or action.len == 0 or
          request.jsonString("sessionID") != sessionId or
          resources == nil or resources.kind != JArray or seen.hasKey(id):
        return openCodeError[seq[ChatMessage]]("invalid-response",
          "OpenCode returned an invalid permission request.")
      seen[id] = true
      var details = "Action: " & action
      for resource in resources:
        if resource.kind != JString:
          return openCodeError[seq[ChatMessage]]("invalid-response",
            "OpenCode returned invalid permission resources.")
        details.add "\n" & resource.getStr()
      if request.jsonString("message").len > 0:
        details.add "\n" & request.jsonString("message")
      if request{"metadata"} != nil and request{"metadata"}.kind == JObject and
          request{"metadata"}.len > 0:
        details.add "\n" & request{"metadata"}.pretty()
      var choices = @[ChatInteractionChoice(id: "once", label: "Allow once")]
      if request{"save"} != nil:
        if request{"save"}.kind != JArray:
          return openCodeError[seq[ChatMessage]]("invalid-response",
            "OpenCode returned invalid saved permission resources.")
        var saved: seq[string]
        for resource in request{"save"}:
          if resource.kind != JString:
            return openCodeError[seq[ChatMessage]]("invalid-response",
              "OpenCode returned invalid saved permission resources.")
          saved.add resource.getStr()
        if saved.len > 0:
          details.add "\nAlways allow scope: " & saved.join(", ")
          choices.add ChatInteractionChoice(id: "always", label: "Always allow")
      messages.add ChatMessage(id: permissionMessagePrefix & id, role: System,
        author: "OpenCode", blocks: @[ChatBlock(id: id, kind: Interaction,
          title: "Tool permission: " & action, text: details, overlay: true,
          choices: choices, allowReject: true)])
    Result[seq[ChatMessage], AgentChatError].ok(messages)
  except CatchableError:
    openCodeError[seq[ChatMessage]]("invalid-json",
      "OpenCode returned invalid permission JSON.")

proc encodePathPart(value: string): string =
  encodeUrl(value, usePlus = false)

proc timestamp(node: JsonNode, key: string): float64 =
  if node != nil and node.kind == JObject:
    let value = node{key}
    if value != nil and value.kind in {JInt, JFloat}:
      return value.getFloat() / 1000.0

proc parseOpenCodeSessions*(body: string): Result[AgentChatSessionPage,
    AgentChatError] =
  var root: JsonNode
  try:
    root = parseJson(body)
  except CatchableError:
    return openCodeError[AgentChatSessionPage]("invalid-json",
      "OpenCode returned invalid session JSON.")

  if root.kind != JObject or not root.hasKey("data") or
      root["data"].kind != JArray:
    return openCodeError[AgentChatSessionPage]("invalid-response",
      "OpenCode session response did not contain a data array.")

  var page: AgentChatSessionPage
  for item in root["data"]:
    let id = item.jsonString("id")
    if id.len == 0:
      return openCodeError[AgentChatSessionPage]("invalid-response",
        "OpenCode returned a session without an ID.")
    let title = item.jsonString("title")
    let directory = item{"location"}.jsonString("directory")
    let projectId = item.jsonString("projectID")
    page.sessions.add AgentChatSession(
      id: id,
      title: if title.len > 0: title else: id,
      status: "OpenCode",
      location: directory,
      context: projectId,
      updatedAt: item{"time"}.timestamp("updated"))

  if root.hasKey("cursor") and root["cursor"].kind == JObject:
    page.nextCursor = root["cursor"].jsonString("next")
  Result[AgentChatSessionPage, AgentChatError].ok(page)

proc appendTextBlock(message: var ChatMessage, id, text: string) =
  if text.len > 0:
    message.blocks.add ChatBlock(id: id, kind: Text, text: text)

proc toolBlock(part: JsonNode, messageId: string, index: int): ChatBlock =
  let toolName = part.jsonString("name")
  let state = if part.kind == JObject and part.hasKey("state"): part["state"] else: nil
  let status = state.jsonString("status")
  let stateTitle = state.jsonString("title")
  result.id = part.jsonString("id")
  if result.id.len == 0:
    result.id = messageId & "-part-" & $index
  result.kind = Output
  result.isThinking = true
  if stateTitle.len > 0:
    result.title = stateTitle
  elif toolName.len > 0:
    result.title = toolName
  result.stepStatus = case status
    of "pending", "running", "in_progress": StepPending
    of "completed": StepCompleted
    of "error", "failed": StepFailed
    else: StepUnknown
  result.startedAt = timestamp(state{"time"}, "start")
  result.finishedAt = timestamp(state{"time"}, "end")

  var details: seq[string]
  if state != nil and state.kind == JObject and state.hasKey("input") and
      state["input"].kind != JNull:
    details.add "Input:\n" & state["input"].pretty()
  if state != nil:
    if state.kind == JObject and state.hasKey("content") and
        state["content"].kind == JArray:
      for content in state["content"]:
        let text = content.jsonString("text")
        if text.len > 0:
          details.add text
    if state.kind == JObject and state.hasKey("error"):
      details.add "Error:\n" & state["error"].pretty()
  result.text = details.join("\n\n")

proc parseOpenCodeHistoryPage(body: string): Result[OpenCodeHistoryPage,
    AgentChatError] =
  var root: JsonNode
  try:
    root = parseJson(body)
  except CatchableError:
    return openCodeError[OpenCodeHistoryPage]("invalid-json",
      "OpenCode returned invalid message JSON.")

  if root.kind != JObject or not root.hasKey("data") or
      root["data"].kind != JArray:
    return openCodeError[OpenCodeHistoryPage]("invalid-response",
      "OpenCode history response did not contain a data array.")

  var messages: seq[ChatMessage]
  for entry in root["data"]:
    let id = entry.jsonString("id")
    if id.len == 0:
      return openCodeError[OpenCodeHistoryPage]("invalid-response",
        "OpenCode returned a message without an ID.")
    let role = entry.jsonString("type")
    if role.len == 0:
      return openCodeError[OpenCodeHistoryPage]("invalid-response",
        "OpenCode returned a message without a type.")
    if role == "idle":
      continue
    var message = ChatMessage(id: id,
      role: if role == "user": User elif role == "assistant": Assistant else: System,
      author: if role == "user": "You" else: "OpenCode")
    case role
    of "user", "system", "synthetic":
      message.appendTextBlock(id & "-text", entry.jsonString("text"))
    of "assistant":
      if not entry.hasKey("content") or entry["content"].kind != JArray:
        return openCodeError[OpenCodeHistoryPage]("invalid-response",
          "OpenCode assistant message did not contain a content array.")
      for index in 0 ..< entry["content"].len:
        let part = entry["content"][index]
        if part.kind != JObject:
          continue
        case part.jsonString("type")
        of "text":
          message.appendTextBlock(id & "-part-" & $index,
            part.jsonString("text"))
        of "reasoning":
          let text = part.jsonString("text")
          if text.len > 0:
            message.blocks.add ChatBlock(id: id & "-part-" & $index,
              kind: Output, title: "Thinking", text: text, isThinking: true,
              startedAt: timestamp(part{"time"}, "start"),
              finishedAt: timestamp(part{"time"}, "end"))
        of "tool":
          message.blocks.add toolBlock(part, id, index)
        else:
          discard
    else:
      message.blocks.add ChatBlock(id: id & "-event", kind: Output,
        title: "OpenCode event", text: role)
    messages.add message
  Result[OpenCodeHistoryPage, AgentChatError].ok(OpenCodeHistoryPage(
    messages: messages, nextCursor: root{"cursor"}.jsonString("next")))

proc normalizeOpenCodeUrl(value: string): Result[string, AgentChatError] =
  let candidate = value.strip()
  try:
    let parsed = parseUri(candidate)
    if parsed.scheme.toLowerAscii() notin ["http", "https"] or
        parsed.hostname.len == 0 or parsed.username.len > 0 or
        parsed.password.len > 0 or parsed.query.len > 0 or
        parsed.anchor.len > 0:
      return openCodeError[string]("invalid-url",
        "NEV_OPENCODE_URL must be an HTTP(S) server URL without credentials, query, or fragment.")
    var normalized = candidate
    while normalized.endsWith("/"):
      normalized.setLen(normalized.len - 1)
    Result[string, AgentChatError].ok(normalized)
  except CatchableError:
    openCodeError[string]("invalid-url",
      "NEV_OPENCODE_URL is not a valid server URL.")

proc parseOpenCodeService(body: string):
    Result[OpenCodeServiceRegistration, AgentChatError] =
  try:
    let node = parseJson(body)
    let base = normalizeOpenCodeUrl(node.jsonString("url"))
    if base.isErr or node{"pid"} == nil or node{"pid"}.kind != JInt or
        node{"pid"}.getBiggestInt() <= 0 or
        (node{"password"} != nil and node{"password"}.kind != JString):
      return openCodeError[OpenCodeServiceRegistration]("invalid-service",
        "OpenCode service registration is invalid.")
    let url = parseUri(base.value)
    if url.hostname.toLowerAscii() notin ["127.0.0.1", "localhost", "::1"] or
        url.path.len > 0:
      return openCodeError[OpenCodeServiceRegistration]("invalid-service",
        "OpenCode service registration must reference a local loopback server.")
    return Result[OpenCodeServiceRegistration, AgentChatError].ok(
      OpenCodeServiceRegistration(baseUrl: base.value,
        password: node.jsonString("password"), version: node.jsonString("version"),
        pid: node{"pid"}.getBiggestInt()))
  except CatchableError:
    return openCodeError[OpenCodeServiceRegistration]("invalid-service",
      "OpenCode service registration could not be parsed.")

proc validateOpenCodeServiceInfo(registration: OpenCodeServiceRegistration,
    body: string): Result[void, AgentChatError] =
  try:
    let info = parseJson(body)
    if info{"pid"} == nil or info{"pid"}.kind != JInt or
        info{"pid"}.getBiggestInt() != registration.pid or
        info.jsonString("version").len == 0 or
        (registration.version.len > 0 and
          info.jsonString("version") != registration.version):
      return openCodeError[void]("service-mismatch",
        "OpenCode server identity does not match its service registration.")
    return Result[void, AgentChatError].ok()
  except CatchableError:
    return openCodeError[void]("invalid-service-info",
      "OpenCode returned invalid service information.")

proc validateOpenCodePrompt(body, sessionId: string): Result[void, AgentChatError] =
  try:
    let data = parseJson(body){"data"}
    if data.jsonString("id").len == 0 or data.jsonString("type") != "user" or
        data.jsonString("sessionID") != sessionId:
      return openCodeError[void]("invalid-response",
        "OpenCode returned an invalid prompt receipt. Check history before retrying.")
    Result[void, AgentChatError].ok()
  except CatchableError:
    openCodeError[void]("invalid-json",
      "OpenCode returned invalid prompt JSON. Check history before retrying.")

proc parseOpenCodeActivity(body, sessionId: string): Result[ChatActivity, AgentChatError] =
  try:
    let data = parseJson(body){"data"}
    if data == nil or data.kind != JObject:
      return openCodeError[ChatActivity]("invalid-response",
        "OpenCode returned invalid session activity.")
    if not data.hasKey(sessionId):
      return Result[ChatActivity, AgentChatError].ok(ChatActivityIdle)
    if data[sessionId].jsonString("type") != "running":
      return openCodeError[ChatActivity]("invalid-response",
        "OpenCode returned invalid session activity.")
    Result[ChatActivity, AgentChatError].ok(ChatActivityActive)
  except CatchableError:
    openCodeError[ChatActivity]("invalid-json",
      "OpenCode returned invalid session activity JSON.")

when implModule and not defined(emscripten) and defined(nevOpencodeProvider):
  import std/[base64, os]
  when defined(windows) and defined(clang):
    {.passC: "-DBR_MSC=0".}
  import chronos/apps/http/httpclient
  import misc/custom_logger

  logCategory "opencode-provider"

  var gOpenCodeProvider: AgentChatProvider

  proc requestHeaders(provider: OpenCodeProvider): seq[HttpHeaderTuple] =
    result.add ("Accept", "application/json")
    if provider.bearerToken.len > 0:
      result.add ("Authorization", "Bearer " & provider.bearerToken)
    elif provider.password.len > 0:
      let username = if provider.username.len > 0: provider.username else: "opencode"
      result.add ("Authorization", "Basic " & encode(username & ":" & provider.password))
    elif provider.servicePassword.len > 0:
      result.add ("Authorization", "Basic " & encode("opencode:" & provider.servicePassword))

  proc requestJson(provider: OpenCodeProvider, url, body: string, post: bool):
      Future[Result[string, AgentChatError]] {.async: (raises: []).} =
    let session = HttpSessionRef.new(maxRedirections = 0)
    var request: HttpClientRequestRef
    var response: HttpClientResponseRef
    try:
      var headers = provider.requestHeaders()
      if post:
        headers.add ("Content-Type", "application/json")
      let requestResult = if post:
        HttpClientRequestRef.post(session, url, headers = headers, body = body)
      else:
        HttpClientRequestRef.get(session, url, headers = headers)
      if requestResult.isErr():
        return Result[string, AgentChatError].err(AgentChatError(
          code: "http-request", message: "Could not create an OpenCode request."))
      request = requestResult.get()
      response = await request.send().wait(30.seconds)
      let status = response.status
      if status < 200 or status >= 300:
        return Result[string, AgentChatError].err(AgentChatError(
          code: "http-status",
          message: "OpenCode returned HTTP " & $status & "."))
      const maxBodySize = 16 * 1024 * 1024
      let data = await response.getBodyBytes(maxBodySize + 1).wait(30.seconds)
      if data.len > maxBodySize:
        return Result[string, AgentChatError].err(AgentChatError(
          code: "response-too-large", message: "OpenCode response exceeded 16 MiB."))
      var body = newString(data.len)
      if data.len > 0:
        copyMem(body[0].addr, data[0].unsafeAddr, data.len)
      return Result[string, AgentChatError].ok(body)
    except CancelledError:
      return openCodeError[string]("cancelled", "OpenCode request was cancelled.")
    except HttpError, AsyncTimeoutError, ValueError:
      return Result[string, AgentChatError].err(AgentChatError(
        code: "http-error", message: if post:
          "OpenCode request failed or timed out; it may have been accepted. Refresh before retrying."
        else:
          "OpenCode GET request failed or timed out."))
    finally:
      if response != nil:
        await noCancel(response.closeWait())
      if request != nil:
        await noCancel(request.closeWait())
      await noCancel(session.closeWait())

  proc getJson(provider: OpenCodeProvider, url: string):
      Future[Result[string, AgentChatError]] {.async: (raises: []).} =
    return await provider.requestJson(url, "", false)

  proc postJson(provider: OpenCodeProvider, url, body: string):
      Future[Result[string, AgentChatError]] {.async: (raises: []).} =
    return await provider.requestJson(url, body, true)

  proc readOpenCodeService(path: string): Result[string, AgentChatError] =
    try:
      Result[string, AgentChatError].ok(readFile(path))
    except IOError, OSError:
      openCodeError[string]("service-unavailable",
        "OpenCode service registration is unavailable. Start OpenCode or set NEV_OPENCODE_URL.")

  proc openCodeServiceFile(stateHome, home: string): string =
    let stateDir = if stateHome.len > 0: stateHome else: home / ".local" / "state"
    stateDir / "opencode" / "service.json"

  proc resolveOpenCodeEndpoint(provider: OpenCodeProvider, refresh: bool):
      Future[Result[string, AgentChatError]] {.async: (raises: []).} =
    if not provider.discoverService or (not refresh and provider.baseUrl.len > 0):
      return normalizeOpenCodeUrl(provider.baseUrl)
    let body = provider.readServiceImpl(provider.serviceFile)
    if body.isErr:
      return Result[string, AgentChatError].err(body.error)
    let parsed = parseOpenCodeService(body.value)
    if parsed.isErr:
      return Result[string, AgentChatError].err(parsed.error)
    let registration = parsed.value
    let candidate = OpenCodeProvider(baseUrl: registration.baseUrl,
      bearerToken: provider.bearerToken, username: provider.username,
      password: provider.password, servicePassword: registration.password)
    let response = await provider.getJsonImpl(candidate, candidate.baseUrl & "/api/info")
    if response.isErr:
      return Result[string, AgentChatError].err(response.error)
    let validated = validateOpenCodeServiceInfo(registration, response.value)
    if validated.isErr:
      return Result[string, AgentChatError].err(validated.error)
    provider.baseUrl = registration.baseUrl
    provider.servicePassword = registration.password
    return Result[string, AgentChatError].ok(provider.baseUrl)

  proc openCodeListSessions(provider: AgentChatProvider, cursor: string, limit: int):
      Future[Result[AgentChatSessionPage, AgentChatError]]
      {.async: (raises: []).} =
    let openCode = provider.OpenCodeProvider
    let base = await openCode.resolveOpenCodeEndpoint(refresh = cursor.len == 0)
    if base.isErr:
      return Result[AgentChatSessionPage, AgentChatError].err(base.error)
    let pageLimit = max(1, min(limit, 100))
    var url = base.value & "/api/session?limit=" & $pageLimit
    if cursor.len > 0:
      url.add "&cursor=" & encodePathPart(cursor)
    else:
      url.add "&order=desc"
    let response = await openCode.getJsonImpl(openCode, url)
    if response.isErr:
      return Result[AgentChatSessionPage, AgentChatError].err(response.error)
    return parseOpenCodeSessions(response.value)

  proc openCodeCreateSession(provider: AgentChatProvider, location: string):
      Future[Result[AgentChatSession, AgentChatError]] {.async: (raises: []).} =
    if location.len == 0 or not location.isAbsolute:
      return openCodeError[AgentChatSession]("invalid-location",
        "OpenCode requires an absolute working directory.")
    if not provider.available:
      return openCodeError[AgentChatSession]("disconnected", "OpenCode provider was disconnected.")
    let openCode = provider.OpenCodeProvider
    let base = await openCode.resolveOpenCodeEndpoint(false)
    if base.isErr:
      return Result[AgentChatSession, AgentChatError].err(base.error)
    if not provider.available:
      return openCodeError[AgentChatSession]("disconnected", "OpenCode provider was disconnected.")
    let response = await openCode.postJsonImpl(openCode, base.value & "/api/session",
      $(%*{"location": {"directory": location}}))
    if response.isErr:
      return Result[AgentChatSession, AgentChatError].err(response.error)
    try:
      let data = parseJson(response.value){"data"}
      let id = data.jsonString("id")
      let directory = data{"location"}.jsonString("directory")
      if id.len == 0 or directory.len == 0 or not directory.isAbsolute:
        return openCodeError[AgentChatSession]("invalid-response",
          "OpenCode returned an invalid created session; refresh before retrying.")
      let title = data.jsonString("title")
      return Result[AgentChatSession, AgentChatError].ok(AgentChatSession(
        id: id, title: if title.len > 0: title else: id, status: "OpenCode",
        location: directory, context: data.jsonString("projectID")))
    except CatchableError:
      return openCodeError[AgentChatSession]("invalid-json",
        "OpenCode returned invalid session JSON; refresh before retrying.")

  proc fetchOpenCodeSession(provider: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[AgentChatSnapshot, AgentChatError]]
      {.async: (raises: []).} =
    let openCode = provider.OpenCodeProvider
    let base = await openCode.resolveOpenCodeEndpoint(refresh = false)
    if base.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(base.error)
    if session.sessionId.len == 0:
      return openCodeError[AgentChatSnapshot]("invalid-session",
        "OpenCode session ID cannot be empty.")

    var messages: seq[ChatMessage]
    var seenMessages = initTable[string, bool]()
    var cursor = ""
    var seenCursors = initTable[string, bool]()
    while true:
      var url = base.value & "/api/session/" &
        encodePathPart(session.sessionId) & "/message?limit=100"
      if cursor.len > 0:
        url.add "&cursor=" & encodePathPart(cursor)
      else:
        url.add "&order=asc"
      if not provider.available:
        return openCodeError[AgentChatSnapshot]("disconnected",
          "OpenCode provider was disconnected.")
      let response = await openCode.getJsonImpl(openCode, url)
      if response.isErr:
        return Result[AgentChatSnapshot, AgentChatError].err(response.error)
      let page = parseOpenCodeHistoryPage(response.value)
      if page.isErr:
        return Result[AgentChatSnapshot, AgentChatError].err(page.error)
      for message in page.value.messages:
        if seenMessages.hasKey(message.id):
          return openCodeError[AgentChatSnapshot]("invalid-response",
            "OpenCode returned duplicate message IDs.")
        seenMessages[message.id] = true
        messages.add message
      cursor = page.value.nextCursor
      if cursor.len == 0:
        break
      if seenCursors.hasKey(cursor):
        return openCodeError[AgentChatSnapshot]("pagination-loop",
          "OpenCode returned a repeated history cursor.")
      seenCursors[cursor] = true
    return Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(messages: messages, revision: 0))

  proc sessionState(provider: OpenCodeProvider,
      session: AgentChatSessionRef): OpenCodeSession =
    result = provider.sessions.getOrDefault(session.sessionId)
    if result == nil:
      result = OpenCodeSession(session: session)
      provider.sessions[session.sessionId] = result

  proc emit(provider: OpenCodeProvider, state: OpenCodeSession,
      update: sink AgentChatUpdate) =
    inc state.revision
    update.sessionId = state.session.sessionId
    update.revision = state.revision
    provider.publishUpdate(update)

  proc publishStatus(provider: OpenCodeProvider, state: OpenCodeSession,
      status: string) =
    if status != state.status:
      state.status = status
      provider.emit(state, AgentChatUpdate(kind: ChatStatusUpdated, status: status))

  proc publishActivity(provider: OpenCodeProvider, state: OpenCodeSession,
      activity: ChatActivity) =
    if activity != state.activity:
      state.activity = activity
      provider.emit(state, AgentChatUpdate(kind: ChatActivityUpdated, activity: activity))

  proc sameOpenCodeMessage(a, b: ChatMessage): bool =
    # Compare the fields populated by the OpenCode history mapper, not UI resources.
    if a.id != b.id or a.role != b.role or a.author != b.author or
        a.blocks.len != b.blocks.len:
      return false
    for index in 0 ..< a.blocks.len:
      let x = a.blocks[index]
      let y = b.blocks[index]
      if x.id != y.id or x.kind != y.kind or x.text != y.text or x.title != y.title or
          x.isThinking != y.isThinking or
          x.stepStatus != y.stepStatus or x.startedAt != y.startedAt or
          x.finishedAt != y.finishedAt or
          x.overlay != y.overlay or x.choices != y.choices or
          x.allowReject != y.allowReject:
        return false
    true

  proc syncHistory(provider: OpenCodeProvider, state: OpenCodeSession,
      messages: seq[ChatMessage]) =
    var current = state.messages
    var wanted = initTable[string, bool]()
    for message in messages:
      wanted[message.id] = true
    for index in countdown(current.high, 0):
      if not wanted.hasKey(current[index].id):
        let id = current[index].id
        current.delete(index)
        provider.emit(state, AgentChatUpdate(kind: ChatMessageRemoved, messageId: id))
    for index, message in messages:
      if index < current.len and current[index].id == message.id:
        if not sameOpenCodeMessage(current[index], message):
          current[index] = message
          provider.emit(state, AgentChatUpdate(kind: ChatMessageUpdated,
            messageId: message.id, message: message))
      else:
        for oldIndex in index ..< current.len:
          if current[oldIndex].id == message.id:
            current.delete(oldIndex)
            provider.emit(state, AgentChatUpdate(kind: ChatMessageRemoved,
              messageId: message.id))
            break
        let before = if index < current.len: current[index].id else: ""
        current.insert(message, index)
        provider.emit(state, AgentChatUpdate(kind: ChatMessageInserted,
          message: message, beforeMessageId: before))
    state.messages = messages

  proc refreshOpenCodeSession(provider: OpenCodeProvider, state: OpenCodeSession):
      Future[Result[AgentChatSnapshot, AgentChatError]] {.async: (raises: []).} =
    let snapshot = await fetchOpenCodeSession(provider, state.session)
    if not provider.available or
        provider.sessions.getOrDefault(state.session.sessionId) != state:
      return openCodeError[AgentChatSnapshot]("disconnected",
        "OpenCode session was detached.")
    state.nextPoll = epochTime() + 1.0
    if snapshot.isErr:
      provider.publishActivity(state, ChatActivityUnknown)
      provider.publishStatus(state, "History refresh failed: " & snapshot.error.message)
      return snapshot
    let base = normalizeOpenCodeUrl(provider.baseUrl)
    if base.isErr:
      return Result[AgentChatSnapshot, AgentChatError].err(base.error)
    let permissionEpoch = state.permissionEpoch
    let permissionResponse = await provider.getJsonImpl(provider, base.value &
      "/api/session/" & encodePathPart(state.session.sessionId) & "/permission")
    if not provider.available or
        provider.sessions.getOrDefault(state.session.sessionId) != state:
      return openCodeError[AgentChatSnapshot]("disconnected",
        "OpenCode session was detached.")
    var permissionError = ""
    if permissionEpoch == state.permissionEpoch:
      if permissionResponse.isErr:
        permissionError = permissionResponse.error.message
      else:
        let permissions = parseOpenCodePermissions(permissionResponse.value,
          state.session.sessionId)
        if permissions.isErr:
          permissionError = permissions.error.message
        else:
          state.permissions = permissions.value
    var messages = snapshot.value.messages
    for permission in state.permissions:
      for message in messages:
        if message.id == permission.id:
          return openCodeError[AgentChatSnapshot]("invalid-response",
            "OpenCode returned conflicting message and permission IDs.")
      messages.add permission
    provider.syncHistory(state, messages)
    let epoch = state.activityEpoch
    let activityResponse = await provider.getJsonImpl(provider,
      base.value & "/api/session/active")
    if not provider.available or
        provider.sessions.getOrDefault(state.session.sessionId) != state:
      return openCodeError[AgentChatSnapshot]("disconnected",
        "OpenCode session was detached.")
    if epoch == state.activityEpoch:
      var activityError = ""
      if activityResponse.isErr:
        provider.publishActivity(state, ChatActivityUnknown)
        activityError = activityResponse.error.message
      else:
        let activity = parseOpenCodeActivity(activityResponse.value, state.session.sessionId)
        if activity.isErr:
          provider.publishActivity(state, ChatActivityUnknown)
          activityError = activity.error.message
        else:
          provider.publishActivity(state, activity.value)
      var errors: seq[string]
      if permissionError.len > 0:
        errors.add "Permission refresh failed: " & permissionError
      if activityError.len > 0:
        errors.add "Activity refresh failed: " & activityError
      provider.publishStatus(state, errors.join(" "))
    elif permissionError.len > 0:
      provider.publishStatus(state, "Permission refresh failed: " & permissionError)
    return Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(messages: state.messages, revision: state.revision,
        activity: state.activity, status: state.status))

  proc openCodeLoadSession(provider: AgentChatProvider,
      session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
    let openCode = provider.OpenCodeProvider
    let state = openCode.sessionState(session)
    if state.refresh == nil or state.refresh.finished():
      state.refresh = openCode.refreshOpenCodeSession(state)
    state.refresh

  proc openCodeSendPrompt(provider: AgentChatProvider, session: AgentChatSessionRef,
      typedPrompt: ChatPrompt): Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let openCode = provider.OpenCodeProvider
    if typedPrompt.hasAttachments:
      return openCodeError[void]("unsupported-attachment",
        "OpenCode does not accept attachments.")
    let prompt = typedPrompt.plainText
    if not provider.available:
      return openCodeError[void]("disconnected", "OpenCode provider was disconnected.")
    if session.sessionId.len == 0 or prompt.strip().len == 0:
      return openCodeError[void]("invalid-prompt",
        "OpenCode requires a session ID and nonempty prompt.")
    let state = openCode.sessionState(session)
    if state.sending:
      return openCodeError[void]("prompt-pending",
        "An OpenCode prompt submission is already pending for this session.")
    state.sending = true
    try:
      let base = await openCode.resolveOpenCodeEndpoint(refresh = false)
      if base.isErr:
        return Result[void, AgentChatError].err(base.error)
      if not provider.available or
          openCode.sessions.getOrDefault(session.sessionId) != state:
        return openCodeError[void]("disconnected",
          "OpenCode session was detached before prompt submission.")
      let response = await openCode.postJsonImpl(openCode, base.value &
        "/api/session/" & encodePathPart(session.sessionId) & "/prompt",
        $(%*{"text": prompt}))
      if response.isErr:
        return Result[void, AgentChatError].err(response.error)
      let receipt = validateOpenCodePrompt(response.value, session.sessionId)
      if receipt.isErr:
        return receipt
      if provider.available and
          openCode.sessions.getOrDefault(session.sessionId) == state:
        inc state.activityEpoch
        openCode.publishActivity(state, ChatActivityUnknown)
        openCode.publishStatus(state, "Prompt queued; watching for updates.")
        state.nextPoll = 0
      return Result[void, AgentChatError].ok()
    finally:
      state.sending = false

  proc openCodeRespond(provider: AgentChatProvider, session: AgentChatSessionRef,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[Result[void, AgentChatError]] {.async: (raises: []).} =
    let openCode = provider.OpenCodeProvider
    let state = openCode.sessions.getOrDefault(session.sessionId)
    if not provider.available or state == nil:
      return openCodeError[void]("disconnected", "OpenCode session is not attached.")
    var permission: ChatMessage
    for item in state.permissions:
      if item.id == messageId and item.blocks.len == 1 and item.blocks[0].id == blockId:
        permission = item
        break
    if permission.id.len == 0:
      return openCodeError[void]("unknown-permission",
        "This OpenCode permission request is no longer pending.")
    var decision = ""
    if response.rejected and not response.cancelled and
        response.choiceId.len == 0 and response.freeform.len == 0:
      decision = "reject"
    elif not response.rejected and not response.cancelled and response.freeform.len == 0:
      for choice in permission.blocks[0].choices:
        if response.choiceId == choice.id:
          decision = choice.id
          break
    if decision.len == 0:
      return openCodeError[void]("invalid-response",
        "Invalid OpenCode permission decision.")
    if state.responding.getOrDefault(blockId):
      return openCodeError[void]("permission-pending",
        "A response to this permission request is already pending.")
    state.responding[blockId] = true
    inc state.permissionEpoch
    try:
      let base = await openCode.resolveOpenCodeEndpoint(refresh = false)
      if base.isErr:
        return Result[void, AgentChatError].err(base.error)
      if not provider.available or openCode.sessions.getOrDefault(session.sessionId) != state:
        return openCodeError[void]("disconnected", "OpenCode session was detached.")
      let reply = await openCode.postJsonImpl(openCode, base.value &
        "/api/session/" & encodePathPart(session.sessionId) & "/permission/" &
        encodePathPart(blockId) & "/reply", $(%*{"decision": decision}))
      if reply.isErr:
        state.nextPoll = 0
        return Result[void, AgentChatError].err(reply.error)
      if provider.available and openCode.sessions.getOrDefault(session.sessionId) == state:
        inc state.permissionEpoch
        var permissions: seq[ChatMessage]
        for item in state.permissions:
          if item.id != messageId:
            permissions.add item
        state.permissions = permissions
        var messages: seq[ChatMessage]
        for item in state.messages:
          if item.id != messageId:
            messages.add item
        openCode.syncHistory(state, messages)
        state.nextPoll = 0
      return Result[void, AgentChatError].ok()
    finally:
      state.responding.del(blockId)

  proc attachOpenCodeSession(provider: AgentChatProvider, session: AgentChatSessionRef) =
    inc provider.OpenCodeProvider.sessionState(session).attachedViews

  proc detachOpenCodeSession(provider: AgentChatProvider, session: AgentChatSessionRef) =
    let openCode = provider.OpenCodeProvider
    let state = openCode.sessions.getOrDefault(session.sessionId)
    if state == nil:
      return
    state.attachedViews = max(0, state.attachedViews - 1)
    if state.attachedViews == 0:
      openCode.sessions.del(session.sessionId)
      if state.refresh != nil and not state.refresh.finished():
        state.refresh.cancelSoon()

  proc tickOpenCode(provider: AgentChatProvider) =
    let openCode = provider.OpenCodeProvider
    # Publishing updates can synchronously detach views and change the session table.
    var states: seq[OpenCodeSession]
    for state in openCode.sessions.values:
      states.add state
    for state in states:
      if provider.available and state.attachedViews > 0 and
          epochTime() >= state.nextPoll and
          (state.refresh == nil or state.refresh.finished()):
        discard openCodeLoadSession(provider, state.session)

  proc shutdownOpenCode(provider: AgentChatProvider) =
    let openCode = provider.OpenCodeProvider
    provider.available = false
    let states = move(openCode.sessions)
    openCode.sessions = initTable[string, OpenCodeSession]()
    for state in states.values:
      if state.refresh != nil and not state.refresh.finished():
        state.refresh.cancelSoon()

  proc newOpenCodeProvider(baseUrl = "", bearerToken = "", username = "",
      password = "", serviceFile = ""): OpenCodeProvider =
    OpenCodeProvider(
      instanceId: "opencode-http",
      source: "OpenCode",
      available: true,
      capabilities: {ListSessions, CreateSession, LoadSession, SendPrompt, RespondToInteraction},
      baseUrl: baseUrl,
      bearerToken: bearerToken,
      username: username,
      password: password,
      discoverService: baseUrl.len == 0,
      serviceFile: if baseUrl.len == 0 and serviceFile.len == 0:
        openCodeServiceFile(getEnv("XDG_STATE_HOME"), getHomeDir())
      else:
        serviceFile,
      readServiceImpl: readOpenCodeService,
      listSessionsImpl: proc(provider: AgentChatProvider, cursor: string,
          limit: int): AgentChatFuture[AgentChatSessionPage] =
        openCodeListSessions(provider, cursor, limit),
      createSessionImpl: proc(provider: AgentChatProvider,
          location: string): AgentChatFuture[AgentChatSession] =
        openCodeCreateSession(provider, location),
      loadSessionImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
        openCodeLoadSession(provider, session),
      sendPromptImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef, prompt: ChatPrompt): AgentChatFuture[void] =
        openCodeSendPrompt(provider, session, prompt),
      respondToInteractionImpl: proc(provider: AgentChatProvider,
          session: AgentChatSessionRef, messageId, blockId: string,
          response: ChatInteractionResponse): AgentChatFuture[void] =
        openCodeRespond(provider, session, messageId, blockId, response),
      attachSessionImpl: attachOpenCodeSession,
      detachSessionImpl: detachOpenCodeSession,
      tickImpl: tickOpenCode,
      shutdownImpl: shutdownOpenCode,
      getJsonImpl: getJson,
      postJsonImpl: postJson)

  proc init_module_opencode_provider*() {.cdecl, exportc, dynlib.} =
    let provider = newOpenCodeProvider(
      getEnv("NEV_OPENCODE_URL"),
      getEnv("NEV_OPENCODE_TOKEN"),
      getEnv("OPENCODE_SERVER_USERNAME"),
      getEnv("OPENCODE_SERVER_PASSWORD"))
    if not provider.registerProvider():
      log lvlError, "Failed to register the OpenCode provider"
      return
    {.cast(gcsafe).}:
      gOpenCodeProvider = provider

  proc shutdown_module_opencode_provider*() {.cdecl, exportc, dynlib.} =
    {.cast(gcsafe).}:
      if gOpenCodeProvider != nil:
        gOpenCodeProvider.available = false
        discard gOpenCodeProvider.instanceId.unregisterProvider()
        gOpenCodeProvider = nil
