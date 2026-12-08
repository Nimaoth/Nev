discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib --path:modules $options $file"
"""

include ../../modules/agent_chat
import std/unittest

proc emptySnapshot(provider: AgentChatProvider, session: AgentChatSessionRef):
    AgentChatFuture[AgentChatSnapshot] =
  toFuture(Result[AgentChatSnapshot, AgentChatError].ok(AgentChatSnapshot()))

proc acceptPrompt(provider: AgentChatProvider, session: AgentChatSessionRef,
    prompt: string): AgentChatFuture[void] =
  toFuture(Result[void, AgentChatError].ok())

proc recordingProvider(): tuple[provider: AgentChatProvider,
    loaded: ref seq[AgentChatSessionRef]] =
  let provider = newAgentChatProvider("fixture", "Fixture")
  let loaded = new(seq[AgentChatSessionRef])
  provider.capabilities = {LoadSession, SendPrompt}
  provider.loadSessionImpl = proc(provider: AgentChatProvider,
      session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
    loaded[].add session
    toFuture(Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(activity: ChatActivityActive)))
  provider.sendPromptImpl = acceptPrompt
  (provider, loaded)

proc recoveringProvider(): tuple[provider: AgentChatProvider, calls: ref int] =
  let provider = newAgentChatProvider("recovery", "Recovery")
  let calls = new(int)
  provider.loadSessionImpl = proc(provider: AgentChatProvider,
      session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
    inc calls[]
    if calls[] == 1:
      return toFuture(Result[AgentChatSnapshot, AgentChatError].err(
        AgentChatError(code: "offline", message: "Offline")))
    toFuture(Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(revision: 1, activity: ChatActivityIdle)))
  (provider, calls)

proc pendingProvider(): tuple[provider: AgentChatProvider,
    snapshot: Future[Result[AgentChatSnapshot, AgentChatError]]] =
  let provider = newAgentChatProvider("pending", "Pending fixture")
  provider.capabilities = {LoadSession, SendPrompt}
  provider.sendPromptImpl = acceptPrompt
  let snapshot = newFuture[Result[AgentChatSnapshot, AgentChatError]]()
  provider.loadSessionImpl = proc(provider: AgentChatProvider,
      session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
    snapshot
  (provider, snapshot)

proc interactiveProvider(): tuple[provider: AgentChatProvider,
    cancelled: ref int, answers: ref seq[tuple[session, message, content, choice: string]]] =
  let provider = newAgentChatProvider("interactive", "Interactive fixture")
  let cancelled = new(int)
  let answers = new(seq[tuple[session, message, content, choice: string]])
  provider.capabilities = {LoadSession, CancelTurn, RespondToInteraction}
  provider.loadSessionImpl = emptySnapshot
  provider.cancelTurnImpl = proc(provider: AgentChatProvider,
      session: AgentChatSessionRef): AgentChatFuture[void] =
    inc cancelled[]
    toFuture(Result[void, AgentChatError].ok())
  provider.respondToInteractionImpl = proc(provider: AgentChatProvider,
      session: AgentChatSessionRef, messageId, blockId: string,
      response: ChatInteractionResponse): AgentChatFuture[void] =
    answers[].add (session.sessionId, messageId, blockId, response.choiceId)
    toFuture(Result[void, AgentChatError].ok())
  (provider, cancelled, answers)

suite "Agent chat capability routing":
  test "session view starts automatic providers and manually starts only the selected provider":
    let automatic = newAgentChatProvider("auto", "Automatic")
    let manual = newAgentChatProvider("manual", "Manual")
    let other = newAgentChatProvider("other", "Other")
    let calls = new(seq[string])
    for provider in [automatic, manual, other]:
      provider.requiresStart = true
      provider.capabilities = {ListSessions, CreateSession}
      provider.listSessionsImpl = proc(p: AgentChatProvider, cursor: string,
          limit: int): AgentChatFuture[AgentChatSessionPage] =
        {.cast(gcsafe).}:
          calls[].add p.instanceId
        toFuture(Result[AgentChatSessionPage, AgentChatError].ok(AgentChatSessionPage()))
      provider.createSessionImpl = proc(p: AgentChatProvider,
          location: string): AgentChatFuture[AgentChatSession] =
        toFuture(Result[AgentChatSession, AgentChatError].ok(AgentChatSession(id: "new")))
    automatic.autoStart = true
    let service = AgentChatService(providers: @[automatic, manual, other])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    check calls[].len == 0
    history.onSessionsRequested(history, false)
    check calls[] == @["auto"]
    check automatic.started
    check not manual.started
    check not other.started
    history.onSessionProviderStartRequested(history, "manual")
    check manual.started
    check not other.started
    check calls[] == @["auto", "auto", "manual"]
    history.onSessionsRequested(history, false)
    check calls[] == @["auto", "auto", "manual", "auto", "manual"]
    history.close()

  test "failed startup remains manually retryable":
    let provider = newAgentChatProvider("manual", "Manual")
    provider.requiresStart = true
    provider.isStartedImpl = proc(p: AgentChatProvider): bool = false
    provider.listSessionsImpl = proc(p: AgentChatProvider, cursor: string,
        limit: int): AgentChatFuture[AgentChatSessionPage] =
      toFuture(Result[AgentChatSessionPage, AgentChatError].err(
        AgentChatError(code: "failed", message: "Failed to start")))
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    history.onSessionsRequested(history, false)
    history.onSessionProviderStartRequested(history, "manual")
    check not provider.started
    check service.sessionLists[history.id2].errors["manual"].message == "Failed to start"
    history.close()

  test "enabling auto start waits for a shown list and refreshes an existing list":
    let provider = newAgentChatProvider("manual", "Manual")
    let calls = new(int)
    provider.requiresStart = true
    provider.listSessionsImpl = proc(p: AgentChatProvider, cursor: string,
        limit: int): AgentChatFuture[AgentChatSessionPage] =
      {.cast(gcsafe).}:
        inc calls[]
      toFuture(Result[AgentChatSessionPage, AgentChatError].ok(AgentChatSessionPage()))
    let service = AgentChatService(providers: @[provider])
    let previous = gAgentChatService
    gAgentChatService = service
    defer: gAgentChatService = previous
    provider.autoStart = true
    provider.providerChanged()
    check calls[] == 0
    provider.autoStart = false
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    history.onSessionsRequested(history, false)
    check calls[] == 0
    provider.autoStart = true
    provider.providerChanged()
    check calls[] == 1
    provider.autoStart = false
    provider.providerChanged()
    check provider.started
    history.close()

  test "restoring a session starts only its automatic provider":
    let fixture = recordingProvider()
    let other = recordingProvider()
    other.provider.instanceId = "other"
    other.provider.requiresStart = true
    other.provider.autoStart = true
    fixture.provider.requiresStart = true
    fixture.provider.autoStart = true
    let service = AgentChatService(providers: @[fixture.provider, other.provider])
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "fixture", sessionId: "saved")
    service.setupChatView(history)
    require fixture.loaded[].len == 1
    check fixture.loaded[][0].sessionId == "saved"
    check fixture.provider.started
    check not other.provider.started
    check other.loaded[].len == 0
    check not service.pendingRestores.hasKey(history.id2)
    history.close()

  test "manual restored sessions wait for the provider to be started":
    let fixture = recordingProvider()
    fixture.provider.requiresStart = true
    let service = AgentChatService(providers: @[fixture.provider])
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "fixture", sessionId: "saved")
    service.setupChatView(history)
    check fixture.loaded[].len == 0
    check service.pendingRestores.hasKey(history.id2)
    fixture.provider.started = true
    history.onSessionListClosed(history)
    require fixture.loaded[].len == 1
    check fixture.loaded[][0].sessionId == "saved"
    history.close()

  test "a late automatic provider restores pending sessions on registration or settings change":
    for initiallyAutomatic in [false, true]:
      let service = AgentChatService()
      let previous = gAgentChatService
      gAgentChatService = service
      let history = ChatHistoryView.new()
      history.sessionIdentity = ChatSessionIdentity(providerId: "fixture", sessionId: "saved")
      service.setupChatView(history)
      let fixture = recordingProvider()
      fixture.provider.requiresStart = true
      fixture.provider.autoStart = initiallyAutomatic
      check service.registerProviderImpl(fixture.provider)
      if not initiallyAutomatic:
        check fixture.loaded[].len == 0
        fixture.provider.autoStart = true
        fixture.provider.providerChanged()
      require fixture.loaded[].len == 1
      check fixture.provider.started
      check fixture.loaded[][0].sessionId == "saved"
      check not service.pendingRestores.hasKey(history.id2)
      history.close()
      gAgentChatService = previous

  test "failed startup during restoration leaves the provider retryable":
    let provider = newAgentChatProvider("fixture", "Fixture")
    provider.requiresStart = true
    provider.autoStart = true
    provider.isStartedImpl = proc(p: AgentChatProvider): bool = false
    provider.loadSessionImpl = proc(p: AgentChatProvider,
        session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
      toFuture(Result[AgentChatSnapshot, AgentChatError].err(
        AgentChatError(code: "failed", message: "Failed to start")))
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "fixture", sessionId: "saved")
    service.setupChatView(history)
    check not provider.started
    require service.bindings.len == 1
    check not service.bindings[0].snapshotReady
    history.close()

  test "session directories must match a normalized workspace root":
    let root = getCurrentDir()
    let workspace = Workspace(path: root, additionalPaths: @[root / "second"])
    check root.matchesWorkspace(workspace)
    check (root / "child" / "..").matchesWorkspace(workspace)
    check (root / "second").matchesWorkspace(workspace)
    check not (root / "child").matchesWorkspace(workspace)
    check not (root & "-other").matchesWorkspace(workspace)
    check not "".matchesWorkspace(workspace)
    check not "demo://local".matchesWorkspace(workspace)
    check not root.matchesWorkspace(nil)
    when defined(windows):
      check (root.replace('\\', '/').toUpperAscii() & "/").matchesWorkspace(workspace)

  test "snapshot and live session titles reach the view":
    let history = ChatHistoryView.new()
    let provider = newAgentChatProvider("fixture", "Fixture")
    provider.capabilities = {LoadSession}
    provider.loadSessionImpl = proc(provider: AgentChatProvider,
        session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
      toFuture(Result[AgentChatSnapshot, AgentChatError].ok(
        AgentChatSnapshot(title: "Summarize chat history")))
    let service = AgentChatService(providers: @[provider])
    service.openSession(history, AgentChatSessionRef(providerId: "fixture", sessionId: "opaque"))
    check history.sessionIdentity.sessionName == "Summarize chat history"
    provider.publishUpdate(AgentChatUpdate(sessionId: "opaque", revision: 1,
      kind: ChatSessionTitleUpdated, title: "Improve chat history"))
    check history.sessionIdentity.sessionName == "Improve chat history"
    service.unbindView(history)

  test "creation routes to the selected provider and opens its returned session":
    let first = recordingProvider()
    let second = newAgentChatProvider("other", "Other")
    let received = new(string)
    second.capabilities = {CreateSession, LoadSession}
    second.loadSessionImpl = emptySnapshot
    second.createSessionImpl = proc(provider: AgentChatProvider,
        location: string): AgentChatFuture[AgentChatSession] =
      {.cast(gcsafe).}:
        received[] = location
      toFuture(Result[AgentChatSession, AgentChatError].ok(
        AgentChatSession(id: "created", title: "Created session", location: location, context: "project")))
    let service = AgentChatService(providers: @[first.provider, second])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    require history.onSessionCreateRequested != nil
    history.onSessionCreateRequested(history, "other", "chosen-location")
    check received[] == "chosen-location"
    check history.sessionIdentity == ChatSessionIdentity(providerId: "other",
      sessionId: "created", location: "chosen-location", context: "project",
      providerName: "Other", sessionName: "Created session")
    check first.loaded[].len == 0
    service.unbindView(history)

  test "late creation cannot replace a selected session":
    let provider = newAgentChatProvider("create", "Create")
    provider.capabilities = {CreateSession, LoadSession}
    provider.loadSessionImpl = emptySnapshot
    let pending = newFuture[Result[AgentChatSession, AgentChatError]]()
    provider.createSessionImpl = proc(provider: AgentChatProvider,
        location: string): AgentChatFuture[AgentChatSession] =
      {.cast(gcsafe).}:
        pending
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    history.onSessionCreateRequested(history, "create", "workspace")
    check service.creations.len == 1
    service.openSession(history, AgentChatSessionRef(providerId: "create", sessionId: "existing"))
    pending.complete(Result[AgentChatSession, AgentChatError].ok(
      AgentChatSession(id: "late", location: "workspace")))
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check history.sessionIdentity.sessionId == "existing"
    check service.creations.len == 0
    history.close()

  test "closing a view invalidates a pending creation":
    let provider = newAgentChatProvider("create", "Create")
    provider.capabilities = {CreateSession}
    let pending = newFuture[Result[AgentChatSession, AgentChatError]]()
    provider.createSessionImpl = proc(provider: AgentChatProvider,
        location: string): AgentChatFuture[AgentChatSession] =
      {.cast(gcsafe).}:
        pending
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    history.onSessionCreateRequested(history, "create", "workspace")
    history.close()
    pending.complete(Result[AgentChatSession, AgentChatError].ok(
      AgentChatSession(id: "late", location: "workspace")))
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check history.sessionIdentity.sessionId.len == 0
    check service.bindings.len == 0
    check service.creations.len == 0

  test "failed creation permits retry and never opens an invalid session":
    let provider = newAgentChatProvider("create", "Create")
    provider.capabilities = {CreateSession}
    var calls = 0
    provider.createSessionImpl = proc(provider: AgentChatProvider,
        location: string): AgentChatFuture[AgentChatSession] =
      inc calls
      if calls == 1:
        return toFuture(Result[AgentChatSession, AgentChatError].err(
          AgentChatError(code: "failed", message: "Failed to create")))
      toFuture(Result[AgentChatSession, AgentChatError].ok(AgentChatSession()))
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    history.onSessionCreateRequested(history, "create", "workspace")
    history.onSessionCreateRequested(history, "create", "workspace")
    check calls == 2
    check history.sessionIdentity.sessionId.len == 0
    check service.creations.len == 0
    history.close()

  test "switching to a read-only session disables prompt submission":
    let writable = newAgentChatProvider("writable", "Writable fixture")
    writable.capabilities = {LoadSession, SendPrompt}
    writable.loadSessionImpl = emptySnapshot
    writable.sendPromptImpl = acceptPrompt
    let readOnly = newAgentChatProvider("read-only", "Read-only fixture")
    readOnly.capabilities = {LoadSession}
    readOnly.loadSessionImpl = emptySnapshot
    let service = AgentChatService(providers: @[writable, readOnly])
    let history = ChatHistoryView.new()

    service.openSession(history, AgentChatSessionRef(
      providerId: writable.instanceId, sessionId: "fixture"))
    check history.onPromptSubmitted != nil
    service.openSession(history, AgentChatSessionRef(
      providerId: readOnly.instanceId, sessionId: "fixture"))
    check history.onPromptSubmitted == nil
    service.openSession(history, AgentChatSessionRef(
      providerId: writable.instanceId, sessionId: "fixture"))
    check history.onPromptSubmitted != nil
    service.unbindView(history)
    check history.onPromptSubmitted == nil

  test "restored views reattach to their exact provider and session":
    let fixture = recordingProvider()
    let service = AgentChatService(providers: @[fixture.provider])
    let history = ChatHistoryView.new()
    history.managedByAgentChat = true
    history.sessionIdentity = ChatSessionIdentity(providerId: "fixture",
      sessionId: "session", location: "workspace", context: "project")
    service.setupChatView(history)
    require service.bindings.len == 1
    check history.onPromptSubmitted != nil
    require fixture.loaded[].len == 1
    check fixture.loaded[][0] == AgentChatSessionRef(providerId: "fixture",
      sessionId: "session", location: "workspace", context: "project")
    service.setupChatView(history)
    check service.bindings.len == 1
    check fixture.loaded[].len == 1
    service.unbindView(history)

  test "unavailable restored provider reconnects on registration and can be closed":
    let service = AgentChatService()
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "fixture", sessionId: "session")
    service.setupChatView(history)
    check service.pendingRestores.hasKey(history.id2)
    check history.onPromptSubmitted == nil
    let fixture = recordingProvider()
    check service.registerProviderImpl(fixture.provider)
    check not service.pendingRestores.hasKey(history.id2)
    check service.bindings.len == 1
    check fixture.loaded[].len == 1
    check history.onPromptSubmitted != nil
    check service.unregisterProviderImpl("fixture")
    check service.pendingRestores.hasKey(history.id2)
    history.close()
    check not service.pendingRestores.hasKey(history.id2)
    let replacement = recordingProvider()
    check service.registerProviderImpl(replacement.provider)
    check replacement.loaded[].len == 0

  test "a live update retries an initially failed snapshot":
    let fixture = recoveringProvider()
    let service = AgentChatService(providers: @[fixture.provider])
    let history = ChatHistoryView.new()
    service.openSession(history, AgentChatSessionRef(
      providerId: "recovery", sessionId: "session"))
    require service.bindings.len == 1
    check not service.bindings[0].snapshotReady
    fixture.provider.publishUpdate(AgentChatUpdate(
      sessionId: "session", revision: 1, kind: ChatActivityUpdated,
      activity: ChatActivityIdle))
    check fixture.calls[] == 2
    check service.bindings[0].snapshotReady
    check service.bindings[0].lastRevision == 1
    service.unbindView(history)

  test "updates arriving during a shared snapshot reach only attached views":
    let fixture = pendingProvider()
    let service = AgentChatService(providers: @[fixture.provider])
    let first = ChatHistoryView.new()
    let second = ChatHistoryView.new()
    let session = AgentChatSessionRef(providerId: "pending", sessionId: "session")
    service.openSession(first, session)
    service.openSession(second, session)
    check first.onPromptSubmitted == nil
    check second.onPromptSubmitted == nil
    fixture.provider.publishUpdate(AgentChatUpdate(sessionId: "session", revision: 1,
      kind: ChatMessageInserted, message: ChatMessage(id: "m", role: Assistant,
        blocks: @[ChatBlock(id: "b", kind: Text, text: "live")])))
    check service.bindings[0].queuedUpdates.len == 1
    check service.bindings[1].queuedUpdates.len == 1
    fixture.snapshot.complete(Result[AgentChatSnapshot, AgentChatError].ok(AgentChatSnapshot()))
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check service.bindings[0].lastRevision == 1
    check service.bindings[1].lastRevision == 1
    check first.onPromptSubmitted != nil
    check second.onPromptSubmitted != nil
    service.unbindView(first)
    fixture.provider.publishUpdate(AgentChatUpdate(sessionId: "session", revision: 2,
      kind: ChatStatusUpdated, presentationStatus: ChatDisconnected, status: "Disconnected"))
    require service.bindings.len == 1
    check service.bindings[0].lastRevision == 2
    check second.onPromptSubmitted == nil
    service.unbindView(second)

  test "cancel and interaction callbacks route to the attached session":
    let fixture = interactiveProvider()
    let service = AgentChatService(providers: @[fixture.provider])
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "interactive", sessionId: "session")
    service.setupChatView(history)
    require history.onCancelRequested != nil
    require history.onInteractionResponded != nil
    history.onInteractionResponded(history, "message", "block", ChatInteractionResponse(choiceId: "deny"))
    history.onCancelRequested(history)
    check fixture.cancelled[] == 1
    require fixture.answers[].len == 1
    check fixture.answers[][0] == ("session", "message", "block", "deny")
    service.unbindView(history)
    history.onCancelRequested(history)
    history.onInteractionResponded(history, "message", "block", ChatInteractionResponse(choiceId: "allow"))
    check fixture.cancelled[] == 1
    check fixture.answers[].len == 1
