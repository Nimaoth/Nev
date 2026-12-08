discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib --path:modules $options $file"
"""

include ../../modules/agent_chat_acp
import std/[sequtils, tempfiles, unittest]
import misc/event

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

when defined(windows):
  const firstCwd = "C:\\work"
  const secondCwd = "C:\\other"
else:
  const firstCwd = "/work"
  const secondCwd = "/other"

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

suite "ACP history replay":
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
      update("user_message_chunk", %*{"content": {"type": "image", "data": "ignored"}}),
      update("plan", %*{"entries": [{"content": "first", "status": "pending"}]}),
      update("plan", %*{"entries": [{"content": "second", "status": "completed"}]}),
      """{"jsonrpc":"2.0","id":2,"result":{}}"""])
    let result = waitFor(provider.loadSession(
      AgentChatSessionRef(sessionId: "session", location: firstCwd)))
    require result.isOk
    require result.value.messages.len == 2
    check result.value.messages[0].blocks[0].text == "[Image not displayed]"
    check result.value.messages[1].blocks[0].text == "[completed] second"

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
    check waitFor(provider.listSessions("", 50)).error.code == "prompt-pending"
    check waitFor(provider.loadSession(AgentChatSessionRef(
      sessionId: "other", location: secondCwd))).error.code == "prompt-pending"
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
    let running = provider.sendPrompt(first, "one")
    let queued = provider.sendPrompt(second, "two")
    check not queued.finished()
    provider.detachSessionImpl(provider, second)
    provider.attachSessionImpl(provider, second)
    peer.enqueue("""{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}""")
    require waitFor(running).isOk
    check waitFor(queued).error.code == "disconnected"
    check peer.sent.len == 4
    check waitFor(provider.loadSession(second)).value.messages.len == 0
    provider.detachSessionImpl(provider, first)
    provider.detachSessionImpl(provider, second)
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
    check interaction.blocks[0].choices[2].label.contains("Allow always")
    check updates.anyIt(it.kind == ChatMessageInserted and
      it.message.role == Assistant and it.beforeMessageId == interaction.id)
    let blockId = interaction.blocks[0].id
    check waitFor(provider.respondToInteraction(session, interaction.id, blockId,
      ChatInteractionResponse(choiceId: "unknown"))).error.code == "invalid-response"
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
    let running = provider.sendPrompt(first, "one")
    let queued = provider.sendPrompt(second, "two")
    require waitFor(provider.cancelTurn(second)).isOk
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
