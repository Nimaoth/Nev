discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib --path:modules $options $file"
"""

include ../../modules/agent_chat_acp
import std/[base64, sequtils, tempfiles, unittest]
import misc/event

const onePixelPng = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

if paramCount() > 0 and paramStr(1) in [
    "--fake-acp-peer", "--fake-acp-live-peer", "--fake-acp-prompt-peer",
    "--fake-acp-interaction-peer"]:
  let live = paramStr(1) != "--fake-acp-peer"
  let promptPeer = paramStr(1) == "--fake-acp-prompt-peer"
  let interactionPeer = paramStr(1) == "--fake-acp-interaction-peer"
  var promptId: JsonNode
  var cancelled = false
  while true:
    var line: string
    if not stdin.readLine(line):
      break
    let request = parseJson(line)
    if interactionPeer and not request.hasKey("method"):
      if promptId != nil:
        echo $(%*{"jsonrpc": "2.0", "id": promptId,
          "result": {"stopReason": if cancelled: "cancelled" else: "end_turn"}})
        stdout.flushFile()
        promptId = nil
      continue
    let methodName = request["method"].getStr()
    if interactionPeer and methodName == "session/cancel":
      cancelled = true
      continue
    if interactionPeer and methodName == "session/prompt":
      promptId = request["id"]
      echo $(%*{"jsonrpc": "2.0", "id": "permission", "method": "session/request_permission",
        "params": {"sessionId": "process-session", "toolCall": {"toolCallId": "tool",
        "title": "Fake operation", "kind": "execute", "rawInput": {"command": "fake"}},
        "options": [{"optionId": "yes", "name": "Allow once", "kind": "allow_once"},
          {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
      stdout.flushFile()
      continue
    if promptPeer and methodName == "session/prompt":
      echo $(%*{"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": "process-session", "update": {"sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": "fake answer"}}}})
      echo $(%*{"jsonrpc": "2.0", "id": request["id"], "result": {"stopReason": "end_turn"}})
      stdout.flushFile()
      continue
    let payload = case methodName
      of "initialize":
        %*{"protocolVersion": 1, "agentCapabilities": {
          "loadSession": live, "sessionCapabilities": {"list": {}}}}
      of "session/load": %*{}
      else: %*{"sessions": [{"sessionId": "process-session", "cwd": getCurrentDir()}]}
    echo $(%*{"jsonrpc": "2.0", "id": request["id"], "result": payload})
    if live and not promptPeer and not interactionPeer and methodName == "session/load":
      echo $(%*{"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": "process-session", "update": {"sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": "streamed"}}}})
    stdout.flushFile()
  quit(0)

type FakeConnection = ref object of Connection
  replies: seq[string]
  sent: seq[string]
  pending: Future[string]
  reads: int
  blockNext: bool
  blocked: Future[void]
  closedInput: bool
  permissionToasts: seq[string]

method send(self: FakeConnection, data: string): Future[void] =
  if self.closedInput:
    return nil
  self.sent.add data
  if self.blockNext:
    self.blockNext = false
    self.blocked = newFuture[void]()
    return self.blocked
  doneFuture()

method recvLine(self: FakeConnection): Future[string] =
  inc self.reads
  if self.replies.len == 0:
    self.pending = newFuture[string]()
    return self.pending
  let line = self.replies[0]
  self.replies.delete(0)
  toFuture(line)

proc enqueue(self: FakeConnection, line: string) =
  if self.pending != nil and not self.pending.finished():
    let pending = self.pending
    self.pending = nil
    pending.complete(line)
  else:
    self.replies.add line

proc tick(provider: AcpProvider) =
  provider.tickImpl(provider)
  try:
    waitFor sleepAsync(20)
  except CancelledError:
    raiseAssert("Test tick was cancelled")

proc fixture(replies: seq[string], config: AcpProviderConfig):
    tuple[provider: AcpProvider, peer: FakeConnection] =
  let peer = FakeConnection(replies: replies)
  let provider = newAcpProvider(config)
  provider.startImpl = proc(self: AcpProvider): Result[void, AgentChatError] =
    self.connection = peer
    Result[void, AgentChatError].ok()
  provider.aliveImpl = proc(self: AcpProvider): bool = true
  provider.closeImpl = proc(self: AcpProvider) = self.connection = nil
  provider.permissionToastImpl = proc(self: AcpProvider, message: string) =
    peer.permissionToasts.add message
  (provider, peer)

proc fixture(replies: seq[string]): tuple[provider: AcpProvider, peer: FakeConnection] =
  fixture(replies, AcpProviderConfig(instanceId: "fixture-acp",
    source: "Fixture ACP", command: "fixture"))

proc configuredAcpProvider(name, command: string, args: seq[string],
    autoStart: bool): jsonex.JsonNodeEx =
  result = jsonex.newJexObject()
  result.add("name", jsonex.newJexString(name))
  result.add("command", jsonex.newJexString(command))
  let argsNode = jsonex.newJexArray()
  for arg in args:
    argsNode.add(jsonex.newJexString(arg))
  result.add("args", argsNode)
  result.add("autoStart", jsonex.newJexBool(autoStart))

const initOk = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,
  "agentCapabilities":{"sessionCapabilities":{"list":{}}}}}"""
const initWithLoad = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,
  "agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{}}}}}"""
const initWithSteering = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,
  "agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{}}},
  "_meta":{"steering":{"supported":true}}}}"""

proc update(kind: string, fields: JsonNode, sessionId = "session"): string =
  fields["sessionUpdate"] = %kind
  $(%*{"jsonrpc": "2.0", "method": "session/update",
    "params": {"sessionId": sessionId, "update": fields}})

proc permissionRequest(id: JsonNode, sessionId = "session"): string =
  $(%*{"jsonrpc": "2.0", "id": id, "method": "session/request_permission",
    "params": {"sessionId": sessionId, "toolCall": {"toolCallId": "t",
      "title": "Run a command", "kind": "execute", "rawInput": {"command": "echo example"}},
      "options": [{"optionId": "allow", "name": "Allow this command", "kind": "allow_once"},
        {"optionId": "deny", "name": "Reject this command", "kind": "reject_once"},
        {"optionId": "always", "name": "Remember", "kind": "allow_always"}]}})

proc formRequest(id: JsonNode, sessionId = "session"): JsonNode =
  %*{"jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": {
    "mode": "form", "sessionId": sessionId, "message": "Choose a name",
    "requestedSchema": {"type": "object", "required": ["name"], "properties": {
      "name": {"type": "string", "minLength": 2},
      "includeTests": {"type": "boolean", "default": false}}}}}

proc requestForm(id: JsonNode, origin: int): JsonNode =
  let templateForm = formRequest(id)
  %*{"jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": {
    "mode": "form", "requestId": origin, "message": "Choose a name",
    "requestedSchema": templateForm["params"]["requestedSchema"]}}

when defined(windows):
  const firstCwd = "C:\\work"
  const secondCwd = "C:\\other"
else:
  const firstCwd = "/work"
  const secondCwd = "/other"

suite "ACP form schemas":
  test "parses typed fields, constraints, defaults and titled selections":
    let parsed = parseAcpForm(%*{"type": "object", "required": ["name", "choice"],
      "properties": {
        "name": {"type": "string", "minLength": 1, "maxLength": 10,
          "format": "custom", "default": "hello"},
        "count": {"type": "integer", "minimum": 1, "maximum": 10},
        "weight": {"type": "number", "default": 0.5},
        "enabled": {"type": "boolean", "default": false},
        "choice": {"type": "string", "oneOf": [
          {"const": "a", "title": "First", "description": "First option"},
          {"const": "b", "title": "Second"}]},
        "topics": {"type": "array", "minItems": 1, "maxItems": 2,
          "items": {"anyOf": [{"const": "x", "title": "X"}]}}
      }})
    require parsed.isOk
    let fields = parsed.value
    require fields.len == 6
    check fields[0].kind == FormText and fields[0].required
    check fields[0].defaultValue == %"hello"
    check fields[1].kind == FormInteger
    check fields[2].kind == FormNumber
    check fields[3].kind == FormBoolean and fields[3].defaultValue == %false
    check fields[4].kind == FormSelect and fields[4].choices[0].description == "First option"
    check fields[5].kind == FormMultiSelect and fields[5].minItems.get == 1
    check validateChatForm(fields, %*{"name": "a", "choice": "b",
      "enabled": false, "topics": ["x"]}).len == 0

  test "rejects malformed or unsafe schemas instead of accepting unsupported constraints":
    for schema in [
        %*{"type": "object", "properties": {"x": {"type": "string", "pattern": "(a+)+"}}},
        %*{"type": "object", "properties": {"x": {"type": "object"}}},
        %*{"type": "object", "properties": {"x": {"type": "string", "minLength": 2, "default": "a"}}},
        %*{"type": "object", "properties": {"x": {"type": "integer", "minimum": 9007199254740993'i64}}},
        %*{"type": "object", "required": ["missing"], "properties": {}},
        %*{"type": "object", "properties": {"x": {"type": "array",
          "items": {"type": "integer", "enum": [1]}}}}]:
      check parseAcpForm(schema).isErr

  test "handles schema defaults and nullable annotations":
    let empty = parseAcpForm(%*{})
    require empty.isOk
    check empty.value.len == 0
    let parsed = parseAcpForm(%*{"type": "object", "required": nil,
      "properties": {
        "choice": {"type": "string", "format": "future-format", "minLength": 2,
          "enum": ["x", "yes"], "oneOf": nil, "pattern": nil, "default": nil},
        "choices": {"type": "array", "items": {"type": "string", "enum": ["a", "b"]}},
        "optional": {"type": "boolean", "title": nil, "default": nil}
      }})
    require parsed.isOk
    check parsed.value[0].defaultValue == nil
    check validateChatForm(parsed.value, %*{"choice": "x"}).len == 1
    check validateChatForm(parsed.value, %*{"choice": "yes", "choices": ["b"]}).len == 0

suite "ACP session listing":
  when defined(windows):
    test "Windows batch shims resolve on PATH and exchange ACP messages":
      let directory = createTempDir("nev acp ", "")
      let base = directory / "nev-acp-test-shim"
      let script = base & ".cmd"
      let exe = base & ".exe"
      let oldPath = getEnv("PATH")
      defer:
        putEnv("PATH", oldPath)
        if fileExists(exe):
          removeFile(exe)
        removeFile(script)
        removeDir(directory)
      let init = $(%*{"jsonrpc": "2.0", "id": 1, "result": {
        "protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"list": {}}}}})
      let sessions = $(%*{"jsonrpc": "2.0", "id": 2, "result": {
        "sessions": [{"sessionId": "shim-session", "cwd": firstCwd}]}})
      writeFile(script, "@echo off\r\nset /p input=\r\necho " & init &
        "\r\nset /p input=\r\necho " & sessions & "\r\nset /p input=\r\n")
      putEnv("PATH", directory & $PathSep & oldPath)
      check resolveAcpCommand("nev-acp-test-shim").value == script
      let provider = newAcpProvider(AcpProviderConfig(instanceId: "shim",
        source: "Shim", command: "nev-acp-test-shim"))
      defer: provider.shutdownImpl(provider)
      let page = waitFor provider.listSessions("", 50)
      require page.isOk
      check page.value.sessions[0].id == "shim-session"
      writeFile(exe, "")
      check resolveAcpCommand("nev-acp-test-shim").value == exe
      check resolveAcpCommand(script).value == script

    test "Windows batch shims reject unsafe arguments":
      let provider = newAcpProvider(AcpProviderConfig(instanceId: "shim",
        source: "Shim", command: "missing-acp-shim.cmd", args: @["bad&argument"]))
      let started = provider.startImpl(provider)
      require started.isErr
      check started.error.code == "unsafe-argument"
      check provider.process == nil

  test "provider manager follows loaded and changed settings":
    let store = ConfigStore.new("runtime", "settings://runtime")
    let registered = new(seq[AcpProvider])
    let removed = new(seq[string])
    let starts = new(int)
    let manager = newAcpProviderManager(store,
      proc(provider: AcpProvider): bool =
        let peer = FakeConnection(replies: @[initOk])
        provider.startImpl = proc(self: AcpProvider): Result[void, AgentChatError] =
          {.cast(gcsafe).}:
            inc starts[]
          self.connection = peer
          Result[void, AgentChatError].ok()
        provider.aliveImpl = proc(self: AcpProvider): bool = true
        provider.closeImpl = proc(self: AcpProvider) = self.connection = nil
        {.cast(gcsafe).}:
          registered[].add provider
        true,
      proc(instanceId: string): bool =
        {.cast(gcsafe).}:
          removed[].add instanceId
          for i in countdown(registered[].high, 0):
            let provider = registered[][i]
            if provider.instanceId == instanceId:
              provider.shutdownImpl(provider)
              return true
        false)
    store.setSettings(jsonex.parseJsonex("""{
      "agent-chat.acp.providers": {
        "first": {"name": "First", "command": "first-agent"},
        "second": {"name": "Second", "command": "second-agent"}
      }
    }"""))
    check registered[].len == 0
    manager.start()
    require registered[].len == 2
    let first = registered[][0]
    let second = registered[][1]
    store.set("unrelated", true)
    store.set("agent-chat.acp.providers.first.autoStart", true)
    check starts[] == 0
    check registered[].len == 2
    check manager.providers[0] == first
    store.set("agent-chat.acp.providers.first.autoStart", false)
    check not first.initialized
    check starts[] == 0
    store.set("agent-chat.acp.providers.first.command", 123)
    check manager.providers[0] == first
    check first.available
    store.set("agent-chat.acp.providers.first.command", "new-agent")
    require registered[].len == 3
    check not first.available
    check second.available
    check removed[] == @["first"]
    check manager.providers[0] == second
    check manager.providers[1].command == "new-agent"
    store.set("agent-chat.acp.providers", jsonex.newJexObject())
    check manager.providers.len == 0
    check removed[].len == 3
    store.setSettings(jsonex.parseJsonex("""{
      "agent-chat.acp.providers": {"last": {"name": "Last", "command": "last"}}
    }"""))
    require manager.providers.len == 1
    let last = manager.providers[0]
    manager.shutdown()
    check not last.available
    check removed[][^1] == "last"
    store.setSettings(jsonex.parseJsonex("""{
      "agent-chat.acp.providers": {"later": {"name": "Later", "command": "later"}}
    }"""))
    check registered[].len == 4

  test "configured agents each support independent session creation":
    let entries = jsonex.newJexObject()
    entries.add("copilot", configuredAcpProvider("Copilot", "copilot",
      @["--acp", "--stdio"], false))
    entries.add("opencode", configuredAcpProvider("OpenCode", "opencode",
      @["acp"], true))
    let parsed = parseAcpProviderConfigs(entries)
    require parsed.isOk
    require parsed.value.len == 2
    check parsed.value[0].instanceId == "copilot"
    check parsed.value[0].args == @["--acp", "--stdio"]
    check not parsed.value[0].autoStart
    check parsed.value[1].instanceId == "opencode"
    check parsed.value[1].args == @["acp"]
    check parsed.value[1].autoStart
    for config in parsed.value:
      let (provider, peer) = fixture(@[initOk,
        """{"jsonrpc":"2.0","id":2,"result":{"sessionId":"new-session"}}"""], config)
      check CreateSession in provider.capabilities
      check peer.sent.len == 0
      let created = waitFor provider.createSession(firstCwd)
      require created.isOk
      check created.value.id == "new-session"
      check parseJson(peer.sent[0])["method"].getStr() == "initialize"
      check parseJson(peer.sent[^1])["method"].getStr() == "session/new"

  test "invalid provider configurations are rejected":
    check parseAcpProviderConfigs(jsonex.newJexArray()).isErr
    let invalid = jsonex.newJexObject()
    let entry = configuredAcpProvider("Agent", "agent", @[], false)
    invalid.add("agent", entry)
    entry.add("autoStart", jsonex.newJexString("yes"))
    check parseAcpProviderConfigs(invalid).isErr
    let emptyId = jsonex.newJexObject()
    emptyId.add("", configuredAcpProvider("Agent", "agent", @[], false))
    check parseAcpProviderConfigs(emptyId).isErr
    check parseAcpProviderConfigs(jsonex.newJexObject()).value.len == 0

  test "nested settings resolve to the ACP provider object":
    let entries = jsonex.newJexObject()
    entries.add("opencode", configuredAcpProvider("OpenCode", "opencode",
      @["acp"], false))
    let acp = jsonex.newJexObject()
    acp.add("providers", entries)
    let agentChat = jsonex.newJexObject()
    agentChat.add("+acp", acp)
    let settings = jsonex.newJexObject()
    settings.add("+agent-chat", agentChat)
    let store = ConfigStore.new("fixture", "settings://fixture", settings = settings)
    let configured = store.get("agent-chat.acp.providers", jsonex.JsonNodeEx, nil)
    let parsed = parseAcpProviderConfigs(configured)
    require parsed.isOk
    check parsed.value.len == 1
    check parsed.value[0].instanceId == "opencode"

  test "settings can extend providers and override a single field":
    let defaults = ConfigStore.new("defaults", "settings://defaults",
      settings = jsonex.parseJsonex(readFile(getCurrentDir() / "config" / "settings.json")))
    let overrides = jsonex.parseJsonex("""{
      "+agent-chat": {"+acp": {"+providers": {
        "+opencode-acp": {"autoStart": true},
        "other": {"name": "Other", "command": "other-agent", "args": ["acp"]}
      }}}
    }""")
    let store = ConfigStore.new("user", "settings://user", parent = defaults,
      settings = overrides)
    let parsed = parseAcpProviderConfigs(store.get("agent-chat.acp.providers", jsonex.JsonNodeEx, nil))
    require parsed.isOk
    require parsed.value.len == 3
    check parsed.value[0].instanceId == "copilot-acp"
    check parsed.value[1].instanceId == "opencode-acp"
    check parsed.value[1].command == "opencode"
    check parsed.value[1].autoStart
    check parsed.value[2].instanceId == "other"

  test "default settings configure Copilot and OpenCode ACP servers":
    let settings = ConfigStore.new("app-settings", "settings://app",
      settings = jsonex.parseJsonex(readFile(getCurrentDir() / "config" / "settings.json")))
    let configured = settings.get("agent-chat.acp.providers", jsonex.JsonNodeEx, nil)
    let parsed = parseAcpProviderConfigs(configured)
    require parsed.isOk
    require parsed.value.len == 2
    check parsed.value[0].instanceId == "copilot-acp"
    check parsed.value[0].args == @["--acp", "--stdio"]
    check parsed.value[1].instanceId == "opencode-acp"
    check parsed.value[1].args == @["acp"]

  test "session timestamps accept RFC3339 with and without fractional seconds":
    for updated in ["2026-12-08T17:42:00Z", "2026-12-08T18:42:00+01:00",
        "2026-12-08T17:42:00.1Z", "2026-12-08T17:42:00.123Z",
        "2026-12-08T17:42:00.123456789Z"]:
      let page = parseAcpSessions(%*{"sessions": [{
        "sessionId": "s1", "cwd": firstCwd, "updatedAt": updated}]})
      require page.isOk
      check page.value.sessions[0].updatedAt.int64 ==
        parseTime("2026-12-08T17:42:00Z", "yyyy-MM-dd'T'HH:mm:sszzz", utc()).toUnix
    let missing = parseAcpSessions(%*{"sessions": [{"sessionId": "s1", "cwd": firstCwd}]})
    require missing.isOk
    check missing.value.sessions[0].updatedAt == 0
    check parseAcpSessions(%*{"sessions": [{
      "sessionId": "s1", "cwd": firstCwd, "updatedAt": "not a time"}]}).isErr

  test "creates a session without reloading it":
    let (provider, peer) = fixture(@[initOk,
      """{"jsonrpc":"2.0","id":2,"result":{"sessionId":"new-session"}}"""])
    let invalid = waitFor agent_chat.createSession(provider, "relative")
    require invalid.isErr
    check peer.sent.len == 0
    let created = waitFor agent_chat.createSession(provider, firstCwd)
    require created.isOk
    check created.value.location == firstCwd
    require peer.sent.len == 2
    let request = parseJson(peer.sent[1])
    check request["method"].getStr == "session/new"
    check request["params"] == %*{"cwd": firstCwd, "mcpServers": []}
    let reference = AgentChatSessionRef(sessionId: "new-session", location: firstCwd)
    provider.attachSessionImpl(provider, reference)
    let snapshot = waitFor provider.loadSession(reference)
    require snapshot.isOk
    check snapshot.value.messages.len == 0
    check snapshot.value.activity == ChatActivityIdle
    check peer.sent.len == 2
    provider.detachSessionImpl(provider, reference)

  test "captures commands announced before the creation response":
    let (provider, _) = fixture(@[initOk,
      update("available_commands_update", %*{"availableCommands": [
        {"name": "plan", "description": "Plan work", "input": {"hint": "task"}}]}, "new-session"),
      """{"jsonrpc":"2.0","id":2,"result":{"sessionId":"new-session"}}"""])
    require waitFor(agent_chat.createSession(provider, firstCwd)).isOk
    let snapshot = waitFor provider.loadSession(
      AgentChatSessionRef(sessionId: "new-session", location: firstCwd))
    require snapshot.isOk
    check snapshot.value.commands == @[ChatCommand(name: "plan",
      description: "Plan work", inputHint: "task")]
    check snapshot.value.messages.len == 0

  test "rejects malformed creation responses":
    let (provider, _) = fixture(@[initOk,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let created = waitFor agent_chat.createSession(provider, firstCwd)
    require created.isErr
    check created.error.code == "invalid-response"

  test "negotiates before listing and passes opaque cursors":
    let response = %*{"jsonrpc": "2.0", "id": 2, "result": {
      "sessions": [{"sessionId": "s1", "cwd": firstCwd, "title": "First"},
        {"sessionId": "s2", "cwd": secondCwd}], "nextCursor": "opaque /+"}}
    let (provider, peer) = fixture(@[initOk, $response,
      """{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}"""])
    let page = waitFor(provider.listSessions("", 50))
    require page.isOk
    check page.value.sessions.len == 2
    check page.value.sessions[0].title == "First"
    check page.value.sessions[0].location == firstCwd
    check page.value.sessions[1].title == "s2"
    check page.value.nextCursor == "opaque /+"
    check waitFor(provider.listSessions(page.value.nextCursor, 50)).isOk
    check peer.sent.len == 3
    check parseJson(peer.sent[0])["method"].getStr() == "initialize"
    check parseJson(peer.sent[0])["params"]["protocolVersion"].getInt() == 1
    check parseJson(peer.sent[1])["method"].getStr() == "session/list"
    check parseJson(peer.sent[1])["params"].len == 0
    check parseJson(peer.sent[2])["params"]["cursor"].getStr() == "opaque /+"

  test "unsupported listing never sends session/list":
    let (provider, peer) = fixture(@[
      """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}"""])
    let page = waitFor(provider.listSessions("", 50))
    check page.isErr
    check page.error.code == "unsupported"
    check peer.sent.len == 1

  test "rejects invalid protocol and malformed list":
    let (provider, peer) = fixture(@[
      """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2}}"""])
    let page = waitFor(provider.listSessions("", 50))
    check page.isErr
    check page.error.code == "unsupported-version"
    check peer.sent.len == 1
    check parseAcpSessions(parseJson("""{"sessions":[{"sessionId":"a","cwd":"relative"}]}""")).isErr
    check parseAcpSessions(parseJson("""{"sessions":[],"nextCursor":42}""")).isErr

  test "reports authentication and answers unsupported inbound requests":
    let (provider, peer) = fixture(@[initOk,
      """{"jsonrpc":"2.0","id":"server","method":"fs/read_text_file","params":{}}""",
      """{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"login"}}"""])
    let page = waitFor(provider.listSessions("", 50))
    check page.isErr
    check page.error.code == "authentication-required"
    check peer.sent.len == 3
    check parseJson(peer.sent[2])["id"].getStr() == "server"
    check parseJson(peer.sent[2])["error"]["code"].getInt() == -32601

  test "invalid forms and unadvertised elicitation modes are rejected without blocking initialization":
    let (provider, peer) = fixture(@[
      """{"jsonrpc":"2.0","id":"form","method":"elicitation/create","params":{"requestId":1,"mode":"form"}}""",
      """{"jsonrpc":"2.0","id":9,"method":"elicitation/create","params":{"requestId":1,"mode":"url"}}""",
      initOk, """{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"""])
    let page = waitFor(provider.listSessions("", 50))
    require page.isOk
    provider.tick()
    require peer.sent.len == 4
    let initialization = parseJson(peer.sent[0])
    check initialization["params"]["clientCapabilities"]["elicitation"]["form"] == %*{}
    check not initialization["params"]["clientCapabilities"]["elicitation"].hasKey("url")
    var formSeen = false
    var urlSeen = false
    var listSeen = false
    for data in peer.sent[1..^1]:
      let wire = parseJson(data)
      if wire.stringField("method") == "session/list":
        listSeen = true
      elif wire["id"] == %"form":
        formSeen = true
        check wire["error"]["code"].getInt() == -32602
      elif wire["id"] == %9:
        urlSeen = true
        check wire["error"]["code"].getInt() == -32602
    check formSeen and urlSeen and listSeen
    provider.shutdownImpl(provider)

  test "malformed replies and process exit are visible":
    let (bad, _) = fixture(@[initOk, "not json"])
    check waitFor(bad.listSessions("", 50)).error.code == "invalid-json"
    let (dead, _) = fixture(@[])
    dead.aliveImpl = proc(self: AcpProvider): bool = false
    check waitFor(dead.listSessions("", 50)).error.code == "disconnected"

  test "timeout and shutdown release pending requests":
    let (provider, _) = fixture(@[])
    provider.timeoutSeconds = 0.02
    check waitFor(provider.listSessions("", 50)).error.code == "timeout"
    let (closing, _) = fixture(@[])
    let pending = closing.listSessions("", 50)
    closing.shutdownImpl(closing)
    check waitFor(pending).error.code == "disconnected"

  test "concurrent requests share one initialization barrier":
    let (provider, peer) = fixture(@[])
    let first = provider.listSessions("", 50)
    let second = provider.listSessions("next", 50)
    check peer.sent.len == 1
    check parseJson(peer.sent[0])["method"].getStr() == "initialize"
    peer.enqueue(initOk)
    provider.tick()
    require peer.sent.len == 3
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"sessions":[],"nextCursor":"after"}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}""")
    let firstResult = waitFor(first)
    let secondResult = waitFor(second)
    require firstResult.isOk
    require secondResult.isOk
    check firstResult.value.nextCursor == ""
    check secondResult.value.nextCursor == "after"
    provider.shutdownImpl(provider)

  test "stdio process lists and shuts down":
    let provider = newAcpProvider(AcpProviderConfig(instanceId: "fake-acp",
      source: "Fake ACP", command: getAppFilename(), args: @["--fake-acp-peer"]))
    let first = provider.listSessions("", 50)
    let second = provider.listSessions("", 50)
    let page = waitFor(first)
    require page.isOk
    require page.value.sessions.len == 1
    check page.value.sessions[0].id == "process-session"
    check page.value.sessions[0].location == getCurrentDir()
    check waitFor(second).isOk
    check waitFor(provider.loadSession(AgentChatSessionRef(
      sessionId: "process-session", location: getCurrentDir()))).error.code == "unsupported"
    check provider.process.isAlive
    provider.shutdownImpl(provider)
    check provider.process == nil

suite "ACP session config options":
  test "duplicate Copilot Auto values do not prevent loading or changing models":
    let options = %*[{"id": "model", "name": "Model", "category": "model",
      "type": "select", "currentValue": "auto", "options": [
        {"value": "auto", "name": "Auto", "description": "Choose automatically"},
        {"value": "auto", "name": "Auto", "_meta": {"copilotUsage": "1x"}},
        {"value": "other", "name": "Other"}]}]
    let changed = options.copy()
    changed[0]["currentValue"] = %"other"
    let (provider, peer) = fixture(@[initWithLoad,
      $(%*{"jsonrpc": "2.0", "id": 2, "result": {"configOptions": options}}),
      $(%*{"jsonrpc": "2.0", "id": 3, "result": {"configOptions": changed}})])
    defer: provider.shutdownImpl(provider)
    let reference = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, reference)
    let loaded = waitFor provider.loadSession(reference)
    require loaded.isOk
    check loaded.value.usage.model == "Auto"
    check loaded.value.usage.configOptions[0].choices == @[
      ChatConfigChoice(value: "auto", name: "Auto", description: "Choose automatically"),
      ChatConfigChoice(value: "other", name: "Other")]
    require waitFor(provider.setModel(reference, "other")).isOk
    check parseJson(peer.sent[^1])["params"] ==
      %*{"sessionId": "session", "configId": "model", "value": "other"}
    require provider.handleUpdate(%*{"sessionId": "session", "update": {
      "sessionUpdate": "config_option_update", "configOptions": options}}, nil).isOk
    check provider.snapshots["session"].usage.configOptions[0].choices.len == 2
    check provider.snapshots["session"].usage.modelId == "auto"

  test "creation retains early settings and sends select and boolean values":
    let options = %*[
      {"id": "model", "name": "Model", "category": "model", "type": "select",
        "currentValue": "a", "options": [
          {"group": "recommended", "name": "Recommended", "options": [
            {"value": "a", "name": "Alpha"}, {"value": "b", "name": "Beta"}]}]},
      {"id": "fast", "name": "Fast", "category": "speed", "type": "boolean",
        "currentValue": false}]
    let changed = options.copy()
    changed[0]["currentValue"] = %"b"
    let enabled = changed.copy()
    enabled[1]["currentValue"] = %true
    let (provider, peer) = fixture(@[initOk,
      update("config_option_update", %*{"configOptions": options}, "new-session"),
      $(%*{"jsonrpc": "2.0", "id": 2, "result": {"sessionId": "new-session",
        "configOptions": []}}),
      $(%*{"jsonrpc": "2.0", "id": 3, "result": {"configOptions": changed}}),
      $(%*{"jsonrpc": "2.0", "id": 4, "result": {"configOptions": enabled}})])
    require waitFor(provider.createSession(firstCwd)).isOk
    let reference = AgentChatSessionRef(sessionId: "new-session", location: firstCwd)
    provider.attachSessionImpl(provider, reference)
    let snapshot = waitFor provider.loadSession(reference)
    require snapshot.isOk
    check snapshot.value.usage.model == "Alpha"
    check snapshot.value.usage.configOptions[0].choices[1].group == "Recommended"
    check parseJson(peer.sent[0])["params"]["clientCapabilities"]["session"]["configOptions"]["boolean"] == %*{}
    check waitFor(provider.setConfigOption(reference, "model", "bad")).isErr
    require waitFor(provider.setModel(reference, "b")).isOk
    check parseJson(peer.sent[2])["params"] ==
      %*{"sessionId": "new-session", "configId": "model", "value": "b"}
    require waitFor(provider.setConfigOption(reference, "fast", "true")).isOk
    check parseJson(peer.sent[3])["params"] ==
      %*{"sessionId": "new-session", "configId": "fast", "type": "boolean", "value": true}
    check provider.snapshots["new-session"].usage.model == "Beta"
    check provider.snapshots["new-session"].usage.configOptions[1].currentValue == "true"
    require waitFor(provider.setConfigOption(reference, "fast", "true")).isOk
    check peer.sent.len == 4
    provider.shutdownImpl(provider)

  test "replay and live updates preserve session-scoped modes and options":
    let modes = %*{"currentModeId": "ask", "availableModes": [
      {"id": "ask", "name": "Ask"}, {"id": "code", "name": "Code"}]}
    let (provider, peer) = fixture(@[initWithLoad,
      update("current_mode_update", %*{"currentModeId": "code"}),
      $(%*{"jsonrpc": "2.0", "id": 2, "result": {"modes": modes}}),
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let reference = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, reference)
    let loaded = waitFor provider.loadSession(reference)
    require loaded.isOk
    check loaded.value.usage.currentMode == "code"
    check loaded.value.usage.modes.len == 2
    provider.snapshots["other"] = AcpReplay(sessionId: "other")
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    require waitFor(provider.setMode(reference, "ask")).isOk
    check parseJson(peer.sent[2])["params"] == %*{"sessionId": "session", "modeId": "ask"}
    check provider.snapshots["other"].usage.currentMode == ""
    require provider.handleUpdate(%*{"sessionId": "session", "update": {
      "sessionUpdate": "current_mode_update", "currentModeId": "code"}}, nil).isOk
    check updates[^1].usage.currentMode == "code"
    check provider.snapshots["session"].currentSnapshot().usage.currentMode == "code"
    provider.shutdownImpl(provider)

  test "malformed option responses and unadvertised values fail":
    let (provider, peer) = fixture(@[initOk,
      $(%*{"jsonrpc": "2.0", "id": 2, "result": {"sessionId": "session",
        "configOptions": [{"id": "x", "name": "X", "type": "select",
          "currentValue": "a", "options": [{"value": "a", "name": "A"},
            {"value": "b", "name": "B"}]}]}}),
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    require waitFor(provider.createSession(firstCwd)).isOk
    let reference = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, reference)
    check waitFor(provider.setConfigOption(reference, "missing", "b")).isErr
    check peer.sent.len == 2
    let changed = waitFor provider.setConfigOption(reference, "x", "b")
    check changed.isErr
    check provider.snapshots["session"].usage.configOptions[0].currentValue == "a"
    provider.shutdownImpl(provider)

  test "live config snapshots replace dependent options without affecting other sessions":
    let (provider, _) = fixture(@[])
    provider.snapshots["session"] = AcpReplay(sessionId: "session")
    provider.snapshots["other"] = AcpReplay(sessionId: "other")
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let params = %*{"sessionId": "session", "update": {
      "sessionUpdate": "config_option_update", "configOptions": [
        {"id": "effort", "name": "Effort", "type": "select", "currentValue": "high",
          "options": [{"value": "high", "name": "High"}]},
        {"id": "future", "name": "Future", "type": "unknown", "currentValue": {}}]}}
    require provider.handleUpdate(params, nil).isOk
    require updates.len == 1
    check updates[0].usage.configOptions[0].currentValue == "high"
    check provider.snapshots["other"].usage.configOptions.len == 0
    params["update"]["configOptions"] = %*[]
    require provider.handleUpdate(params, nil).isOk
    check updates[^1].usage.configOptions.len == 0
    params["update"]["configOptions"] = %*[{"id": "bad", "name": "Bad", "type": "select"}]
    check provider.handleUpdate(params, nil).isErr
    check updates.len == 2

suite "ACP history replay":
  test "command lists replay, replace, clear and remain session scoped":
    let (provider, _) = fixture(@[initWithLoad,
      update("available_commands_update", %*{"availableCommands": [
        {"name": "test", "description": "Run tests"}]}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let loaded = waitFor provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))
    require loaded.isOk
    check loaded.value.commands == @[ChatCommand(name: "test", description: "Run tests")]
    check loaded.value.messages.len == 0
    provider.snapshots["other"] = AcpReplay(sessionId: "other")
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    require provider.handleUpdate(%*{"sessionId": "session", "update": {
      "sessionUpdate": "available_commands_update", "availableCommands": [
        {"name": "plan", "description": "Plan", "input": {"hint": "subject"}}]}}, nil).isOk
    require updates.len == 1
    check updates[0].kind == ChatCommandsUpdated
    check updates[0].commands[0].inputHint == "subject"
    check provider.snapshots["other"].commands.len == 0
    require provider.handleUpdate(%*{"sessionId": "session", "update": {
      "sessionUpdate": "available_commands_update", "availableCommands": []}}, nil).isOk
    check updates.len == 2
    check provider.snapshots["session"].currentSnapshot().commands.len == 0
    check provider.handleUpdate(%*{"sessionId": "session", "update": {
      "sessionUpdate": "available_commands_update", "availableCommands": [
        {"name": "bad", "description": "Bad", "input": {}}]}}, nil).isErr
    check updates.len == 2

  test "session info titles survive replay and publish live metadata updates":
    let replay = AcpReplay(sessionId: "session")
    let params = %*{"sessionId":"session","update":{
      "sessionUpdate":"session_info_update","title":"Improve chat navigation"}}
    require replay.applyReplay(params).isOk
    check replay.currentSnapshot().title == "Improve chat navigation"
    let (provider, peer) = fixture(@[initWithLoad])
    provider.snapshots["session"] = AcpReplay(sessionId: "session")
    var title = ""
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) {.gcsafe, raises: [].} =
      if update.kind == ChatSessionTitleUpdated:
        {.cast(gcsafe).}: title = update.title)
    require provider.handleUpdate(params, nil).isOk
    check title == "Improve chat navigation"

  test "live tool failure records stable timing and a structured status":
    let replay = AcpReplay(sessionId: "session", turnStarted: true)
    require replay.applyReplay(%*{"sessionId":"session","update":{
      "sessionUpdate":"tool_call","toolCallId":"tool","title":"Run",
      "status":"in_progress"}}).isOk
    let startedAt = replay.messages[0].blocks[0].startedAt
    check startedAt > 0
    check replay.messages[0].blocks[0].stepStatus == StepPending
    let failed = %*{"sessionId":"session","update":{
      "sessionUpdate":"tool_call_update","toolCallId":"tool","status":"failed"}}
    require replay.applyReplay(failed).isOk
    let finishedAt = replay.messages[0].blocks[0].finishedAt
    check finishedAt >= startedAt
    check replay.messages[0].blocks[0].stepStatus == StepFailed
    check replay.messages[0].blocks[0].title == "Run"
    require replay.applyReplay(failed).isOk
    check replay.messages[0].blocks[0].startedAt == startedAt
    check replay.messages[0].blocks[0].finishedAt == finishedAt

  test "tool steps carry a kind, subtitle and structured file edits":
    const patch = "*** Begin Patch\n*** Update File: src/a.nim\n@@\n context\n-old one\n-old two\n" &
      "+new one\n+new two\n+new three\n*** Add File: b.txt\n+x\n+y\n*** Delete File: gone.txt\n" &
      "*** Update File: c.nim\n*** Move to: d.nim\n+z\n*** End Patch"
    let (provider, _) = fixture(@[initWithLoad,
      update("agent_thought_chunk", %*{"content": {"type": "text", "text": "Hmm"}}),
      update("tool_call", %*{"toolCallId": "p", "title": "apply_patch", "status": "completed",
        "rawInput": patch, "locations": [{"path": "src/a.nim", "line": 7}]}),
      update("tool_call", %*{"toolCallId": "d", "title": "Edit", "kind": "edit", "status": "completed",
        "content": [{"type": "diff", "path": "/w/x.nim", "oldText": "a\nb\nc\nd\n",
          "newText": "a\nB\nc\nd\ne\n"},
          {"type": "diff", "path": "/w/new.nim", "oldText": nil, "newText": "1\n2\n"}]}),
      update("tool_call", %*{"toolCallId": "r", "title": "Read file", "kind": "read",
        "status": "pending", "locations": [{"path": "/w/r.nim"}]}),
      update("tool_call", %*{"toolCallId": "s", "title": "Run", "kind": "execute",
        "status": "pending", "rawInput": {"command": "echo   hi\nthere"}}),
      update("plan", %*{"entries": [{"content": "step", "status": "pending"}]}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let result = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd)))
    require result.isOk
    let messages = result.value.messages
    require messages.len == 6
    check messages[0].blocks[0].stepKind == StepThink
    let patchStep = messages[1].blocks[0]
    check patchStep.stepKind == StepEdit
    check patchStep.subtitle == "4 files"
    require patchStep.files.len == 4
    check (patchStep.files[0].path, patchStep.files[0].added, patchStep.files[0].removed,
      patchStep.files[0].line) == ("src/a.nim", 3, 2, 7)
    check (patchStep.files[1].path, patchStep.files[1].change, patchStep.files[1].added) ==
      ("b.txt", FileAdded, 2)
    check (patchStep.files[2].change, patchStep.files[2].added) == (FileDeleted, -1)
    check (patchStep.files[3].path, patchStep.files[3].oldPath, patchStep.files[3].change) ==
      ("d.nim", "c.nim", FileRenamed)
    check patchStep.text.startsWith("Input:\n*** Begin Patch")
    let diffStep = messages[2].blocks[0]
    check diffStep.stepKind == StepEdit
    check diffStep.subtitle == "2 files"
    check (diffStep.files[0].added, diffStep.files[0].removed) == (2, 1)
    check (diffStep.files[1].change, diffStep.files[1].added, diffStep.files[1].removed) ==
      (FileAdded, 2, 0)
    check messages[3].blocks[0].stepKind == StepRead
    check messages[3].blocks[0].subtitle == "r.nim"
    check messages[3].blocks[0].files[0].added == -1
    check messages[4].blocks[0].stepKind == StepExecute
    check messages[4].blocks[0].subtitle == "echo hi there"
    check messages[5].blocks[0].stepKind == StepPlan

  test "replays ordered messages and patches tool calls before completing":
    let (provider, peer) = fixture(@[initWithLoad,
      update("user_message_chunk", %*{"content": {"type": "text", "text": "Question"}}),
      update("agent_thought_chunk", %*{"content": {"type": "text", "text": "Thinking"}}),
      update("agent_message_chunk", %*{"messageId": "answer", "content": {"type": "text", "text": "Hello "}}),
      update("agent_message_chunk", %*{"messageId": "answer", "content": {"type": "text", "text": "world"}}),
      update("tool_call", %*{"toolCallId": "t1", "title": "Read", "status": "pending", "rawInput": {"path": "file"}}),
      update("tool_call_update", %*{"toolCallId": "t1", "status": "completed", "rawInput": nil,
        "content": [{"type": "content", "content": {"type": "text", "text": "result"}}]}),
      update("agent_message_chunk", %*{"messageId": "answer", "content": {"type": "text", "text": "Done"}}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    let result = waitFor(provider.loadSession(session))
    require result.isOk
    let messages = result.value.messages
    require messages.len == 5
    check messages[0].role == User
    check messages[0].blocks[0].text == "Question"
    check messages[1].blocks[0].title == "Thinking"
    check messages[1].blocks[0].isThinking
    check messages[1].blocks[0].initiallyCollapsed
    check messages[2].blocks[0].text == "Hello world"
    check messages[3].role == Tool
    check messages[3].blocks[0].title == "Read"
    check messages[3].blocks[0].stepStatus == StepCompleted
    check messages[3].blocks[0].text.contains("result")
    check messages[3].blocks[0].text.contains("file")
    check messages[4].blocks[0].text == "Done"
    check parseJson(peer.sent[1])["method"].getStr() == "session/load"
    check parseJson(peer.sent[1])["params"]["cwd"].getStr() == firstCwd
    check parseJson(peer.sent[1])["params"]["mcpServers"].len == 0
    check waitFor(provider.loadSession(session)).value.messages.len == 5
    check peer.sent.len == 2

  test "requires load capability and valid session location":
    let (provider, peer) = fixture(@[initOk])
    let invalid = waitFor(provider.loadSession(AgentChatSessionRef(sessionId: "s", location: "relative")))
    check invalid.error.code == "invalid-session"
    check peer.sent.len == 0
    let unsupported = waitFor(provider.loadSession(AgentChatSessionRef(sessionId: "s", location: firstCwd)))
    check unsupported.error.code == "unsupported"
    check peer.sent.len == 1

  test "failed or malformed replay never yields a partial snapshot":
    let (provider, _) = fixture(@[initWithLoad,
      update("user_message_chunk", %*{"content": {"type": "text", "text": "partial"}}),
      """{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"missing"}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    check waitFor(provider.loadSession(session)).error.code == "rpc-error"
    check provider.snapshots.len == 0
    let (bad, _) = fixture(@[initWithLoad,
      update("tool_call_update", %*{"toolCallId": "missing", "status": "completed"})])
    check waitFor(bad.loadSession(session)).error.code == "invalid-response"
    check bad.snapshots.len == 0

  test "interleaved unrelated session updates do not alter the replay":
    let (provider, _) = fixture(@[initWithLoad,
      update("user_message_chunk", %*{"content": {"type": "text", "text": "other"}}, "other"),
      update("user_message_chunk", %*{"content": {"type": "text", "text": "ours"}}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let result = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd)))
    require result.isOk
    require result.value.messages.len == 1
    check result.value.messages[0].blocks[0].text == "ours"

  test "plan updates replace the prior checklist and unsupported media is visible":
    let (provider, _) = fixture(@[initWithLoad,
      update("user_message_chunk", %*{"content": {"type": "image", "mimeType": "image/png", "data": onePixelPng}}),
      update("plan", %*{"entries": [{"content": "first", "status": "pending"}]}),
      update("plan", %*{"entries": [{"content": "second", "status": "completed"}]}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let result = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd)))
    require result.isOk
    require result.value.messages.len == 2
    check result.value.messages[0].blocks[0].kind == Image
    check result.value.messages[0].blocks[0].owned.state == ImagePending
    check result.value.messages[0].blocks[0].text == "image/png, 1x1"
    check result.value.messages[1].blocks[0].text == "[completed] second"

  test "inline images are validated before decoding and release their budget":
    let before = retainedImageBytes()
    var image = newChatImage("image/png", onePixelPng)
    check image.state == ImagePending
    check (image.width, image.height) == (1, 1)
    check retainedImageBytes() > before
    image = nil
    check retainedImageBytes() == before
    check newChatImage("image/jpeg", onePixelPng).error.contains("does not match")
    check newChatImage("image/png", "AAAA").error.contains("unsupported")
    check newChatImage("image/png", "!!!").state == ImageFailed
    check newChatImage("image/png", "").state == ImageFailed
    check newChatImage("image/png", 'A'.repeat(MaxChatImageEncodedBytes * 2)).error.contains("larger")
    var huge = decode(onePixelPng)
    huge[19] = '\xFF'
    huge[18] = '\xFF'
    check newChatImage("image/png", encode(huge)).error.contains("dimensions")
    check retainedImageBytes() == before

  test "mixed content keeps order, bounds resources and flags unsupported types":
    let (provider, _) = fixture(@[initWithLoad,
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "text", "text": "before "}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "text", "text": "image"}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "image",
        "mimeType": "image/png", "data": onePixelPng, "uri": "file:///a.png"}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "text", "text": "after"}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "resource_link",
        "uri": "file:///doc.pdf", "name": "doc.pdf", "mimeType": "application/pdf", "size": 2048}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "resource",
        "resource": {"uri": "file:///big.txt", "text": 'x'.repeat(20_000)}}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "resource",
        "resource": {"uri": "file:///b.bin", "blob": "AAAA"}}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "audio",
        "mimeType": "audio/wav", "data": "AAAA"}}),
      update("agent_message_chunk", %*{"messageId": "m", "content": {"type": "video"}}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let result = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd)))
    require result.isOk
    require result.value.messages.len == 1
    let blocks = result.value.messages[0].blocks
    require blocks.len == 8
    check blocks[0].text == "before image"
    check blocks[1].kind == Image
    check blocks[1].text == "image/png, 1x1, file:///a.png"
    check blocks[2].text == "after"
    check blocks[3].text == "[Resource] doc.pdf\nfile:///doc.pdf\napplication/pdf, 2 KB"
    check blocks[4].text.contains("[Truncated]")
    check blocks[4].text.len < 17_000
    check blocks[5].text.startsWith("[Embedded binary resource not displayed]")
    check blocks[6].text == "[Audio not displayed: audio/wav]"
    check blocks[7].text == "[Unsupported content: video]"

suite "ACP live updates":
  test "stdio peer delivers unsolicited updates after loading":
    let provider = newAcpProvider(AcpProviderConfig(instanceId: "fake-acp-live",
      source: "Fake ACP", command: getAppFilename(), args: @["--fake-acp-live-peer"]))
    let session = AgentChatSessionRef(sessionId: "process-session", location: getCurrentDir())
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    check snapshot.value.messages.len == 0
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    for i in 0 ..< 100:
      provider.tick()
      if updates.len > 0:
        break
    require updates.len == 1
    check updates[0].kind == ChatMessageInserted
    check updates[0].message.blocks[0].text == "streamed"
    check waitFor(provider.loadSession(session)).value.revision == 1
    provider.shutdownImpl(provider)

  test "idle updates publish ordered inserts and patches and update shared snapshots":
    let (provider, peer) = fixture(@[initWithLoad,
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "first"}}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    let initial = waitFor(provider.loadSession(session))
    require initial.isOk
    var updates: seq[AgentChatUpdate]
    var secondView: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        secondView.add update)
    provider.tick()
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": " more"}}))
    provider.tick()
    peer.enqueue(update("tool_call", %*{"toolCallId": "t", "title": "Run", "status": "pending"}))
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "t", "status": "completed"}))
    peer.enqueue(update("usage_update", %*{}))
    provider.tick()
    require updates.len == 3
    require secondView.len == 3
    check updates[0].revision == 1
    check updates[0].kind == ChatMessageUpdated
    check updates[0].message.blocks[0].text == "first more"
    check updates[1].revision == 2
    check updates[1].kind == ChatMessageInserted
    check updates[1].message.blocks[0].title == "Run"
    check updates[1].message.blocks[0].stepStatus == StepPending
    check updates[2].revision == 3
    check updates[2].kind == ChatMessageUpdated
    check updates[2].message.blocks[0].title == "Run"
    check updates[2].message.blocks[0].stepStatus == StepCompleted
    check secondView[2].revision == updates[2].revision
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    check snapshot.value.revision == 3
    check snapshot.value.messages.len == 2
    check snapshot.value.messages[1].blocks[0].title == "Run"
    check snapshot.value.messages[1].blocks[0].stepStatus == StepCompleted
    check initial.value.messages[0].blocks[0].text == "first"
    check peer.sent.len == 2
    provider.shutdownImpl(provider)

  test "updates for loaded sessions are routed during another session load and list":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "live"}}, "first"),
      update("user_message_chunk", %*{"content": {"type": "text", "text": "history"}}, "second"),
      """{"jsonrpc":"2.0","id":3,"result":{}}""",
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "!"}}, "second"),
      """{"jsonrpc":"2.0","id":4,"result":{"sessions":[]}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    require waitFor(provider.loadSession(first)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    let loaded = waitFor(provider.loadSession(second))
    require loaded.isOk
    check loaded.value.messages[0].blocks[0].text == "history"
    require waitFor(provider.listSessions("", 50)).isOk
    require updates.len == 2
    check updates[0].sessionId == "first"
    check updates[0].revision == 1
    check updates[1].sessionId == "second"
    check updates[1].revision == 1
    check waitFor(provider.loadSession(first)).value.messages[0].blocks[0].text == "live"
    check waitFor(provider.loadSession(second)).value.messages.len == 2
    check peer.sent.len == 4
    provider.shutdownImpl(provider)

  test "disconnects are reported and stale sessions cannot silently reconnect":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    provider.tick()
    peer.enqueue("not json")
    provider.tick()
    require updates.len == 1
    check updates[0].kind == ChatStatusUpdated
    check updates[0].presentationStatus == ChatDisconnected
    check updates[0].revision == 1
    check waitFor(provider.loadSession(session)).error.code == "disconnected"
    provider.detachSessionImpl(provider, session)
    peer.enqueue(initWithLoad.replace("\"id\":1", "\"id\":3"))
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{}}""")
    provider.attachSessionImpl(provider, session)
    check waitFor(provider.loadSession(session)).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "an idle read is reused by requests and inbound requests are answered":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    provider.tick()
    let reads = peer.reads
    provider.tick()
    check peer.reads == reads
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "live"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":"permission","method":"session/request_permission","params":{}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}""")
    require waitFor(provider.listSessions("", 50)).isOk
    require updates.len == 1
    check updates[0].revision == 1
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32602
    provider.shutdownImpl(provider)

  test "process exit while idle marks every attached session disconnected":
    let (provider, _) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    provider.aliveImpl = proc(self: AcpProvider): bool = false
    provider.tick()
    require updates.len == 2
    for update in updates:
      check update.presentationStatus == ChatDisconnected
      check update.revision == 1
    check waitFor(provider.loadSession(first)).error.code == "disconnected"
    provider.detachSessionImpl(provider, first)
    check waitFor(provider.loadSession(second)).error.code == "disconnected"
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

suite "ACP prompt submission":
  test "slash commands use the ordinary text prompt":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    require waitFor(provider.sendPrompt(session, "/plan add tests")).isOk
    let request = parseJson(peer.sent[^1])
    check request["method"].getStr() == "session/prompt"
    check request["params"]["prompt"] == %*[{"type": "text", "text": "/plan add tests"}]
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "concurrent sessions route prompts, replay, permissions and cancellation independently":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    let third = AgentChatSessionRef(sessionId: "third", location: firstCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    let one = provider.sendPrompt(first, "one")
    let two = provider.sendPrompt(second, "two")
    check not one.finished()
    check not two.finished()
    check waitFor(provider.sendPrompt(first, "duplicate")).error.code == "prompt-pending"
    let loading = provider.loadSession(third)
    let listing = provider.listSessions("", 50)
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "first answer"}}, "first"))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "third history"}}, "third"))
    peer.enqueue(permissionRequest(%"first-permission", "first"))
    peer.enqueue(permissionRequest(%"second-permission", "second"))
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "second answer"}}, "second"))
    peer.enqueue("""{"jsonrpc":"2.0","id":7,"result":{"sessions":[]}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":6,"result":{}}""")
    require waitFor(listing).isOk
    let history = waitFor(loading)
    require history.isOk
    require history.value.messages.len == 1
    check history.value.messages[0].blocks[0].text == "third history"
    provider.tick()
    let secondSnapshot = waitFor(provider.loadSession(second)).value
    require secondSnapshot.messages.len == 3
    let permission = secondSnapshot.messages[^1]
    require waitFor(provider.respondToInteraction(second, permission.id, permission.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).isOk
    require waitFor(provider.cancelTurn(first)).isOk
    provider.detachSessionImpl(provider, first)
    peer.enqueue("""{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}""")
    require waitFor(two).isOk
    check not one.finished()
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}""")
    require waitFor(one).isOk
    let firstSnapshot = waitFor(provider.loadSession(first)).value
    let finalSecond = waitFor(provider.loadSession(second)).value
    check firstSnapshot.messages.len == 2
    check firstSnapshot.messages[0].blocks[0].text == "one"
    check firstSnapshot.messages[1].blocks[0].text == "first answer"
    check firstSnapshot.status.contains("cancelled")
    check finalSecond.messages.len == 2
    check finalSecond.messages[0].blocks[0].text == "two"
    check finalSecond.messages[1].blocks[0].text == "second answer"
    check finalSecond.activity == ChatActivityIdle
    var revisions = initTable[string, uint64]()
    for event in updates:
      check event.revision == revisions.getOrDefault(event.sessionId) + 1
      revisions[event.sessionId] = event.revision
    var selected, cancelled, cancelNotifications = 0
    for line in peer.sent:
      let wire = parseJson(line)
      if wire.stringField("method") == "session/cancel":
        inc cancelNotifications
        check wire["params"]["sessionId"].getStr() == "first"
      if wire{"result", "outcome", "outcome"} != nil:
        if wire["result"]["outcome"]["outcome"].getStr() == "selected":
          inc selected
          check wire["id"].getStr() == "second-permission"
        else:
          inc cancelled
          check wire["id"].getStr() == "first-permission"
    check selected == 1
    check cancelled == 1
    check cancelNotifications == 1
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

  test "shutdown releases multiple prompts even when a write is blocked":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    var disconnected: seq[string]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      if update.kind == ChatStatusUpdated and update.presentationStatus == ChatDisconnected:
        {.cast(gcsafe).}:
          disconnected.add update.sessionId)
    peer.blockNext = true
    let one = provider.sendPrompt(first, "one")
    let two = provider.sendPrompt(second, "two")
    provider.shutdownImpl(provider)
    check waitFor(one).error.code == "disconnected"
    check waitFor(two).error.code == "disconnected"
    check "first" in disconnected
    check "second" in disconnected
    check provider.pending.len == 0
    peer.blocked.complete()
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)

  test "a timed-out list does not interrupt another session's prompt":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "one")
    provider.timeoutSeconds = 0.02
    check waitFor(provider.listSessions("", 50)).error.code == "timeout"
    check not prompt.finished()
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"sessions":[]}}""")
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "answer"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(prompt).isOk
    check waitFor(provider.loadSession(session)).value.messages[^1].blocks[0].text == "answer"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "a timed-out replay cannot contaminate a retry or interrupt another prompt":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    require waitFor(provider.loadSession(first)).isOk
    let prompt = provider.sendPrompt(first, "one")
    provider.timeoutSeconds = 0.02
    check waitFor(provider.loadSession(second)).error.code == "timeout"
    check not prompt.finished()
    check waitFor(provider.loadSession(second)).error.code == "load-pending"
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "old"}}, "second"))
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{}}""")
    provider.tick()
    provider.timeoutSeconds = 1
    let retry = provider.loadSession(second)
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "new"}}, "second"))
    peer.enqueue("""{"jsonrpc":"2.0","id":5,"result":{}}""")
    let loaded = waitFor(retry)
    require loaded.isOk
    require loaded.value.messages.len == 1
    check loaded.value.messages[0].blocks[0].text == "new"
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    check waitFor(prompt).isOk
    provider.detachSessionImpl(provider, first)
    provider.shutdownImpl(provider)

  test "stdio fake peer streams a prompt response":
    let provider = newAcpProvider(AcpProviderConfig(instanceId: "fake-acp-prompt",
      source: "Fake ACP", command: getAppFilename(), args: @["--fake-acp-prompt-peer"]))
    let session = AgentChatSessionRef(sessionId: "process-session", location: getCurrentDir())
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    require waitFor(provider.sendPrompt(session, "fake prompt")).isOk
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    require snapshot.value.messages.len == 2
    check snapshot.value.messages[0].blocks[0].text == "fake prompt"
    check snapshot.value.messages[1].blocks[0].text == "fake answer"
    check snapshot.value.activity == ChatActivityIdle
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "streams updates, suppresses echoed prompt and keeps active snapshots available":
    let (provider, peer) = fixture(@[initWithLoad,
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "previous"}}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    provider.timeoutSeconds = 0.02
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    let prompt = "Hello\n\"there\""
    let pending = provider.sendPrompt(session, prompt)
    check not pending.finished()
    check waitFor(provider.sendPrompt(session, "duplicate")).error.code == "prompt-pending"
    let active = waitFor(provider.loadSession(session))
    require active.isOk
    check active.value.activity == ChatActivityActive
    check active.value.messages[^1].blocks[0].text == prompt
    try:
      waitFor sleepAsync(60)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check not pending.finished()
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "Hello\n"}}))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "\"there\""}}))
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "answer "}}))
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "done"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(pending).isOk
    let sent = parseJson(peer.sent[^1])
    check sent["method"].getStr() == "session/prompt"
    check sent["params"]["sessionId"].getStr() == "session"
    check sent["params"]["prompt"].len == 1
    check sent["params"]["prompt"][0]["type"].getStr() == "text"
    check sent["params"]["prompt"][0]["text"].getStr() == prompt
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    require snapshot.value.messages.len == 3
    check snapshot.value.messages[0].blocks[0].text == "previous"
    check snapshot.value.messages[1].blocks[0].text == prompt
    check snapshot.value.messages[2].blocks[0].text == "answer done"
    check snapshot.value.activity == ChatActivityIdle
    for i, event in updates:
      check event.revision == uint64(i + 1)
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "nonmatching user updates are retained, and turn boundaries separate messages":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      update("user_message_chunk", %*{"content": {"type": "text", "text": "te"}}),
      update("user_message_chunk", %*{"content": {"type": "text", "text": "am"}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "one"}}),
      """{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""",
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "two"}}),
      """{"jsonrpc":"2.0","id":4,"result":{"stopReason":"max_tokens"}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    require waitFor(provider.sendPrompt(session, "test")).isOk
    require waitFor(provider.sendPrompt(session, "next")).isOk
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    require snapshot.value.messages.len == 5
    check snapshot.value.messages[0].blocks[0].text == "test"
    check snapshot.value.messages[1].blocks[0].text == "team"
    check snapshot.value.messages[2].blocks[0].text == "one"
    check snapshot.value.messages[3].blocks[0].text == "next"
    check snapshot.value.messages[4].blocks[0].text == "two"
    check snapshot.value.status.contains("max_tokens")
    check peer.sent.len == 4
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "invalid, failed and malformed prompts are reported without retry":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"error":{"code":-32002,"message":"missing"}}""",
      """{"jsonrpc":"2.0","id":4,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    check waitFor(provider.sendPrompt(session, "early")).error.code == "invalid-session"
    require waitFor(provider.loadSession(session)).isOk
    check waitFor(provider.sendPrompt(session, " \n ")).error.code == "invalid-prompt"
    check waitFor(provider.sendPrompt(AgentChatSessionRef(
      sessionId: "session", location: secondCwd), "wrong")).error.code == "invalid-session"
    check waitFor(provider.sendPrompt(session, "first")).error.code == "rpc-error"
    let snapshot = waitFor(provider.loadSession(session))
    require snapshot.isOk
    check snapshot.value.activity == ChatActivityIdle
    check snapshot.value.status.contains("failed")
    check waitFor(provider.sendPrompt(session, "second")).error.code == "invalid-response"
    check peer.sent.len == 4
    check waitFor(provider.sendPrompt(session, "third")).error.code == "disconnected"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "process exit during a prompt clears activity and reports the failure":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates.add update)
    let pending = provider.sendPrompt(session, "test")
    provider.aliveImpl = proc(self: AcpProvider): bool = false
    check waitFor(pending).error.code == "disconnected"
    require updates.len >= 2
    check updates[^2].kind == ChatActivityUpdated
    check updates[^2].activity == ChatActivityUnknown
    check updates[^1].presentationStatus == ChatDisconnected
    check peer.sent.len == 3
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "a queued prompt is not sent after the session is detached":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    peer.blockNext = true
    let running = provider.sendPrompt(first, "one")
    let queued = provider.sendPrompt(second, "two")
    check not queued.finished()
    provider.detachSessionImpl(provider, second)
    provider.attachSessionImpl(provider, second)
    peer.blocked.complete()
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}""")
    require waitFor(running).isOk
    check waitFor(queued).error.code == "disconnected"
    check peer.sent.len == 4
    check waitFor(provider.loadSession(second)).value.messages.len == 0
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

suite "ACP typed prompts":
  const initWithImages = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,
    "agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{}},
    "promptCapabilities":{"image":true}}}}"""
  let image = ChatPromptBlock(kind: PromptImage, name: "pixel.png", mimeType: "image/png",
    data: decode(onePixelPng), sizeBytes: 70, width: 1, height: 1)
  let file = ChatPromptBlock(kind: PromptFile, name: "a b.txt", path: "C:\\dir\\a b.txt")

  test "images are rejected unless advertised and nothing is sent":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    check provider.attachmentPolicy == ChatAttachmentPolicy(allowFiles: true)
    let sent = peer.sent.len
    let result = waitFor(provider.sendPrompt(session,
      ChatPrompt(blocks: @[ChatPromptBlock(kind: PromptText, text: "look"), image])))
    check result.error.code == "unsupported-attachment"
    check peer.sent.len == sent
    provider.disconnect()
    check provider.attachmentPolicy == ChatAttachmentPolicy()
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "mixed prompts are sent as typed blocks and the echo is suppressed":
    let (provider, peer) = fixture(@[initWithImages, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    check provider.attachmentPolicy == ChatAttachmentPolicy(allowImages: true, allowFiles: true)
    let pending = provider.sendPrompt(session, ChatPrompt(blocks: @[
      ChatPromptBlock(kind: PromptText, text: "look"), image, file]))
    let wire = parseJson(peer.sent[^1])["params"]["prompt"]
    require wire.len == 3
    check wire[0] == %*{"type": "text", "text": "look"}
    check wire[1]["type"].getStr() == "image"
    check wire[1]["mimeType"].getStr() == "image/png"
    check wire[1]["data"].getStr() == onePixelPng
    check wire[2]["type"].getStr() == "resource_link"
    check wire[2]["uri"].getStr() == "file:///C:/dir/a%20b.txt"
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "lo"}}))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "ok"}}))
    peer.enqueue(update("user_message_chunk", %*{"content": wire[1]}))
    peer.enqueue(update("user_message_chunk", %*{"content": wire[2]}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(pending).isOk
    let snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 1
    let blocks = snapshot.messages[0].blocks
    require blocks.len == 3
    check blocks[0].text == "look"
    check blocks[1].kind == Image
    check blocks[2].text == "[file: a b.txt]"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "an image-only prompt is valid and a mismatched echo is kept":
    let (provider, peer) = fixture(@[initWithImages, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let pending = provider.sendPrompt(session, ChatPrompt(blocks: @[image]))
    check parseJson(peer.sent[^1])["params"]["prompt"].len == 1
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "other"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(pending).isOk
    let snapshot = waitFor(provider.loadSession(session)).value
    check snapshot.messages.len == 2
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

suite "ACP steering":
  test "steering is disabled unless advertised in initialize metadata":
    let wrongPlace = initWithLoad.replace(
      "\"loadSession\":true", "\"loadSession\":true,\"_meta\":{\"steering\":{\"supported\":true}}")
    let (provider, peer) = fixture(@[wrongPlace, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    check waitFor(provider.sendPrompt(session, "do not send")).error.code == "prompt-pending"
    check peer.sent.len == 3
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "advertised steering joins the running turn and suppresses an early echo":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "change direction")
    check not turn.finished()
    check not steering.finished()
    let wire = parseJson(peer.sent[^1])
    check wire["method"].getStr() == "_session/steering"
    check wire["params"]["sessionId"].getStr() == "session"
    check wire["params"]["prompt"][0]["text"].getStr() == "change direction"
    check wire["params"]["_meta"]["steering"]["idleBehavior"].getStr() == "promptRequired"
    check waitFor(provider.sendPrompt(session, "third")).error.code == "prompt-pending"
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "change "}}))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "direction"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"injected"}}""")
    require waitFor(steering).isOk
    check not turn.finished()
    var snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 2
    check snapshot.messages[1].blocks[0].text == "change direction"
    check snapshot.activity == ChatActivityActive
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "adjusted"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 3
    check snapshot.messages[^1].blocks[0].text == "adjusted"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "late steering echoes do not duplicate submitted messages":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "extra input")
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"injected"}}""")
    require waitFor(steering).isOk
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "thinking"}}))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "extra "}}))
    peer.enqueue(update("user_message_chunk", %*{"content": {"type": "text", "text": "input"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    let snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 3
    check snapshot.messages[1].blocks[0].text == "extra input"
    check snapshot.messages[2].blocks[0].text == "thinking"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "idle steering fallback starts an owned prompt after the original turn":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "follow up")
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"promptRequired","reason":"noRunningTurn"}}""")
    provider.tick()
    check not steering.finished()
    check peer.sent.len == 4
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    provider.tick()
    require peer.sent.len == 5
    check parseJson(peer.sent[^1])["method"].getStr() == "session/prompt"
    peer.enqueue("""{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}""")
    require waitFor(steering).isOk
    let snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 2
    check snapshot.messages[1].blocks[0].text == "follow up"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "steering rejection is visible without ending the active turn":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "not accepted")
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"rejected"}}""")
    check waitFor(steering).error.code == "rpc-error"
    check not turn.finished()
    check waitFor(provider.loadSession(session)).value.messages.len == 1
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "steering timeout reports an uncertain delivery without interrupting the turn":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    provider.timeoutSeconds = 0.02
    let result = waitFor(provider.sendPrompt(session, "change direction"))
    check result.error.code == "timeout"
    check result.error.message.contains("may have received")
    check not turn.finished()
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"injected"}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    check peer.sent.len == 4
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "cancelling prevents a steering fallback from starting another turn":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "follow up")
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"promptRequired","reason":"noRunningTurn"}}""")
    provider.tick()
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(turn).isOk
    check waitFor(steering).error.code == "cancelled"
    check peer.sent.len == 5
    check parseJson(peer.sent[^1])["method"].getStr() == "session/cancel"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "legacy detached fallback is reported and never retried":
    let (provider, peer) = fixture(@[initWithSteering, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let turn = provider.sendPrompt(session, "initial")
    let steering = provider.sendPrompt(session, "follow up")
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"outcome":"startedNewTurn"}}""")
    check waitFor(steering).error.code == "untracked-turn"
    check peer.sent.len == 4
    check waitFor(provider.loadSession(session)).value.messages[^1].blocks[0].text == "follow up"
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(turn).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

suite "ACP request-scoped forms":
  test "initialization waits for a form without blocking the reader or timing out":
    let (provider, peer) = fixture(@[])
    provider.timeoutSeconds = 0.1
    var updates: seq[AgentChatUpdate]
    discard provider.onConnectionUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let page = provider.listSessions("", 50)
    peer.enqueue($requestForm(%1, 1))
    provider.tick()
    require updates.len == 1
    let form = updates[0].message
    check form.blocks[0].title.contains(provider.source)
    waitFor sleepAsync(250)
    check not page.finished()
    check parseJson(peer.sent[0])["params"]["clientCapabilities"]["elicitation"]["form"] == %*{}
    check waitFor(provider.respondToConnectionInteractionImpl(provider, form.id, form.blocks[0].id,
      ChatInteractionResponse(formValues: %*{"name": "x"}))).error.code == "invalid-response"
    require waitFor(provider.respondToConnectionInteractionImpl(provider, form.id, form.blocks[0].id,
      ChatInteractionResponse(formValues: %*{"name": "Nev", "includeTests": false}))).isOk
    let reply = parseJson(peer.sent[^1])
    check reply["id"].getInt() == 1
    check reply["result"]["action"].getStr() == "accept"
    check reply["result"]["content"]["includeTests"].getBool() == false
    check updates[^1].kind == ChatMessageRemoved
    peer.enqueue(initOk)
    provider.tick()
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}""")
    require waitFor(page).isOk
    provider.shutdownImpl(provider)

  test "only the owning request timeout pauses while multiple forms are pending":
    let (provider, peer) = fixture(@[initOk])
    require waitFor(provider.ensureInitialized()).isOk
    provider.timeoutSeconds = 0.12
    var updates: seq[AgentChatUpdate]
    discard provider.onConnectionUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let first = provider.request("first", %*{})
    let second = provider.request("second", %*{})
    peer.enqueue($requestForm(%"a", 2))
    peer.enqueue($requestForm(%"b", 2))
    provider.tick()
    require updates.len == 2
    waitFor sleepAsync(200)
    check not first.finished()
    check second.finished()
    check second.read().error.code == "timeout"
    let a = updates[0].message
    let b = updates[1].message
    require waitFor(provider.respondToConnectionInteractionImpl(provider, a.id, a.blocks[0].id,
      ChatInteractionResponse(rejected: true))).isOk
    waitFor sleepAsync(160)
    check not first.finished()
    require waitFor(provider.respondToConnectionInteractionImpl(provider, b.id, b.blocks[0].id,
      ChatInteractionResponse(cancelled: true))).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{"ok":true}}""")
    require waitFor(first).isOk
    provider.shutdownImpl(provider)

  test "completion invalidates a queued response and cancels outstanding forms once":
    let (provider, peer) = fixture(@[initOk])
    require waitFor(provider.ensureInitialized()).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onConnectionUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let pending = provider.request("operation", %*{})
    peer.enqueue($requestForm(%"form", 2))
    provider.tick()
    require updates.len == 1
    let form = updates[0].message
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    let decision = provider.respondToConnectionInteractionImpl(provider, form.id, form.blocks[0].id,
      ChatInteractionResponse(formValues: %*{"name": "Nev"}))
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{}}""")
    provider.tick()
    require pending.finished()
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(decision).error.code == "cancelled"
    provider.tick()
    var replies = 0
    for data in peer.sent:
      let wire = parseJson(data)
      if wire{"id"} == %"form":
        inc replies
        check wire["result"]["action"].getStr() == "cancel"
    check replies == 1
    check updates[^1].kind == ChatMessageRemoved
    provider.shutdownImpl(provider)

  test "unknown scope and agent cancellation do not affect other pending requests":
    let (provider, peer) = fixture(@[initOk])
    require waitFor(provider.ensureInitialized()).isOk
    let first = provider.request("first", %*{})
    let second = provider.request("second", %*{})
    peer.enqueue($requestForm(%"unknown", 999))
    peer.enqueue($requestForm(%"form", 2))
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32602
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"form"}}""")
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32800
    check not first.finished()
    check not second.finished()
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{}}""")
    require waitFor(first).isOk
    require waitFor(second).isOk
    provider.shutdownImpl(provider)

  test "connection forms are removed on disconnect and session requests cannot use request scope":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onConnectionUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue($requestForm(%"wrong-scope", 3))
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32602
    let pending = provider.request("connection", %*{})
    peer.enqueue($requestForm(%"connection", 4))
    provider.tick()
    require updates.len == 1
    provider.disconnect()
    check updates[^1].kind == ChatMessageRemoved
    check updates[^1].messageId == updates[0].message.id
    check waitFor(prompt).isErr
    check waitFor(pending).isErr
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

suite "ACP session form handling":
  test "session forms during loading are actionable and pause the load timeout":
    let (provider, peer) = fixture(@[initWithLoad])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.timeoutSeconds = 0.1
    provider.attachSessionImpl(provider, session)
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let loading = provider.loadSession(session)
    peer.enqueue($formRequest(%"during-load"))
    provider.tick()
    require updates.len == 1
    let item = updates[0].message
    waitFor sleepAsync(250)
    check not loading.finished()
    require waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(rejected: true))).isOk
    check parseJson(peer.sent[^1])["result"]["action"].getStr() == "decline"
    peer.enqueue("""{"jsonrpc":"2.0","id":2,"result":{}}""")
    let loaded = waitFor(loading)
    require loaded.isOk
    check loaded.value.messages.len == 0
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "forms share snapshots with permissions and validate before responding":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"permission"))
    provider.tick()
    require waitFor(provider.receiveSessionForm(formRequest(%42))).isOk
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "working"}}))
    provider.tick()
    let messages = waitFor(provider.loadSession(session)).value.messages
    require messages.len == 4
    check messages[^2].blocks[0].isForm == false
    let form = messages[^1]
    check form.blocks[0].isForm and form.blocks[0].overlay
    check form.blocks[0].title.contains(provider.source)
    let blockId = form.blocks[0].id
    check waitFor(provider.respondToInteraction(session, form.id, blockId,
      ChatInteractionResponse(formValues: %*{"name": "x"}))).error.code == "invalid-response"
    check waitFor(provider.respondToInteraction(session, form.id, blockId,
      ChatInteractionResponse(cancelled: true, rejected: true))).error.code == "invalid-response"
    require waitFor(provider.respondToInteraction(session, form.id, blockId,
      ChatInteractionResponse(formValues: %*{"name": "Nev", "includeTests": false}))).isOk
    let reply = parseJson(peer.sent[^1])
    check reply["id"].getInt() == 42
    check reply["result"]["action"].getStr() == "accept"
    check reply["result"]["content"] == %*{"name": "Nev", "includeTests": false}
    check waitFor(provider.respondToInteraction(session, form.id, blockId,
      ChatInteractionResponse(rejected: true))).error.code == "unknown-permission"
    check waitFor(provider.loadSession(session)).value.messages[^1].id == messages[^2].id
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "decline, user cancellation and malformed requests use distinct replies":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    for rejected in [true, false]:
      let id = if rejected: "declined" else: "dismissed"
      require waitFor(provider.receiveSessionForm(formRequest(%id))).isOk
      let item = waitFor(provider.loadSession(session)).value.messages[^1]
      require waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
        ChatInteractionResponse(rejected: rejected, cancelled: not rejected))).isOk
      let reply = parseJson(peer.sent[^1])
      check reply["id"].getStr() == id
      check reply["result"]["action"].getStr() == (if rejected: "decline" else: "cancel")
    let malformed = formRequest(%"invalid")
    malformed["params"]["requestedSchema"]["properties"]["name"]["pattern"] = %"a+"
    require waitFor(provider.receiveSessionForm(malformed)).isOk
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32602
    require waitFor(provider.receiveSessionForm(formRequest(%"unknown", "other"))).isOk
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32002
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "agent and turn cancellation remove forms without affecting another session":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    let prompt = provider.sendPrompt(first, "test")
    require waitFor(provider.receiveSessionForm(formRequest(%"agent", "first"))).isOk
    require waitFor(provider.receiveSessionForm(formRequest(%"turn", "first"))).isOk
    require waitFor(provider.receiveSessionForm(formRequest(%"other", "second"))).isOk
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"agent"}}""")
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32800
    require waitFor(provider.cancelTurn(first)).isOk
    check parseJson(peer.sent[^1])["result"]["action"].getStr() == "cancel"
    check waitFor(provider.loadSession(second)).value.messages.len == 1
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    let item = waitFor(provider.loadSession(second)).value.messages[0]
    require waitFor(provider.respondToInteraction(second, item.id, item.blocks[0].id,
      ChatInteractionResponse(rejected: true))).isOk
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

  test "detach invalidates queued submissions and cancels all forms":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    require waitFor(provider.receiveSessionForm(formRequest(%"one"))).isOk
    require waitFor(provider.receiveSessionForm(formRequest(%"two"))).isOk
    let items = waitFor(provider.loadSession(session)).value.messages
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    let response = provider.respondToInteraction(session, items[1].id, items[1].blocks[0].id,
      ChatInteractionResponse(formValues: %*{"name": "Nev"}))
    provider.detachSessionImpl(provider, session)
    provider.attachSessionImpl(provider, session)
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(response).error.code == "cancelled"
    provider.tick()
    check waitFor(provider.loadSession(session)).value.messages.len == 0
    var cancelled = 0
    for line in peer.sent:
      let wire = parseJson(line)
      if wire{"result", "action"} != nil:
        check wire["result"]["action"].getStr() == "cancel"
        inc cancelled
    check cancelled == 2
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "agent cancellation invalidates a queued form response":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    require waitFor(provider.receiveSessionForm(formRequest(%"form"))).isOk
    let item = waitFor(provider.loadSession(session)).value.messages[0]
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    let response = provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(formValues: %*{"name": "Nev"}))
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"form"}}""")
    provider.tick()
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(response).error.code == "cancelled"
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32800
    check waitFor(provider.loadSession(session)).value.messages.len == 0
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "duplicate IDs and disconnect leave no actionable form":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    require waitFor(provider.receiveSessionForm(formRequest(%7))).isOk
    let item = waitFor(provider.loadSession(session)).value.messages[0]
    check waitFor(provider.receiveSessionForm(formRequest(%7))).error.code == "invalid-response"
    provider.aliveImpl = proc(self: AcpProvider): bool = false
    provider.tick()
    check updates.anyIt(it.kind == ChatMessageRemoved and it.messageId == item.id)
    check waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(rejected: true))).error.code == "disconnected"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

suite "ACP cancellation and permissions":
  test "stdio peer waits for a permission decision":
    let provider = newAcpProvider(AcpProviderConfig(instanceId: "fake-acp-interaction",
      source: "Fake ACP", command: getAppFilename(), args: @["--fake-acp-interaction-peer"]))
    let session = AgentChatSessionRef(sessionId: "process-session", location: getCurrentDir())
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "fake prompt")
    var snapshot: AgentChatSnapshot
    for i in 0 ..< 100:
      provider.tick()
      snapshot = waitFor(provider.loadSession(session)).value
      if snapshot.messages.len > 1:
        break
    require snapshot.messages.len == 2
    let interaction = snapshot.messages[^1]
    check interaction.blocks[0].text.contains("fake")
    require waitFor(provider.respondToInteraction(session, interaction.id,
      interaction.blocks[0].id, ChatInteractionResponse(choiceId: "yes"))).isOk
    require waitFor(prompt).isOk
    check waitFor(provider.loadSession(session)).value.messages.len == 1
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "stdio peer cancels a turn waiting for permission":
    let provider = newAcpProvider(AcpProviderConfig(instanceId: "fake-acp-interaction",
      source: "Fake ACP", command: getAppFilename(), args: @["--fake-acp-interaction-peer"]))
    let session = AgentChatSessionRef(sessionId: "process-session", location: getCurrentDir())
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "fake prompt")
    var snapshot: AgentChatSnapshot
    for i in 0 ..< 100:
      provider.tick()
      snapshot = waitFor(provider.loadSession(session)).value
      if snapshot.messages.len > 1:
        break
    require snapshot.messages.len == 2
    require waitFor(provider.cancelTurn(session)).isOk
    require waitFor(prompt).isOk
    let final = waitFor(provider.loadSession(session)).value
    check final.messages.len == 1
    check final.status.contains("cancelled")
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "permission choices are validated, shared and sent exactly once":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%42))
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "working"}}))
    provider.tick()
    let snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 3
    let interaction = snapshot.messages[^1]
    check interaction.blocks[0].kind == Interaction
    check interaction.blocks[0].overlay
    check interaction.blocks[0].title == "Permission requested: execute"
    check interaction.blocks[0].text.contains("execute")
    check interaction.blocks[0].text.contains("echo example")
    check interaction.blocks[0].choices.len == 3
    check interaction.blocks[0].choices[0].label == "Allow this command"
    check interaction.blocks[0].choices[1].label == "Reject this command"
    check interaction.blocks[0].choices[2].label == "Remember"
    check updates.anyIt(it.kind == ChatMessageInserted and
      it.message.role == Assistant and it.beforeMessageId == interaction.id)
    let blockId = interaction.blocks[0].id
    check waitFor(provider.respondToInteraction(session, interaction.id, blockId,
      ChatInteractionResponse(choiceId: "unknown"))).error.code == "invalid-response"
    check waitFor(provider.respondToInteraction(session, interaction.id, blockId,
      ChatInteractionResponse(choiceId: "deny", formValues: %*{}))).error.code == "invalid-response"
    check peer.sent.len == 3
    provider.detachSessionImpl(provider, session)
    require waitFor(provider.respondToInteraction(session, interaction.id, blockId,
      ChatInteractionResponse(choiceId: "deny"))).isOk
    let reply = parseJson(peer.sent[^1])
    check reply["id"].getInt() == 42
    check reply["result"]["outcome"]["outcome"].getStr() == "selected"
    check reply["result"]["outcome"]["optionId"].getStr() == "deny"
    check waitFor(provider.respondToInteraction(session, interaction.id, blockId,
      ChatInteractionResponse(choiceId: "allow"))).error.code == "unknown-permission"
    check waitFor(provider.loadSession(session)).value.messages.len == 2
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "permission labels fall back to their kind when the name is empty":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"permission"))
    request["params"]["options"].elems.delete(2)
    request["params"]["options"][0]["name"] = %""
    request["params"]["options"][1].delete("name")
    peer.enqueue($request)
    provider.tick()
    let choices = waitFor(provider.loadSession(session)).value.messages[^1].blocks[0].choices
    require choices.len == 3
    check choices[0].label == "Allow once"
    check choices[1].label == "Reject once"
    check choices[2].label == "Allow always (this session)"
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "local always approval matches exact requests only within the session":
    let (provider, peer) = fixture(@[initWithLoad,
      """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    let one = provider.sendPrompt(first, "one")
    let two = provider.sendPrompt(second, "two")
    let original = parseJson(permissionRequest(%"first", "first"))
    original["params"]["options"].elems.delete(2)
    peer.enqueue($original)
    provider.tick()
    check provider.snapshots[first.sessionId].allowedPermissions.len == 0
    check not peer.sent.anyIt(parseJson(it){"result", "outcome"} != nil)
    check peer.permissionToasts.len == 0
    let item = waitFor(provider.loadSession(first)).value.messages[^1]
    require item.blocks[0].choices.len == 3
    let localId = item.blocks[0].choices[^1].id
    check item.blocks[0].choices[^1].label.contains("this session")
    require waitFor(provider.respondToInteraction(first, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: localId))).isOk
    check parseJson(peer.sent[^1])["result"]["outcome"]["optionId"].getStr() == "allow"
    check peer.permissionToasts.len == 0

    let repeat = parseJson($original)
    repeat["id"] = %"repeat"
    repeat["params"]["toolCall"]["toolCallId"] = %"different-tool"
    repeat["params"]["options"][0]["optionId"] = %"new-allow-id"
    peer.blockNext = true
    peer.enqueue($repeat)
    provider.tick()
    require peer.blocked != nil
    check peer.permissionToasts.len == 0
    peer.blocked.complete()
    provider.tick()
    let reply = parseJson(peer.sent[^1])
    check reply["id"].getStr() == "repeat"
    check reply["result"]["outcome"]["optionId"].getStr() == "new-allow-id"
    check peer.permissionToasts == @["Automatically allowed: Run a command"]
    check waitFor(provider.loadSession(first)).value.messages.len == 1

    let changed = parseJson($repeat)
    changed["id"] = %"changed"
    changed["params"]["toolCall"]["rawInput"]["command"] = %"echo different"
    peer.enqueue($changed)
    let other = parseJson($repeat)
    other["id"] = %"other"
    other["params"]["sessionId"] = %"second"
    peer.enqueue($other)
    provider.tick()
    check waitFor(provider.loadSession(first)).value.messages.len == 2
    check waitFor(provider.loadSession(second)).value.messages.len == 2
    require waitFor(provider.cancelTurn(first)).isOk
    require waitFor(provider.cancelTurn(second)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}""")
    peer.enqueue("""{"jsonrpc":"2.0","id":5,"result":{"stopReason":"cancelled"}}""")
    require waitFor(one).isOk
    require waitFor(two).isOk
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

  test "allow once does not enable automatic approval for the next identical request":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"first"))
    request["params"]["options"].elems.delete(2)
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    require waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).isOk
    let sentCount = peer.sent.len
    request["id"] = %"second"
    peer.enqueue($request)
    provider.tick()
    check peer.sent.len == sentCount
    check provider.snapshots[session.sessionId].allowedPermissions.len == 0
    check waitFor(provider.loadSession(session)).value.messages[^1].blocks[0].kind == Interaction
    check peer.permissionToasts.len == 0
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "a local always decision is remembered only after its response succeeds":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"first"))
    request["params"]["options"].elems.delete(2)
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    peer.blockNext = true
    let decision = provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: item.blocks[0].choices[^1].id))
    require peer.blocked != nil
    check not decision.finished()
    check provider.snapshots[session.sessionId].allowedPermissions.len == 0
    request["id"] = %"during-write"
    peer.enqueue($request)
    provider.tick()
    check provider.snapshots[session.sessionId].permissions.len == 2
    check provider.snapshots[session.sessionId].permissions.allIt(not it.automatic)
    peer.blocked.complete()
    require waitFor(decision).isOk
    check provider.snapshots[session.sessionId].allowedPermissions.len == 1
    check peer.permissionToasts.len == 0
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "local approval is unavailable without identifiable input":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"permission"))
    request["params"]["options"].elems.delete(2)
    request["params"]["toolCall"].delete("rawInput")
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    check item.blocks[0].choices.len == 2
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "local option IDs do not collide with agent choices":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"first"))
    request["params"]["options"].elems.delete(2)
    request["params"]["options"][1]["optionId"] = %"__nev_allow_always_0"
    request["params"]["toolCall"]["rawInput"] = %"echo example"
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    let choices = item.blocks[0].choices
    require choices.len == 3
    check choices[2].id != choices[1].id
    require waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: choices[2].id))).isOk
    check parseJson(peer.sent[^1])["result"]["outcome"]["optionId"].getStr() == "allow"
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "cancellation prevents a queued automatic approval":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"first"))
    request["params"]["options"].elems.delete(2)
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    require waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: item.blocks[0].choices[^1].id))).isOk
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    require peer.blocked != nil
    request["id"] = %"automatic"
    peer.enqueue($request)
    provider.tick()
    let cancelling = provider.cancelTurn(session)
    peer.blocked.complete()
    require waitFor(blocker).isOk
    require waitFor(cancelling).isOk
    var found = false
    for line in peer.sent:
      let wire = parseJson(line)
      if wire{"id"} != nil and wire["id"].kind == JString and wire["id"].getStr() == "automatic":
        found = true
        check wire["result"]["outcome"]["outcome"].getStr() == "cancelled"
    check found
    check peer.permissionToasts.len == 0
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "cancelled local approval is not remembered":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    let request = parseJson(permissionRequest(%"first"))
    request["params"]["options"].elems.delete(2)
    peer.enqueue($request)
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    let decision = provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: item.blocks[0].choices[^1].id))
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"first"}}""")
    provider.tick()
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(decision).error.code == "cancelled"
    provider.tick()
    request["id"] = %"again"
    peer.enqueue($request)
    provider.tick()
    let again = waitFor(provider.loadSession(session)).value.messages[^1]
    check again.blocks[0].choices[^1].label.contains("this session")
    require waitFor(provider.cancelTurn(session)).isOk
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "cancelling a turn cancels all permissions and waits for final updates":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    check waitFor(provider.cancelTurn(session)).error.code == "no-active-turn"
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"first"))
    peer.enqueue(permissionRequest(%"second"))
    provider.tick()
    let snapshot = waitFor(provider.loadSession(session)).value
    require snapshot.messages.len == 3
    let permission = snapshot.messages[1]
    require waitFor(provider.cancelTurn(session)).isOk
    require waitFor(provider.cancelTurn(session)).isOk
    check not prompt.finished()
    require peer.sent.len == 6
    let cancel = parseJson(peer.sent[3])
    check cancel["method"].getStr() == "session/cancel"
    check not cancel.hasKey("id")
    check cancel["params"]["sessionId"].getStr() == "session"
    for index in 4 .. 5:
      check parseJson(peer.sent[index])["result"]["outcome"]["outcome"].getStr() == "cancelled"
    check waitFor(provider.respondToInteraction(session, permission.id, permission.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).error.code == "unknown-permission"
    peer.enqueue(update("agent_message_chunk", %*{"content": {"type": "text", "text": "final"}}))
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    let final = waitFor(provider.loadSession(session)).value
    check final.messages.len == 2
    check final.messages[^1].blocks[0].text == "final"
    check final.activity == ChatActivityIdle
    check final.status.contains("cancelled")
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "a queued turn can be cancelled without sending it":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}""",
      """{"jsonrpc":"2.0","id":3,"result":{}}"""])
    let first = AgentChatSessionRef(sessionId: "first", location: firstCwd)
    let second = AgentChatSessionRef(sessionId: "second", location: secondCwd)
    provider.attachSessionImpl(provider, first)
    provider.attachSessionImpl(provider, second)
    require waitFor(provider.loadSession(first)).isOk
    require waitFor(provider.loadSession(second)).isOk
    peer.blockNext = true
    let running = provider.sendPrompt(first, "one")
    let queued = provider.sendPrompt(second, "two")
    require waitFor(provider.cancelTurn(second)).isOk
    peer.blocked.complete()
    require waitFor(queued).isOk
    check peer.sent.len == 4
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}""")
    require waitFor(running).isOk
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)
    provider.shutdownImpl(provider)

  test "agent-cancelled and malformed requests cannot be approved":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"permission"))
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"permission"}}""")
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32800
    check waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).error.code == "unknown-permission"
    let malformed = parseJson(permissionRequest(%"invalid"))
    malformed["params"]["options"][0]["kind"] = %"unknown"
    peer.enqueue($malformed)
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32602
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "cancellation prevents a queued approval from being written":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"permission"))
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    require peer.blocked != nil
    let decision = provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))
    let cancelling = provider.cancelTurn(session)
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(decision).error.code == "cancelled"
    require waitFor(cancelling).isOk
    var selected = 0
    var cancelled = 0
    for line in peer.sent:
      let wire = parseJson(line)
      if wire{"result", "outcome", "outcome"} != nil:
        if wire["result"]["outcome"]["outcome"].getStr() == "selected":
          inc selected
        elif wire["result"]["outcome"]["outcome"].getStr() == "cancelled":
          inc cancelled
    check selected == 0
    check cancelled == 1
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "agent cancellation invalidates an approval waiting for the writer":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"permission"))
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    peer.blockNext = true
    let blocker = provider.sendMessage(%*{"jsonrpc": "2.0", "method": "test/block"})
    let decision = provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))
    peer.enqueue("""{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":"permission"}}""")
    provider.tick()
    peer.blocked.complete()
    require waitFor(blocker).isOk
    check waitFor(decision).error.code == "cancelled"
    provider.tick()
    check parseJson(peer.sent[^1])["error"]["code"].getInt() == -32800
    peer.enqueue("""{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}""")
    require waitFor(prompt).isOk
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "disconnect removes pending permission overlays":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    var updates: seq[AgentChatUpdate]
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}: updates.add update)
    let prompt = provider.sendPrompt(session, "test")
    peer.enqueue(permissionRequest(%"permission"))
    provider.tick()
    let item = waitFor(provider.loadSession(session)).value.messages[^1]
    provider.aliveImpl = proc(self: AcpProvider): bool = false
    check waitFor(prompt).error.code == "disconnected"
    check updates.anyIt(it.kind == ChatMessageRemoved and it.messageId == item.id)
    check updates[^1].presentationStatus == ChatDisconnected
    check waitFor(provider.respondToInteraction(session, item.id, item.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).error.code == "disconnected"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

  test "closed process input fails cancellation without claiming success":
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, session)
    require waitFor(provider.loadSession(session)).isOk
    let prompt = provider.sendPrompt(session, "test")
    peer.closedInput = true
    check waitFor(provider.cancelTurn(session)).error.code == "disconnected"
    check waitFor(prompt).error.code == "disconnected"
    provider.detachSessionImpl(provider, session)
    provider.shutdownImpl(provider)

if getEnv("NEV_ACP_LOAD_SMOKE") == "1":
  suite "ACP live history smoke":
    test "loads an existing Copilot session without submitting a prompt":
      let cwd = getEnv("NEV_ACP_SMOKE_CWD")
      require cwd.len > 0 and cwd.isAbsolute and dirExists(cwd)
      let provider = newAcpProvider(AcpProviderConfig(instanceId: "load-smoke",
        source: "Load smoke", command: getEnv("NEV_COPILOT_CLI_PATH", "copilot"),
        args: @["--acp", "--stdio"]))
      defer: provider.shutdownImpl(provider)
      let page = waitFor provider.listSessions("", 50)
      require page.isOk
      var session: AgentChatSessionRef
      for item in page.value.sessions:
        if item.location.normalizedPath == cwd.normalizedPath:
          session = AgentChatSessionRef(sessionId: item.id, location: item.location)
          break
      require session.sessionId.len > 0
      provider.attachSessionImpl(provider, session)
      let loaded = waitFor provider.loadSession(session)
      if loaded.isErr:
        echo "History load error: ", loaded.error.code, " ", loaded.error.message
      require loaded.isOk
      check loaded.value.usage.models.len > 0

if getEnv("NEV_ACP_LIVE_SMOKE") == "1":
  suite "ACP live smoke":
    test "two sessions overlap, cancel, and handle a permission":
      let cwd = getEnv("NEV_ACP_SMOKE_CWD")
      require cwd.len > 0 and cwd.isAbsolute and dirExists(cwd)
      let provider = newAcpProvider(AcpProviderConfig(instanceId: "live-smoke",
        source: "Live smoke", command: getEnv("NEV_COPILOT_CLI_PATH", "copilot"),
        args: @["--acp", "--stdio"]))
      defer: provider.shutdownImpl(provider)
      let firstCreated = waitFor(provider.createSession(cwd))
      require firstCreated.isOk
      let secondCreated = waitFor(provider.createSession(cwd))
      require secondCreated.isOk
      let first = AgentChatSessionRef(sessionId: firstCreated.value.id, location: cwd)
      let second = AgentChatSessionRef(sessionId: secondCreated.value.id, location: cwd)
      provider.attachSessionImpl(provider, first)
      provider.attachSessionImpl(provider, second)
      let one = provider.sendPrompt(first, "Write the numbers from 1 through 1000.")
      let two = provider.sendPrompt(second,
        "Use your shell tool to run echo NEV_ACP_SMOKE without changing files, then report the result.")
      var firstProgressWhileBoth = false
      var secondProgressWhileBoth = false
      discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
        {.cast(gcsafe).}:
          if not one.finished() and not two.finished() and
              update.kind in {ChatMessageInserted, ChatMessageUpdated} and
              update.message.role in {Assistant, System}:
            if update.sessionId == first.sessionId:
              firstProgressWhileBoth = true
            elif update.sessionId == second.sessionId:
              secondProgressWhileBoth = true)
      check not one.finished() and not two.finished()
      let started = epochTime()
      var cancelled = false
      var permissionSeen = false
      while epochTime() - started < 90 and (not one.finished() or not two.finished()):
        if not cancelled and epochTime() - started >= 6 and not one.finished():
          let result = waitFor(provider.cancelTurn(first))
          cancelled = result.isOk
        let state = provider.snapshots.getOrDefault(second.sessionId)
        if state != nil and state.permissions.len > 0 and not permissionSeen:
          permissionSeen = true
          let permission = state.permissions[0]
          for choice in permission.message.blocks[0].choices:
            if choice.label.startsWith("Reject"):
              let result = waitFor(provider.respondToInteraction(second, permission.message.id,
                permission.message.blocks[0].id, ChatInteractionResponse(choiceId: choice.id)))
              check result.isOk
              break
        try:
          waitFor sleepAsync(50)
        except CancelledError:
          raiseAssert("Live smoke wait was cancelled")
      echo "Live smoke: cancel sent=", cancelled, ", permission received=", permissionSeen,
        ", first completed=", one.finished(), ", second completed=", two.finished(),
        ", first progress while both pending=", firstProgressWhileBoth,
        ", second progress while both pending=", secondProgressWhileBoth
      check cancelled
      check permissionSeen
      check one.finished()
      check two.finished()
      if one.finished():
        let outcome = waitFor(one)
        if outcome.isErr:
          echo "First prompt error: ", outcome.error.code, " ", outcome.error.message
        check outcome.isOk
      if two.finished():
        let outcome = waitFor(two)
        if outcome.isErr:
          echo "Second prompt error: ", outcome.error.code, " ", outcome.error.message
        check outcome.isOk

proc copilotMeta(agentId: string): JsonNode =
  %*{"github.com/copilot": {"agentId": agentId}}

suite "ACP standard subagents":
  proc announce(fields: JsonNode, sessionId = "session", child = "child-1"): string =
    fields["sessionId"] = %child
    update("subagent_update", fields, sessionId)

  proc ready(lines: seq[string]):
      tuple[provider: AcpProvider, peer: FakeConnection]
      {.raises: [CatchableError].} =
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    doAssert waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).isOk
    provider.attachSessionImpl(provider, AgentChatSessionRef(sessionId: "session", location: firstCwd))
    for line in lines:
      peer.enqueue(line)
    provider.tick()
    (provider, peer)

  proc snapshotOf(provider: AcpProvider, id: string): AgentChatSnapshot
      {.raises: [CatchableError].} =
    waitFor(provider.loadSession(AgentChatSessionRef(sessionId: id, location: firstCwd))).value

  test "announced children stream into read-only sessions with patched state":
    let (provider, peer) = ready(@[
      announce(%*{"title": "Tests", "description": "Runs tests", "capabilities": {"cancel": {}},
        "state": {"state": "running"}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "working"}}, "child-1")])
    var parent = snapshotOf(provider, "session")
    require parent.subagents.len == 1
    check parent.subagents[0].title == "Tests"
    check parent.subagents[0].description == "Runs tests"
    check parent.subagents[0].state == SubagentRunning
    check parent.subagents[0].canCancel
    check parent.messages.len == 0
    var child = snapshotOf(provider, "child-1")
    check child.parentSessionId == "session"
    check child.canCancel
    check child.activity == ChatActivityActive
    require child.messages.len == 1
    check child.messages[0].blocks[0].text == "working"
    # Omitted fields keep their value; capabilities and state are replaced as a whole.
    peer.enqueue(announce(%*{"title": "Renamed"}))
    peer.enqueue(announce(%*{"capabilities": nil, "state": {"state": "idle", "stopReason": "error"}}))
    provider.tick()
    parent = snapshotOf(provider, "session")
    check parent.subagents[0].title == "Renamed"
    check parent.subagents[0].description == "Runs tests"
    check parent.subagents[0].state == SubagentFailed
    check not parent.subagents[0].canCancel
    check waitFor(provider.cancelTurn(AgentChatSessionRef(
      sessionId: "child-1", location: firstCwd))).isErr
    provider.shutdownImpl(provider)

  test "cancelling a child sends only session/cancel":
    let (provider, peer) = ready(@[announce(%*{"capabilities": {"cancel": {}}})])
    let child = AgentChatSessionRef(sessionId: "child-1", location: firstCwd)
    let before = peer.sent.len
    require waitFor(provider.cancelTurn(child)).isOk
    require peer.sent.len == before + 1
    let sent = parseJson(peer.sent[^1])
    check sent["method"].getStr() == "session/cancel"
    check sent["params"]["sessionId"].getStr() == "child-1"
    provider.shutdownImpl(provider)

  test "requests for a child are never sent":
    let (provider, peer) = ready(@[announce(%*{"capabilities": {"cancel": {}}})])
    let child = AgentChatSessionRef(sessionId: "child-1", location: firstCwd)
    let before = peer.sent.len
    check waitFor(provider.sendPrompt(child, "hi")).isErr
    check waitFor(provider.setModel(child, "model")).isErr
    check waitFor(provider.setMode(child, "mode")).isErr
    check waitFor(provider.setConfigOption(child, "id", "value")).isErr
    check peer.sent.len == before
    provider.shutdownImpl(provider)

  test "session messages are attributed to their sender":
    let (provider, _) = ready(@[
      announce(%*{"title": "Tests"}),
      update("session_message", %*{"messageId": "m1", "senderSessionId": "session",
        "recipientSessionId": "child-1",
        "content": [{"type": "text", "text": "Find the bug."}]}, "child-1"),
      update("session_message", %*{"messageId": "m2", "senderSessionId": "child-1",
        "recipientSessionId": "session", "content": [{"type": "text", "text": "Found"}]}),
      update("session_message_chunk", %*{"messageId": "m2", "senderSessionId": "child-1",
        "content": {"type": "text", "text": " it."}})])
    let child = snapshotOf(provider, "child-1")
    require child.messages.len == 1
    check child.messages[0].role == System
    check child.messages[0].blocks[0].text == "Find the bug."
    let parent = snapshotOf(provider, "session")
    require parent.messages.len == 1
    check parent.messages[0].author == "From Tests"
    check parent.messages[0].blocks[0].text == "Found it."
    provider.shutdownImpl(provider)

  test "state and capabilities replayed by session/load are historical":
    let (provider, _) = fixture(@[initWithLoad,
      announce(%*{"title": "Tests", "capabilities": {"cancel": {}},
        "state": {"state": "running"}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "old"}}, "child-1"),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].state == SubagentUnknown
    check not parent.subagents[0].canCancel
    check snapshotOf(provider, "child-1").messages.len == 1
    provider.shutdownImpl(provider)

  test "a child cannot change parent, collide with a session or exceed the limit":
    let (provider, peer) = ready(@[
      announce(%*{"title": "One"}),
      announce(%*{"title": "Self"}, "session", "session"),
      announce(%*{"title": "Hijack"}, "child-1", "child-1")])
    var parent = snapshotOf(provider, "session")
    require parent.subagents.len == 1
    check parent.subagents[0].title == "One"
    # Nesting works: a child announces its own child.
    peer.enqueue(announce(%*{"title": "Nested"}, "child-1", "child-2"))
    provider.tick()
    check snapshotOf(provider, "child-1").subagents.len == 1
    check snapshotOf(provider, "child-2").parentSessionId == "child-1"
    # Announcing the nested child from the root must not move it.
    peer.enqueue(announce(%*{"title": "Moved"}, "session", "child-2"))
    provider.tick()
    parent = snapshotOf(provider, "session")
    check parent.subagents.len == 1
    check snapshotOf(provider, "child-2").parentSessionId == "child-1"
    provider.shutdownImpl(provider)

  test "child permission requests are actionable in the child":
    let (provider, peer) = ready(@[announce(%*{"title": "Tests"}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "x"}}, "child-1"),
      permissionRequest(%"child-permission", "child-1")])
    let child = AgentChatSessionRef(sessionId: "child-1", location: firstCwd)
    let snapshot = snapshotOf(provider, "child-1")
    require snapshot.messages.len == 2
    let permission = snapshot.messages[^1]
    check permission.blocks[0].kind == Interaction
    let before = peer.sent.len
    require waitFor(provider.respondToInteraction(child, permission.id, permission.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).isOk
    let reply = parseJson(peer.sent[^1])
    check peer.sent.len == before + 1
    check reply["id"].getStr() == "child-permission"
    check reply["result"]["outcome"]["optionId"].getStr() == "allow"
    provider.shutdownImpl(provider)

  test "tool call session content links to the child":
    let (provider, _) = ready(@[announce(%*{"title": "Tests"}),
      update("tool_call", %*{"toolCallId": "spawn", "title": "Delegate", "status": "pending",
        "content": [{"type": "session", "sessionId": "child-1"}]})])
    let parent = snapshotOf(provider, "session")
    require parent.messages.len == 1
    check parent.messages[0].blocks[0].sessionLink == "child-1"
    provider.shutdownImpl(provider)

suite "ACP Copilot subagents":
  proc spawnUpdates(): seq[string] =
    @[update("tool_call", %*{"toolCallId": "spawn", "title": "Count docs", "kind": "other",
        "status": "pending", "rawInput": {"agent_type": "explore", "mode": "background",
        "description": "Count docs files", "prompt": "Count the files."}}),
      update("tool_call_update", %*{"toolCallId": "spawn", "status": "completed",
        "content": [{"type": "content", "content": {"type": "text",
        "text": "Agent started in background with agent_id: abc-123. You'll be notified."}}]})]

  proc childUpdates(): seq[string] =
    @[update("tool_call", %*{"toolCallId": "child-tool", "title": "Count", "status": "pending",
        "_meta": copilotMeta("abc-123")}),
      update("tool_call_update", %*{"toolCallId": "child-tool", "status": "completed",
        "_meta": copilotMeta("abc-123")}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "23"},
        "_meta": copilotMeta("abc-123")})]

  proc loaded(lines: seq[string]):
      tuple[provider: AcpProvider, peer: FakeConnection, updates: ref seq[AgentChatUpdate]]
      {.raises: [CatchableError].} =
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    doAssert waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).isOk
    var updates = new(seq[AgentChatUpdate])
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      {.cast(gcsafe).}:
        updates[].add update)
    for line in lines:
      peer.enqueue(line)
    provider.tick()
    (provider, peer, updates)

  test "tagged updates form a read-only child session and stay out of the parent":
    let (provider, _, updates) = loaded(spawnUpdates() & childUpdates())
    let session = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    let parent = waitFor(provider.loadSession(session)).value
    check parent.messages.len == 1
    require parent.subagents.len == 1
    let agent = parent.subagents[0]
    check agent.title == "Count docs files"
    check agent.role == "explore"
    check agent.state == SubagentRunning
    check agent.spawnMessageId == parent.messages[0].id
    check parent.messages[0].blocks[0].sessionLink == agent.sessionId
    let child = waitFor(provider.loadSession(AgentChatSessionRef(
      sessionId: agent.sessionId, location: firstCwd))).value
    check child.parentSessionId == "session"
    require child.messages.len == 3
    check child.messages[0].role == User
    check child.messages[0].blocks[0].text == "Count the files."
    check child.messages[1].blocks[0].title == "Count"
    check child.messages[1].blocks[0].stepStatus == StepCompleted
    check child.messages[2].blocks[0].text == "23"
    check child.activity == ChatActivityActive
    var prompt = waitFor(provider.sendPrompt(AgentChatSessionRef(
      sessionId: agent.sessionId, location: firstCwd), "hi"))
    check prompt.isErr
    check updates[].anyIt(it.kind == ChatSubagentsUpdated and it.sessionId == "session")
    provider.shutdownImpl(provider)

  test "children seen before the spawn result are matched afterwards":
    let (provider, _, _) = loaded(childUpdates() & spawnUpdates())
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].title == "Count docs files"
    let child = waitFor(provider.loadSession(AgentChatSessionRef(
      sessionId: parent.subagents[0].sessionId, location: firstCwd))).value
    require child.messages.len == 3
    check child.messages[0].blocks[0].text == "Count the files."
    check child.messages[2].blocks[0].text == "23"
    provider.shutdownImpl(provider)

  test "read_agent reports the subagent state":
    let (provider, peer, updates) = loaded(spawnUpdates() & childUpdates())
    peer.enqueue(update("tool_call", %*{"toolCallId": "read", "title": "read_agent",
      "status": "pending", "rawInput": {"agent_id": "abc-123"}}))
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "read", "status": "completed",
      "content": [{"type": "content", "content": {"type": "text", "text":
      "Agent is idle (waiting for messages). agent_id: abc-123, agent_type: explore, status: idle, elapsed: 3s"}}]}))
    provider.tick()
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].state == SubagentIdle
    let child = waitFor(provider.loadSession(AgentChatSessionRef(
      sessionId: parent.subagents[0].sessionId, location: firstCwd))).value
    check child.activity == ChatActivityIdle
    check updates[].anyIt(it.kind == ChatActivityUpdated and it.activity == ChatActivityIdle)
    provider.shutdownImpl(provider)

  test "a blocking spawn is matched to its only child and finishes with its tool call":
    let (provider, peer, _) = loaded(@[
      update("tool_call", %*{"toolCallId": "spawn", "title": "Explore", "status": "pending",
        "rawInput": {"agent_type": "explore", "mode": "sync", "description": "Explore",
        "prompt": "Look around."}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "done"},
        "_meta": copilotMeta("sync-1")})])
    var parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].title == "Explore"
    check parent.subagents[0].state == SubagentRunning
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "spawn", "status": "completed"}))
    provider.tick()
    parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    check parent.subagents[0].state == SubagentIdle
    provider.shutdownImpl(provider)

  test "a replayed blocking subagent is matched and finished":
    let (provider, _) = fixture(@[initWithLoad,
      update("tool_call", %*{"toolCallId": "spawn", "title": "Explore", "status": "pending",
        "rawInput": {"agent_type": "explore", "mode": "sync", "description": "Explore",
        "prompt": "Look around."}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "done"},
        "_meta": copilotMeta("sync-1")}),
      update("tool_call_update", %*{"toolCallId": "spawn", "status": "completed"}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].title == "Explore"
    check parent.subagents[0].state == SubagentIdle
    provider.shutdownImpl(provider)

  test "a subagent-backed tool is bound to its own tool call and ends with it":
    let (provider, peer, _) = loaded(@[
      update("tool_call", %*{"toolCallId": "toolu_01", "title": "search_code_subagent / query",
        "status": "pending", "rawInput": {"query": "x"}}),
      update("tool_call", %*{"toolCallId": "inner", "title": "grep", "status": "pending",
        "_meta": copilotMeta("toolu_01")})])
    var parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].title == "search_code_subagent / query"
    check parent.subagents[0].state == SubagentRunning
    check parent.messages[0].blocks[0].sessionLink == parent.subagents[0].sessionId
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "toolu_01", "status": "completed"}))
    provider.tick()
    parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    check parent.subagents[0].state == SubagentIdle
    provider.shutdownImpl(provider)

  test "a replayed subagent-backed tool is not left running":
    let (provider, _) = fixture(@[initWithLoad,
      update("tool_call", %*{"toolCallId": "toolu_01", "title": "search", "status": "pending",
        "rawInput": {"query": "x"}}),
      update("tool_call", %*{"toolCallId": "inner", "title": "grep", "status": "pending",
        "_meta": copilotMeta("toolu_01")}),
      update("tool_call_update", %*{"toolCallId": "toolu_01", "status": "completed"}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].state == SubagentIdle
    provider.shutdownImpl(provider)

  test "a permission for a child's tool call is also shown in and answerable from the child":
    let (provider, peer, _) = loaded(spawnUpdates() & childUpdates() & @[
      update("tool_call", %*{"toolCallId": "t", "title": "Run", "status": "pending",
        "_meta": copilotMeta("abc-123")})])
    let parentRef = AgentChatSessionRef(sessionId: "session", location: firstCwd)
    provider.attachSessionImpl(provider, parentRef)
    var parent = waitFor(provider.loadSession(parentRef)).value
    let childRef = AgentChatSessionRef(sessionId: parent.subagents[0].sessionId, location: firstCwd)
    # The permission is only accepted during a turn, so start one first.
    let prompt = provider.sendPrompt(parentRef, "go")
    peer.enqueue(permissionRequest(%"child-permission"))
    provider.tick()
    parent = waitFor(provider.loadSession(parentRef)).value
    var child = waitFor(provider.loadSession(childRef)).value
    require parent.messages[^1].blocks[0].kind == Interaction
    require child.messages[^1].blocks[0].kind == Interaction
    check parent.messages[^1].id == child.messages[^1].id
    let permission = child.messages[^1]
    let before = peer.sent.len
    require waitFor(provider.respondToInteraction(childRef, permission.id, permission.blocks[0].id,
      ChatInteractionResponse(choiceId: "allow"))).isOk
    check peer.sent.len == before + 1
    parent = waitFor(provider.loadSession(parentRef)).value
    child = waitFor(provider.loadSession(childRef)).value
    check parent.messages[^1].blocks[0].kind != Interaction
    check child.messages[^1].blocks[0].kind != Interaction
    discard prompt
    provider.shutdownImpl(provider)

  test "untagged updates and unrelated agents are unaffected":
    let (provider, _, _) = loaded(@[
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "hello"}})])
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    check parent.subagents.len == 0
    check parent.messages.len == 1
    provider.shutdownImpl(provider)

proc ocMeta(id: string, parentId = "session", title = ""): JsonNode =
  %*{"opencode/child-session": {"id": id, "parentID": parentId, "depth": 1, "title": title}}

suite "ACP OpenCode subagents":
  proc spawn(toolId, description: string, status = "in_progress"): seq[string] =
    @[update("tool_call", %*{"toolCallId": toolId, "name": "subagent", "title": "subagent",
        "kind": "think", "status": "pending", "rawInput": {}}),
      update("tool_call_update", %*{"toolCallId": toolId, "status": status, "kind": "think",
        "rawInput": {"agent": "general", "description": description,
        "prompt": "Prompt for " & description}})]

  proc childText(id, title, text: string, parentId = "session"): string =
    update("agent_message_chunk", %*{"content": {"type": "text", "text": text},
      "_meta": ocMeta(id, parentId, title)})

  proc childTool(id, title: string): string =
    update("tool_call", %*{"toolCallId": id & ":call", "title": "read", "status": "pending",
      "_meta": ocMeta(id, "session", title)})

  proc loaded(lines: seq[string]): (AcpProvider, FakeConnection) {.raises: [CatchableError].} =
    let (provider, peer) = fixture(@[initWithLoad, """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    doAssert waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).isOk
    for line in lines:
      peer.enqueue(line)
    provider.tick()
    (provider, peer)

  proc parentOf(provider: AcpProvider): AgentChatSnapshot {.raises: [CatchableError].} =
    waitFor(provider.loadSession(AgentChatSessionRef(sessionId: "session", location: firstCwd))).value

  proc sessionOf(provider: AcpProvider, id: string): AgentChatSnapshot
      {.raises: [CatchableError].} =
    waitFor(provider.loadSession(AgentChatSessionRef(sessionId: id, location: firstCwd))).value

  test "tagged child updates form a child session bound to the spawn call":
    let (provider, _) = loaded(spawn("spawn", "Find files") &
      @[childText("c1", "Find files", "hello"), childTool("c1", "Find files")])
    let parent = parentOf(provider)
    check parent.messages.len == 1
    require parent.subagents.len == 1
    let agent = parent.subagents[0]
    check agent.title == "Find files"
    check agent.role == "general"
    check agent.state == SubagentRunning
    check agent.spawnMessageId == parent.messages[0].id
    check parent.messages[0].blocks[0].sessionLink == agent.sessionId
    let child = sessionOf(provider, agent.sessionId)
    check child.parentSessionId == "session"
    require child.messages.len == 3
    check child.messages[0].role == User
    check child.messages[0].blocks[0].text == "Prompt for Find files"
    check child.messages[1].blocks[0].text == "hello"
    provider.shutdownImpl(provider)

  test "children seen before the spawn call are matched and the state ends with it":
    let (provider, peer) = loaded(@[childText("c1", "Find files", "hello"),
      childText("c2", "Other", "x")] & spawn("s1", "Other") & spawn("s2", "Find files"))
    var parent = parentOf(provider)
    require parent.subagents.len == 2
    check parent.subagents[0].title == "Find files"
    check parent.subagents[0].role == "general"
    check parent.messages[1].blocks[0].sessionLink == parent.subagents[0].sessionId
    check parent.messages[0].blocks[0].sessionLink == parent.subagents[1].sessionId
    check sessionOf(provider, parent.subagents[0].sessionId).messages[0].blocks[0].text ==
      "Prompt for Find files"
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "s2", "status": "completed"}))
    peer.enqueue(update("tool_call_update", %*{"toolCallId": "s1", "status": "failed"}))
    provider.tick()
    parent = parentOf(provider)
    check parent.subagents[0].state == SubagentIdle
    check parent.subagents[1].state == SubagentFailed
    check sessionOf(provider, parent.subagents[0].sessionId).activity == ChatActivityIdle
    provider.shutdownImpl(provider)

  test "nested children attach to the child named by parentID":
    let (provider, _) = loaded(@[childText("c1", "Outer", "a"),
      childText("c2", "Inner", "b", "c1")])
    let parent = parentOf(provider)
    require parent.subagents.len == 1
    let outer = sessionOf(provider, parent.subagents[0].sessionId)
    require outer.subagents.len == 1
    check outer.subagents[0].title == "Inner"
    check outer.subagents[0].parentSessionId == parent.subagents[0].sessionId
    check sessionOf(provider, outer.subagents[0].sessionId).parentSessionId ==
      parent.subagents[0].sessionId
    provider.shutdownImpl(provider)

  test "a replayed spawn finishes its child and malformed tags are ignored":
    let (provider, _) = fixture(@[initWithLoad,
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "bad"},
        "_meta": {"opencode/child-session": {"id": 5, "parentID": []}}}),
      update("agent_message_chunk", %*{"content": {"type": "text", "text": "bad"},
        "_meta": {"opencode/child-session": "x"}})] &
      @[childText("c1", "Find files", "hello")] & spawn("spawn", "Find files", "completed") &
      @["""{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let parent = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd))).value
    require parent.subagents.len == 1
    check parent.subagents[0].state == SubagentIdle
    provider.shutdownImpl(provider)

