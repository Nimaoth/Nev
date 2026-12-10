discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib --path:modules $options $file"
"""

when defined(nevOpencodeProvider):
  include ../../modules/opencode_provider
  import std/unittest
  import misc/event

  proc fixtureProvider(pages: seq[Result[string, AgentChatError]]):
      tuple[provider: OpenCodeProvider, urls: ref seq[string]] =
    let urls = new(seq[string])
    let provider = newOpenCodeProvider("http://fixture.invalid/")
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
          Future[Result[string, AgentChatError]] {.async: (raises: []).} =
        if url.endsWith("/api/session/active"):
          return Result[string, AgentChatError].ok("""{"data":{}}""")
        if url.endsWith("/permission"):
          return Result[string, AgentChatError].ok("""{"data":[]}""")
        urls[].add url
        return pages[min(urls[].high, pages.high)]
    (provider, urls)

  proc setServiceFixture(provider: OpenCodeProvider, body: string) =
    provider.readServiceImpl = proc(path: string): Result[string, AgentChatError] =
      Result[string, AgentChatError].ok(body)

  proc discoveryFixture(registration: string, pages: seq[Result[string, AgentChatError]]):
      tuple[provider: OpenCodeProvider, urls: ref seq[string]] =
    result = fixtureProvider(pages)
    result.provider.discoverService = true
    result.provider.baseUrl = ""
    result.provider.setServiceFixture(registration)

  const serviceFixture = """{"url":"http://127.0.0.1:12345",
    "pid":42,"version":"2.fixture","password":"synthetic-service-auth"}"""
  const infoFixture = """{"pid":42,"version":"2.fixture"}"""
  const promptReceipt = """{"data":{"id":"queued-user","sessionID":"session /+&",
    "type":"user","payload":{"text":"Fixture prompt"}}}"""

  proc captureUpdates(provider: OpenCodeProvider): ref seq[AgentChatUpdate] =
    let updates = new(seq[AgentChatUpdate])
    discard provider.onUpdate.subscribe(proc(update: AgentChatUpdate) =
      updates[].add update)
    updates

  proc setPostFixture(provider: OpenCodeProvider, response: Result[string, AgentChatError]):
      ref seq[tuple[url, body: string]] =
    let requests = new(seq[tuple[url, body: string]])
    provider.postJsonImpl = proc(provider: OpenCodeProvider, url, body: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      requests[].add (url, body)
      return response
    requests

  proc pendingFixture(): tuple[provider: OpenCodeProvider,
      pending: Future[Result[string, AgentChatError]].Raising([]), calls: ref int] =
    let provider = newOpenCodeProvider("http://fixture.invalid")
    let pending = Future[Result[string, AgentChatError]].Raising([]).init(
      "pending", {FutureFlag.OwnCancelSchedule})
    pending.cancelCallback = nil
    let calls = new(int)
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      inc calls[]
      return await pending
    provider.postJsonImpl = proc(provider: OpenCodeProvider, url, body: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      inc calls[]
      return await pending
    (provider, pending, calls)

  proc activityFixture(responses: seq[Result[string, AgentChatError]]):
      tuple[provider: OpenCodeProvider, urls: ref seq[string]] =
    let provider = newOpenCodeProvider("http://fixture.invalid")
    let urls = new(seq[string])
    let index = new(int)
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      urls[].add url
      if url.endsWith("/api/session/active"):
        let response = responses[min(index[], responses.high)]
        inc index[]
        return response
      if url.endsWith("/permission"):
        return Result[string, AgentChatError].ok("""{"data":[]}""")
      return Result[string, AgentChatError].ok(
        """{"data":[{"id":"idle","type":"idle","outcome":"succeeded"}]}""")
    (provider, urls)

  proc pendingActivityFixture(): tuple[provider: OpenCodeProvider,
      pending: Future[Result[string, AgentChatError]].Raising([])] =
    let provider = newOpenCodeProvider("http://fixture.invalid")
    let pending = Future[Result[string, AgentChatError]].Raising([]).init(
      "pending activity", {FutureFlag.OwnCancelSchedule})
    pending.cancelCallback = nil
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      if url.endsWith("/api/session/active"):
        return await pending
      if url.endsWith("/permission"):
        return Result[string, AgentChatError].ok("""{"data":[]}""")
      return Result[string, AgentChatError].ok("""{"data":[]}""")
    (provider, pending)

  proc permissionFixture(): tuple[provider: OpenCodeProvider, body: ref string] =
    let provider = newOpenCodeProvider("http://fixture.invalid")
    let body = new(string)
    body[] = """{"data":[{"id":"per /+&","sessionID":"session /+&",
      "action":"shell","resources":["echo hello"],"save":["echo *"],
      "metadata":{"command":"echo hello"}}]}"""
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      if url.endsWith("/permission"):
        return Result[string, AgentChatError].ok(body[])
      if url.endsWith("/active"):
        return Result[string, AgentChatError].ok("""{"data":{}}""")
      return Result[string, AgentChatError].ok("""{"data":[]}""")
    (provider, body)

  proc delayPermissionPoll(provider: OpenCodeProvider):
      Future[Result[string, AgentChatError]].Raising([]) =
    let pending = Future[Result[string, AgentChatError]].Raising([]).init(
      "pending permission poll", {FutureFlag.OwnCancelSchedule})
    pending.cancelCallback = nil
    provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
        Future[Result[string, AgentChatError]] {.async: (raises: []).} =
      if url.endsWith("/permission"):
        return await pending
      if url.endsWith("/active"):
        return Result[string, AgentChatError].ok("""{"data":{}}""")
      return Result[string, AgentChatError].ok("""{"data":[]}""")
    pending

  suite "OpenCode provider response mapping":
    test "session pages retain metadata and next cursor":
      let response = """{
        "data": [
          {
            "id": "session-1",
            "title": "Investigate build",
            "location": {"directory": "C:/work/project"},
            "projectID": "project-1",
            "time": {"updated": 1700000000123}
          }
        ],
        "cursor": {"next": "next page"}
      }"""
      let page = parseOpenCodeSessions(response)
      check not page.isErr
      check page.value.sessions.len == 1
      check page.value.sessions[0].id == "session-1"
      check page.value.sessions[0].title == "Investigate build"
      check page.value.sessions[0].location == "C:/work/project"
      check page.value.sessions[0].context == "project-1"
      check page.value.sessions[0].updatedAt == 1700000000.123
      check page.value.nextCursor == "next page"

    test "history keeps order and maps reasoning, text and tool output":
      let response = """{
        "data": [
          {
            "id": "message-user", "type": "user",
            "text": "Please inspect this."
          },
          {
            "id": "message-assistant", "type": "assistant",
            "content": [
              {"type": "reasoning", "text": "Inspecting the project."},
              {"type": "text", "text": "I will inspect the project."},
              {
                "type": "tool",
                "id": "call-read", "name": "read",
                "state": {
                  "status": "completed",
                  "time": {"start": 100000, "end": 105500},
                  "input": {"filePath": "src/main.nim"},
                  "content": [{"type": "text", "text": "module contents"}]
                }
              }
            ]
          }
        ]
      }"""
      let history = parseOpenCodeHistoryPage(response)
      check not history.isErr
      let messages = history.value.messages
      check messages.len == 2
      check messages[0].id == "message-user"
      check messages[0].role == User
      check messages[0].blocks[0].text == "Please inspect this."
      check messages[1].id == "message-assistant"
      check messages[1].role == Assistant
      require messages[1].blocks.len == 3
      check messages[1].blocks[0].kind == Output
      check messages[1].blocks[0].id == "message-assistant-part-0"
      check messages[1].blocks[0].title == "Thinking"
      check messages[1].blocks[0].isThinking
      check messages[1].blocks[0].text == "Inspecting the project."
      check not messages[1].blocks[0].initiallyCollapsed
      check messages[1].blocks[1].text == "I will inspect the project."
      check messages[1].blocks[2].kind == Output
      check messages[1].blocks[2].isThinking
      check messages[1].blocks[2].id == "call-read"
      check messages[1].blocks[2].title == "read"
      check messages[1].blocks[2].stepStatus == StepCompleted
      check messages[1].blocks[2].startedAt == 100
      check messages[1].blocks[2].finishedAt == 105.5
      check "module contents" in messages[1].blocks[2].text

    test "failed tools retain timing without embedding the status in the title":
      let history = parseOpenCodeHistoryPage("""{"data":[{"id":"a","type":"assistant",
        "content":[{"type":"tool","id":"tool","name":"shell","state":{
          "status":"error","time":{"start":100000,"end":102000},"error":"failed"}}]}]}""")
      require history.isOk
      let content = history.value.messages[0].blocks[0]
      check content.title == "shell"
      check content.stepStatus == StepFailed
      check content.startedAt == 100
      check content.finishedAt == 102

    test "empty and multiple reasoning parts retain their original ordering":
      let history = parseOpenCodeHistoryPage("""{"data":[
        {"id":"reply","type":"assistant","content":[
          {"type":"reasoning","text":""},
          {"type":"text","text":"First"},
          {"type":"reasoning","text":"More thinking"},
          {"type":"text","text":"Last"}
        ]}]}""")
      require history.isOk
      let blocks = history.value.messages[0].blocks
      require blocks.len == 3
      check blocks[0].text == "First"
      check blocks[1].id == "reply-part-2"
      check blocks[1].text == "More thinking"
      check blocks[2].text == "Last"

    test "idle events are omitted without hiding other event types":
      let history = parseOpenCodeHistoryPage("""{"data":[
        {"id":"idle-1","type":"idle","outcome":"succeeded"},
        {"id":"user","type":"user","text":"Hello"},
        {"id":"event","type":"model-switched"},
        {"id":"idle-2","type":"idle","outcome":"failed"}]}""")
      require history.isOk
      require history.value.messages.len == 2
      check history.value.messages[0].id == "user"
      check history.value.messages[1].blocks[0].text == "model-switched"

    test "activity parses the authoritative running-session map":
      check parseOpenCodeActivity("""{"data":{}}""", "ses_a").value == ChatActivityIdle
      check parseOpenCodeActivity(
        """{"data":{"ses_a":{"type":"running"}}}""", "ses_a").value == ChatActivityActive
      check parseOpenCodeActivity(
        """{"data":{"ses_other":{"type":"running"}}}""", "ses_a").value == ChatActivityIdle
      check parseOpenCodeActivity("""{"data":{"ses_a":{}}}""", "ses_a").isErr
      check parseOpenCodeActivity("""{"data":[]}""", "ses_a").isErr
      check parseOpenCodeActivity("invalid", "ses_a").isErr

    test "malformed payloads return explicit errors":
      let sessions = parseOpenCodeSessions("""{"data":{}}""")
      let history = parseOpenCodeHistoryPage("""{"data":[{"parts":[]}]}""")
      check sessions.isErr
      check history.isErr
      let invalidJson = parseOpenCodeSessions("""{"data":unexpected-fixture-value}""")
      require invalidJson.isErr
      check "unexpected-fixture-value" notin invalidJson.error.message

    test "provider supports prompts and permission responses":
      let provider = newOpenCodeProvider("http://fixture.invalid")
      check provider.capabilities == {ListSessions, CreateSession, LoadSession, SendPrompt, RespondToInteraction}
      check provider.createSessionImpl != nil
      check provider.sendPromptImpl != nil
      check provider.cancelTurnImpl == nil
      check provider.respondToInteractionImpl != nil
      check provider.forkSessionImpl == nil
      check provider.restoreCheckpointImpl == nil

    test "creates a session at the selected location and validates the receipt":
      let provider = newOpenCodeProvider("http://fixture.invalid")
      when defined(windows):
        let location = "C:\\work\\project"
      else:
        let location = "/work/project"
      let requests = provider.setPostFixture(Result[string, AgentChatError].ok(
        $(%*{"data": {"id": "new", "projectID": "project",
          "location": {"directory": location}}})))
      let created = waitFor agent_chat.createSession(provider, location)
      require created.isOk
      check created.value.id == "new"
      check created.value.location == location
      check created.value.context == "project"
      require requests[].len == 1
      check requests[][0].url == "http://fixture.invalid/api/session"
      check parseJson(requests[][0].body) == %*{"location": {"directory": location}}
      let invalid = waitFor agent_chat.createSession(provider, "relative")
      require invalid.isErr
      check requests[].len == 1
      discard provider.setPostFixture(Result[string, AgentChatError].ok("""{"data":{}}"""))
      let malformed = waitFor agent_chat.createSession(provider, location)
      require malformed.isErr
      check "refresh" in malformed.error.message.toLowerAscii

    test "invalid URL fails before invoking the transport":
      let fixture = fixtureProvider(@[Result[string, AgentChatError].ok("{}")])
      fixture.provider.baseUrl = "file:///fixture"
      let page = waitFor agent_chat.listSessions(fixture.provider, "", 20)
      require page.isErr
      check page.error.code == "invalid-url"
      check fixture.urls[].len == 0

    test "history follows escaped cursors without repeating initial order":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"one","type":"user","text":"First"}],
            "cursor":{"next":"next /+&"}}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"two","type":"assistant","content":[
            {"type":"text","text":"Second"}]}],"cursor":{"next":null}}""")])
      let snapshot = waitFor agent_chat.loadSession(fixture.provider,
        AgentChatSessionRef(sessionId: "session /+&"))
      require snapshot.isOk
      check snapshot.value.messages.len == 2
      check snapshot.value.messages[0].id == "one"
      check snapshot.value.messages[1].id == "two"
      check fixture.urls[] == @[
        "http://fixture.invalid/api/session/session%20%2F%2B%26/message?limit=100&order=asc",
        "http://fixture.invalid/api/session/session%20%2F%2B%26/message?limit=100&cursor=next%20%2F%2B%26"]

    test "repeated history cursor fails instead of looping":
      let fixture = fixtureProvider(@[Result[string, AgentChatError].ok(
        """{"data":[],"cursor":{"next":"repeated"}}""")])
      let snapshot = waitFor agent_chat.loadSession(fixture.provider,
        AgentChatSessionRef(sessionId: "fixture"))
      require snapshot.isErr
      check snapshot.error.code == "pagination-loop"

    test "duplicate history identities fail before publishing an invalid snapshot":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"one","type":"user","text":"First"}],
            "cursor":{"next":"next"}}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"one","type":"user","text":"Duplicate"}]}""")])
      let snapshot = waitFor agent_chat.loadSession(fixture.provider,
        AgentChatSessionRef(sessionId: "session"))
      require snapshot.isErr
      check snapshot.error.code == "invalid-response"

    test "session listing escapes cursors and preserves transport errors":
      let fixture = fixtureProvider(@[openCodeError[string](
        "http-status", "OpenCode returned HTTP 401.")])
      let page = waitFor agent_chat.listSessions(fixture.provider, "next &/", 20)
      require page.isErr
      check page.error.code == "http-status"
      check fixture.urls[] == @["http://fixture.invalid/api/session?limit=20&cursor=next%20%26%2F"]

  suite "OpenCode prompts and live history":
    test "pending permissions are polled and decisions use the v2 reply route":
      let fixture = permissionFixture()
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "session /+&")
      let requests = provider.setPostFixture(Result[string, AgentChatError].ok(""))
      let first = waitFor agent_chat.loadSession(provider, session)
      require first.isOk
      require first.value.messages.len == 1
      let message = first.value.messages[0]
      let content = message.blocks[0]
      check content.overlay
      check content.title == "Tool permission: shell"
      check "echo hello" in content.text
      check "echo *" in content.text
      check content.choices.len == 2
      let updates = provider.captureUpdates()
      let sent = waitFor agent_chat.respondToInteraction(provider, session, message.id,
        content.id, ChatInteractionResponse(choiceId: "once"))
      require sent.isOk
      check requests[][0].url == "http://fixture.invalid/api/session/session%20%2F%2B%26/permission/per%20%2F%2B%26/reply"
      check parseJson(requests[][0].body) == %*{"decision": "once"}
      require updates[].len == 1
      check updates[][0].kind == ChatMessageRemoved
      check (waitFor agent_chat.respondToInteraction(provider, session, message.id,
        content.id, ChatInteractionResponse(rejected: true))).isErr
      fixture.body[] = """{"data":[]}"""
      require (waitFor agent_chat.loadSession(provider, session)).isOk

    test "permission decisions validate choices and preserve requests after errors":
      for (response, expected) in [(ChatInteractionResponse(rejected: true), "reject"),
          (ChatInteractionResponse(choiceId: "always"), "always")]:
        let provider = newOpenCodeProvider("http://fixture.invalid")
        let session = AgentChatSessionRef(sessionId: "s")
        provider.getJsonImpl = proc(provider: OpenCodeProvider, url: string):
            Future[Result[string, AgentChatError]] {.async: (raises: []).} =
          if url.endsWith("/permission"):
            return Result[string, AgentChatError].ok(
              """{"data":[{"id":"per1","sessionID":"s","action":"write","resources":["a"],"save":["a"]}]}""")
          if url.endsWith("/active"):
            return Result[string, AgentChatError].ok("""{"data":{}}""")
          return Result[string, AgentChatError].ok("""{"data":[]}""")
        let requests = provider.setPostFixture(openCodeError[string]("http-status", "Failed"))
        let snapshot = waitFor agent_chat.loadSession(provider, session)
        require snapshot.isOk
        let message = snapshot.value.messages[0]
        check (waitFor agent_chat.respondToInteraction(provider, session, message.id,
          "per1", ChatInteractionResponse(choiceId: "unknown"))).isErr
        check requests[].len == 0
        check (waitFor agent_chat.respondToInteraction(provider, session, message.id,
          "per1", response)).isErr
        check parseJson(requests[][0].body) == %*{"decision": expected}
        check provider.sessions["s"].permissions.len == 1

    test "malformed permission requests are rejected":
      for body in ["invalid", """{"data":{}}""",
          """{"data":[{"id":"per1","sessionID":"other","action":"shell","resources":[]}]}""",
          """{"data":[{"id":"per1","sessionID":"s","action":"shell","resources":[1]}]}"""]:
        check parseOpenCodePermissions(body, "s").isErr

    test "permission refresh errors preserve pending requests and are visible":
      let fixture = permissionFixture()
      let session = AgentChatSessionRef(sessionId: "session /+&")
      let first = waitFor agent_chat.loadSession(fixture.provider, session)
      require first.isOk
      fixture.body[] = "invalid"
      let failed = waitFor agent_chat.loadSession(fixture.provider, session)
      require failed.isOk
      check failed.value.messages.len == 1
      check "Permission refresh failed" in failed.value.status
      fixture.body[] = """{"data":[]}"""
      let recovered = waitFor agent_chat.loadSession(fixture.provider, session)
      require recovered.isOk
      check recovered.value.messages.len == 0
      check recovered.value.status == ""

    test "an old permission poll cannot resurrect a successful decision":
      let fixture = permissionFixture()
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "session /+&")
      let first = waitFor agent_chat.loadSession(provider, session)
      require first.isOk
      let message = first.value.messages[0]
      let pending = provider.delayPermissionPoll()
      discard provider.setPostFixture(Result[string, AgentChatError].ok(""))
      let refresh = agent_chat.loadSession(provider, session)
      require (waitFor agent_chat.respondToInteraction(provider, session, message.id,
        message.blocks[0].id, ChatInteractionResponse(rejected: true))).isOk
      pending.complete(Result[string, AgentChatError].ok(fixture.body[]))
      let snapshot = waitFor refresh
      require snapshot.isOk
      check snapshot.value.messages.len == 0

    test "polling publishes live activity and preserves history on activity failures":
      let fixture = activityFixture(@[
        Result[string, AgentChatError].ok("""{"data":{}}"""),
        Result[string, AgentChatError].ok("""{"data":{"ses_a":{"type":"running"}}}"""),
        openCodeError[string]("http-status", "OpenCode returned HTTP 503."),
        Result[string, AgentChatError].ok("""{"data":{}}""")])
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "ses_a")
      let first = waitFor agent_chat.loadSession(provider, session)
      require first.isOk
      check first.value.messages.len == 0
      check first.value.activity == ChatActivityIdle
      let updates = provider.captureUpdates()
      let active = waitFor agent_chat.loadSession(provider, session)
      require active.isOk
      check active.value.activity == ChatActivityActive
      let failed = waitFor agent_chat.loadSession(provider, session)
      require failed.isOk
      check failed.value.activity == ChatActivityUnknown
      check "503" in failed.value.status
      let recovered = waitFor agent_chat.loadSession(provider, session)
      require recovered.isOk
      check recovered.value.activity == ChatActivityIdle
      check recovered.value.status == ""
      require updates[].len == 5
      check updates[][0].kind == ChatActivityUpdated
      check updates[][0].activity == ChatActivityActive
      check updates[][1].activity == ChatActivityUnknown
      check updates[][3].activity == ChatActivityIdle
      check fixture.urls[][2] == "http://fixture.invalid/api/session/active"

    test "an activity request started before a prompt cannot overwrite its queued state":
      let fixture = pendingActivityFixture()
      let provider = fixture.provider
      discard provider.setPostFixture(Result[string, AgentChatError].ok(promptReceipt))
      let session = AgentChatSessionRef(sessionId: "session /+&")
      let pending = agent_chat.loadSession(provider, session)
      require (waitFor agent_chat.sendPrompt(provider, session, "Fixture")).isOk
      fixture.pending.complete(Result[string, AgentChatError].ok("""{"data":{}}"""))
      let snapshot = waitFor pending
      require snapshot.isOk
      check snapshot.value.activity == ChatActivityUnknown
      check "queued" in snapshot.value.status
      check provider.sessions[session.sessionId].nextPoll == 0

    test "public submission escapes the session and sends only the v2 text body":
      let fixture = discoveryFixture(serviceFixture, @[
        Result[string, AgentChatError].ok(infoFixture)])
      let requests = fixture.provider.setPostFixture(
        Result[string, AgentChatError].ok(promptReceipt))
      let updates = fixture.provider.captureUpdates()
      let prompt = "Fixture \"quoted\"\nnext line"
      let sent = waitFor agent_chat.sendPrompt(fixture.provider,
        AgentChatSessionRef(sessionId: "session /+&"), prompt)
      require sent.isOk
      check requests[].len == 1
      check requests[][0].url ==
        "http://127.0.0.1:12345/api/session/session%20%2F%2B%26/prompt"
      check parseJson(requests[][0].body) == %*{"text": prompt}
      check fixture.urls[] == @["http://127.0.0.1:12345/api/info"]
      require updates[].len == 1
      check updates[][0].kind == ChatStatusUpdated
      check "queued" in updates[][0].status

    test "failed and malformed submissions are not retried or reported as accepted":
      for response in [
          openCodeError[string]("http-status", "OpenCode returned HTTP 409."),
          openCodeError[string]("http-error", "Synthetic timeout."),
          Result[string, AgentChatError].ok("not json"),
          Result[string, AgentChatError].ok("""{"data":{}}"""),
          Result[string, AgentChatError].ok(
            """{"data":{"id":"id","sessionID":"other","type":"user"}}""")]:
        let fixture = fixtureProvider(@[Result[string, AgentChatError].ok("{}")])
        let requests = fixture.provider.setPostFixture(response)
        let updates = fixture.provider.captureUpdates()
        let sent = waitFor agent_chat.sendPrompt(fixture.provider,
          AgentChatSessionRef(sessionId: "session /+&"), "Fixture")
        check sent.isErr
        check requests[].len == 1
        check updates[].len == 0

    test "invalid prompts and disconnected providers never reach the transport":
      let fixture = fixtureProvider(@[Result[string, AgentChatError].ok("{}")])
      let requests = fixture.provider.setPostFixture(
        Result[string, AgentChatError].ok(promptReceipt))
      check (waitFor agent_chat.sendPrompt(fixture.provider,
        AgentChatSessionRef(), "Fixture")).isErr
      check (waitFor agent_chat.sendPrompt(fixture.provider,
        AgentChatSessionRef(sessionId: "session"), " \r\n ")).isErr
      fixture.provider.available = false
      check (waitFor agent_chat.sendPrompt(fixture.provider,
        AgentChatSessionRef(sessionId: "session"), "Fixture")).isErr
      check requests[].len == 0
      check fixture.urls[].len == 0

    test "concurrent submissions cannot duplicate a pending prompt":
      let fixture = pendingFixture()
      let session = AgentChatSessionRef(sessionId: "session /+&")
      let first = agent_chat.sendPrompt(fixture.provider, session, "Fixture")
      let second = waitFor agent_chat.sendPrompt(fixture.provider, session, "Fixture")
      require second.isErr
      check second.error.code == "prompt-pending"
      check fixture.calls[] == 1
      fixture.pending.complete(Result[string, AgentChatError].ok(promptReceipt))
      require (waitFor first).isOk

    test "detaching during discovery prevents a not-yet-submitted prompt":
      let fixture = pendingFixture()
      fixture.provider.discoverService = true
      fixture.provider.baseUrl = ""
      fixture.provider.setServiceFixture(serviceFixture)
      let requests = fixture.provider.setPostFixture(
        Result[string, AgentChatError].ok(promptReceipt))
      let session = AgentChatSessionRef(sessionId: "session /+&")
      fixture.provider.attachSessionImpl(fixture.provider, session)
      let sent = agent_chat.sendPrompt(fixture.provider, session, "Fixture")
      fixture.provider.detachSessionImpl(fixture.provider, session)
      fixture.pending.complete(Result[string, AgentChatError].ok(infoFixture))
      require (waitFor sent).isErr
      check requests[].len == 0

    test "attached views share revisioned inserts edits and removals":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"}]}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"},
            {"id":"reply","type":"assistant","content":[{"type":"text","text":"Part"}]}]}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"},
            {"id":"reply","type":"assistant","content":[{"type":"text","text":"Complete"}]}]}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"}]}""")])
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "session")
      provider.attachSessionImpl(provider, session)
      provider.attachSessionImpl(provider, session)
      let snapshot = waitFor agent_chat.loadSession(provider, session)
      require snapshot.isOk
      let updates = provider.captureUpdates()
      for i in 0 ..< 3:
        provider.sessions["session"].nextPoll = 0
        provider.tickImpl(provider)
        require (waitFor provider.sessions["session"].refresh).isOk
      require updates[].len == 3
      check updates[][0].kind == ChatMessageInserted
      check updates[][0].message.id == "reply"
      check updates[][1].kind == ChatMessageUpdated
      check updates[][1].message.blocks[0].text == "Complete"
      check updates[][2].kind == ChatMessageRemoved
      for index, update in updates[]:
        check update.revision == snapshot.value.revision + uint64(index + 1)
      provider.detachSessionImpl(provider, session)
      check provider.sessions["session"].attachedViews == 1
      provider.detachSessionImpl(provider, session)
      provider.tickImpl(provider)
      check not provider.sessions.hasKey("session")
      check fixture.urls[].len == 4

    test "history refresh publishes reasoning changes with stable block identity":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"reply","type":"assistant","content":[
            {"type":"reasoning","text":"First"}]}]}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"reply","type":"assistant","content":[
            {"type":"reasoning","text":"First and more"},
            {"type":"text","text":"Answer"}]}]}"""),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"reply","type":"assistant","content":[
            {"type":"reasoning","text":"First and more"},
            {"type":"text","text":"Answer"}]}]}""")])
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "session")
      let snapshot = waitFor agent_chat.loadSession(provider, session)
      require snapshot.isOk
      require snapshot.value.messages[0].blocks.len == 1
      let original = snapshot.value.messages[0].blocks[0]
      let updates = provider.captureUpdates()
      require (waitFor agent_chat.loadSession(provider, session)).isOk
      require updates[].len == 1
      check updates[][0].kind == ChatMessageUpdated
      check updates[][0].message.blocks[0].id == original.id
      check updates[][0].message.blocks[0].text == "First and more"
      check updates[][0].message.blocks[1].text == "Answer"
      require (waitFor agent_chat.loadSession(provider, session)).isOk
      check updates[].len == 1

    test "refresh failures are visible and recover without losing history":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"}]}"""),
        openCodeError[string]("http-status", "OpenCode returned HTTP 503."),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"user","type":"user","text":"Hello"}]}""")])
      let provider = fixture.provider
      let session = AgentChatSessionRef(sessionId: "session")
      require (waitFor agent_chat.loadSession(provider, session)).isOk
      let updates = provider.captureUpdates()
      check (waitFor agent_chat.loadSession(provider, session)).isErr
      check provider.sessions["session"].messages.len == 1
      require (waitFor agent_chat.loadSession(provider, session)).isOk
      require updates[].len == 4
      check updates[][0].activity == ChatActivityUnknown
      check "503" in updates[][1].status
      check updates[][2].activity == ChatActivityIdle
      check updates[][3].status == ""

    test "concurrent loads share a request and detach suppresses late updates":
      let fixture = pendingFixture()
      let provider = fixture.provider
      let updates = provider.captureUpdates()
      let session = AgentChatSessionRef(sessionId: "session")
      provider.attachSessionImpl(provider, session)
      let first = agent_chat.loadSession(provider, session)
      let second = agent_chat.loadSession(provider, session)
      check first == second
      check fixture.calls[] == 1
      provider.detachSessionImpl(provider, session)
      fixture.pending.complete(Result[string, AgentChatError].ok(
        """{"data":[{"id":"late","type":"user","text":"Late"}]}"""))
      check (waitFor first).isErr
      check updates[].len == 0
      provider.shutdownImpl(provider)
      check not provider.available

  suite "OpenCode service discovery":
    test "state directory follows OpenCode XDG and home path conventions":
      check openCodeServiceFile("", r"C:\fixture") ==
        r"C:\fixture" / ".local" / "state" / "opencode" / "service.json"
      check openCodeServiceFile(r"C:\state", r"C:\fixture") ==
        r"C:\state" / "opencode" / "service.json"

    test "discovered service is authenticated and verified before listing":
      let fixture = discoveryFixture(serviceFixture, @[
        Result[string, AgentChatError].ok(infoFixture),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"session","title":"Fixture"}],"cursor":{"next":"next"}}"""),
        Result[string, AgentChatError].ok("""{"data":[],"cursor":{}}""")])
      let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
      require page.isOk
      check page.value.sessions.len == 1
      check fixture.provider.baseUrl == "http://127.0.0.1:12345"
      check ("Authorization", "Basic " & encode("opencode:synthetic-service-auth")) in
        fixture.provider.requestHeaders()
      let next = waitFor agent_chat.listSessions(fixture.provider, page.value.nextCursor, 5)
      require next.isOk
      check fixture.urls[] == @[
        "http://127.0.0.1:12345/api/info",
        "http://127.0.0.1:12345/api/session?limit=5&order=desc",
        "http://127.0.0.1:12345/api/session?limit=5&cursor=next"]

    test "history can discover a service without listing first":
      let fixture = discoveryFixture(serviceFixture, @[
        Result[string, AgentChatError].ok(infoFixture),
        Result[string, AgentChatError].ok(
          """{"data":[{"id":"message","type":"user","text":"Fixture"}],"cursor":{}}""")])
      let snapshot = waitFor agent_chat.loadSession(fixture.provider,
        AgentChatSessionRef(sessionId: "session"))
      require snapshot.isOk
      check snapshot.value.messages.len == 1
      check fixture.urls[] == @[
        "http://127.0.0.1:12345/api/info",
        "http://127.0.0.1:12345/api/session/session/message?limit=100&order=asc"]

    test "explicit URLs bypass discovery entirely":
      let fixture = fixtureProvider(@[
        Result[string, AgentChatError].ok("""{"data":[],"cursor":{}}""")])
      fixture.provider.setServiceFixture("invalid registration")
      let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
      require page.isOk
      check fixture.urls[] == @["http://fixture.invalid/api/session?limit=5&order=desc"]

    test "refresh discovers new ports and replaces stale service authentication":
      let fixture = discoveryFixture(serviceFixture, @[
        Result[string, AgentChatError].ok(infoFixture),
        Result[string, AgentChatError].ok("""{"data":[],"cursor":{}}"""),
        Result[string, AgentChatError].ok("""{"pid":43,"version":"2.fixture"}"""),
        Result[string, AgentChatError].ok("""{"data":[],"cursor":{}}""")])
      require (waitFor agent_chat.listSessions(fixture.provider, "", 5)).isOk
      fixture.provider.setServiceFixture("""{"url":"http://127.0.0.1:23456",
        "pid":43,"version":"2.fixture","password":"replacement-fixture-auth"}""")
      require (waitFor agent_chat.listSessions(fixture.provider, "", 5)).isOk
      check fixture.urls[][2] == "http://127.0.0.1:23456/api/info"
      check fixture.urls[][3] == "http://127.0.0.1:23456/api/session?limit=5&order=desc"
      check ("Authorization", "Basic " & encode("opencode:replacement-fixture-auth")) in
        fixture.provider.requestHeaders()

    test "explicit authentication takes precedence over discovered authentication":
      let fixture = discoveryFixture(serviceFixture, @[
        Result[string, AgentChatError].ok(infoFixture),
        Result[string, AgentChatError].ok("""{"data":[],"cursor":{}}""")])
      fixture.provider.password = "configured-fixture-auth"
      fixture.provider.username = "configured-user"
      require (waitFor agent_chat.listSessions(fixture.provider, "", 5)).isOk
      check ("Authorization", "Basic " & encode("configured-user:configured-fixture-auth")) in
        fixture.provider.requestHeaders()

    test "malformed or nonlocal registration fails without contacting any server":
      for body in ["not json", "{}", """{"pid":42,"url":"https://example.com"}""",
          """{"pid":42,"url":"http://user:synthetic@localhost:12345"}"""]:
        let fixture = discoveryFixture(body, @[Result[string, AgentChatError].ok("{}")])
        let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
        require page.isErr
        check page.error.code == "invalid-service"
        check fixture.urls[].len == 0
        check "synthetic" notin page.error.message

    test "missing registration fails without falling back to another endpoint":
      let fixture = discoveryFixture("", @[Result[string, AgentChatError].ok("{}")])
      fixture.provider.readServiceImpl = proc(path: string): Result[string, AgentChatError] =
        openCodeError[string]("service-unavailable", "Fixture registration is missing.")
      let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
      require page.isErr
      check page.error.code == "service-unavailable"
      check fixture.urls[].len == 0

    test "failed service authentication prevents session requests":
      let fixture = discoveryFixture(serviceFixture, @[
        openCodeError[string]("http-status", "OpenCode returned HTTP 401.")])
      let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
      require page.isErr
      check page.error.code == "http-status"
      check fixture.urls[] == @["http://127.0.0.1:12345/api/info"]

    test "stale or invalid server identity blocks session requests":
      for info in ["""{"pid":43,"version":"2.fixture"}""",
          """{"pid":42,"version":"other-version"}""", "{}", "not json"]:
        let fixture = discoveryFixture(serviceFixture, @[
          Result[string, AgentChatError].ok(info)])
        let page = waitFor agent_chat.listSessions(fixture.provider, "", 5)
        require page.isErr
        check fixture.urls[] == @["http://127.0.0.1:12345/api/info"]
