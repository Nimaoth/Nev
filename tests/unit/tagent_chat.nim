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
    prompt: ChatPrompt): AgentChatFuture[void] =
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
  test "Nev session saves and restores prompt histories":
    let previousServices = gServices
    gServices = Services()
    defer: gServices = previousServices
    let events = EventService()
    let sessions = SessionService(sessionData: newJObject())
    gServices.addService(events)
    gServices.addService(sessions)
    gServices.waitForServices()
    let service = AgentChatService(restoreListener: newId())
    service.registerPromptHistorySessionHandlers(events, sessions)
    let identity = AgentChatSessionRef(providerId: "provider", sessionId: "session")
    service.promptHistory(identity).prompts.add "failed attempt"
    let saved = sessions.saveSession()
    service.promptHistory(identity).prompts.add "later"
    sessions.restoreSession(saved)
    check service.promptHistory(identity).prompts == @["failed attempt"]
    sessions.restoreSession(newJObject())
    check service.promptHistory(identity).prompts.len == 0

  test "prompt histories are shared by exact session and survive session state":
    let service = AgentChatService()
    let fixture = recordingProvider()
    require service.registerProviderImpl(fixture.provider)
    let first = AgentChatSessionRef(providerId: "fixture", sessionId: "one",
      location: "workspace", context: "project")
    let second = AgentChatSessionRef(providerId: "fixture", sessionId: "two",
      location: "workspace", context: "project")
    let otherContext = AgentChatSessionRef(providerId: "fixture", sessionId: "one",
      location: "workspace", context: "other")
    let firstView = ChatHistoryView.new()
    let secondView = ChatHistoryView.new()
    service.openSession(firstView, first)
    service.openSession(secondView, first)
    let shared = service.promptHistory(first)
    shared.prompts.add "attempted prompt"
    check service.promptHistory(first) == shared
    service.openSession(firstView, second)
    service.promptHistory(second).prompts.add "different prompt"
    check service.promptHistory(otherContext).prompts.len == 0
    service.openSession(firstView, first)
    check service.promptHistory(first).prompts == @["attempted prompt"]
    let saved = service.savePromptHistories()
    let restored = AgentChatService()
    restored.restorePromptHistories(saved)
    check restored.promptHistory(first).prompts == @["attempted prompt"]
    check restored.promptHistory(second).prompts == @["different prompt"]
    check restored.promptHistory(otherContext).prompts.len == 0
    restored.restorePromptHistories(nil)
    check restored.promptHistory(first).prompts.len == 0

  test "connection forms go to the first rendered view and their owning provider":
    let service = AgentChatService()
    let firstProvider = newAgentChatProvider("one", "First")
    let secondProvider = newAgentChatProvider("two", "Second")
    let answers = new(seq[string])
    for provider in [firstProvider, secondProvider]:
      provider.respondToConnectionInteractionImpl = proc(p: AgentChatProvider,
          messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
        {.cast(gcsafe).}:
          answers[].add p.instanceId & ":" & messageId & ":" & blockId
        toFuture(Result[void, AgentChatError].ok())
      require service.registerProviderImpl(provider)
    let firstView = ChatHistoryView.new()
    let secondView = ChatHistoryView.new()
    service.setupChatView(firstView)
    service.setupChatView(secondView)
    let message = ChatMessage(id: "same", role: System,
      blocks: @[ChatBlock(id: "form", kind: Interaction, isForm: true, overlay: true)])
    firstProvider.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageInserted, message: message))
    secondProvider.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageInserted, message: message))
    check service.interactionView == nil
    require service.connectionInteractions.len == 2
    check service.connectionInteractions[0].message.id != service.connectionInteractions[1].message.id
    secondView.onRendered(secondView)
    firstView.onRendered(firstView)
    check service.interactionView == secondView
    secondView.onConnectionInteractionResponded(secondView,
      service.connectionInteractions[1].message.id, "form", ChatInteractionResponse(rejected: true))
    check answers[] == @["two:same:form"]
    secondProvider.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageRemoved, messageId: "same"))
    require service.connectionInteractions.len == 1
    check service.connectionInteractions[0].provider == firstProvider
    secondView.close()
    check service.interactionView == nil
    firstView.onRendered(firstView)
    check service.interactionView == firstView
    firstView.onConnectionInteractionResponded(firstView,
      service.connectionInteractions[0].message.id, "form", ChatInteractionResponse(cancelled: true))
    check answers[] == @["two:same:form", "one:same:form"]
    firstView.close()

  test "a copied managed view can become the first rendered interaction view":
    let service = AgentChatService()
    let provider = newAgentChatProvider("fixture", "Fixture")
    let answers = new(seq[string])
    provider.respondToConnectionInteractionImpl = proc(p: AgentChatProvider,
        messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
      {.cast(gcsafe).}: answers[].add messageId
      toFuture(Result[void, AgentChatError].ok())
    require service.registerProviderImpl(provider)
    let original = ChatHistoryView.new()
    service.setupChatView(original)
    let copied = original.copy().ChatHistoryView
    provider.publishConnectionUpdate(AgentChatUpdate(kind: ChatMessageInserted,
      message: ChatMessage(id: "form", role: System,
        blocks: @[ChatBlock(id: "input", kind: Interaction, isForm: true, overlay: true)])))
    copied.onRendered(copied)
    check service.interactionView == copied
    check copied in service.views
    copied.onConnectionInteractionResponded(copied,
      service.connectionInteractions[0].message.id, "input", ChatInteractionResponse(rejected: true))
    check answers[] == @["form"]
    copied.close()
    check service.interactionView == nil
    original.close()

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

  test "command updates queue behind snapshots and stay session scoped":
    let fixture = pendingProvider()
    let service = AgentChatService(providers: @[fixture.provider])
    let first = ChatHistoryView.new()
    let second = ChatHistoryView.new()
    service.openSession(first, AgentChatSessionRef(providerId: "pending", sessionId: "first"))
    service.openSession(second, AgentChatSessionRef(providerId: "pending", sessionId: "second"))
    fixture.provider.publishUpdate(AgentChatUpdate(sessionId: "first", revision: 1,
      kind: ChatCommandsUpdated, commands: @[ChatCommand(name: "plan", description: "Plan")]))
    check service.bindings[0].queuedUpdates.len == 1
    check service.bindings[1].queuedUpdates.len == 0
    fixture.snapshot.complete(Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(commands: @[ChatCommand(name: "old", description: "Old")])))
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check service.bindings[0].lastRevision == 1
    check service.bindings[1].lastRevision == 0
    check service.bindings[0].snapshotReady
    service.unbindView(first)
    service.unbindView(second)

  test "session forms are actionable before their loading snapshot completes":
    let fixture = pendingProvider()
    let answers = new(int)
    fixture.provider.respondToInteractionImpl = proc(provider: AgentChatProvider,
        session: AgentChatSessionRef, messageId, blockId: string,
        response: ChatInteractionResponse): AgentChatFuture[void] =
      {.cast(gcsafe).}: inc answers[]
      toFuture(Result[void, AgentChatError].ok())
    let service = AgentChatService(providers: @[fixture.provider])
    let history = ChatHistoryView.new()
    service.setupChatView(history)
    service.openSession(history, AgentChatSessionRef(providerId: "pending", sessionId: "session"))
    fixture.provider.publishUpdate(AgentChatUpdate(sessionId: "session", revision: 1,
      kind: ChatMessageInserted, message: ChatMessage(id: "form", role: System,
        blocks: @[ChatBlock(id: "block", kind: Interaction, isForm: true, overlay: true)])))
    check service.bindings[0].earlyInteractions.hasKey("form")
    history.onInteractionResponded(history, "form", "block", ChatInteractionResponse(rejected: true))
    check answers[] == 1
    fixture.provider.publishUpdate(AgentChatUpdate(sessionId: "session", revision: 2,
      kind: ChatMessageRemoved, messageId: "form"))
    check not service.bindings[0].earlyInteractions.hasKey("form")
    fixture.snapshot.complete(Result[AgentChatSnapshot, AgentChatError].ok(
      AgentChatSnapshot(revision: 2)))
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check service.bindings[0].snapshotReady
    check service.bindings[0].lastRevision == 2
    history.close()

  test "different session views submit and receive updates independently":
    let provider = newAgentChatProvider("concurrent", "Concurrent fixture")
    provider.capabilities = {LoadSession, SendPrompt}
    provider.loadSessionImpl = emptySnapshot
    let sent = new(seq[tuple[session, prompt: string]])
    let firstPending = newFuture[Result[void, AgentChatError]]()
    let secondPending = newFuture[Result[void, AgentChatError]]()
    provider.sendPromptImpl = proc(provider: AgentChatProvider, session: AgentChatSessionRef,
        prompt: ChatPrompt): AgentChatFuture[void] =
      {.cast(gcsafe).}:
        sent[].add (session.sessionId, prompt.plainText)
        if session.sessionId == "first": firstPending else: secondPending
    let service = AgentChatService(providers: @[provider])
    let first = ChatHistoryView.new()
    let second = ChatHistoryView.new()
    service.openSession(first, AgentChatSessionRef(providerId: "concurrent", sessionId: "first"))
    service.openSession(second, AgentChatSessionRef(providerId: "concurrent", sessionId: "second"))
    require first.onPromptSubmitted != nil
    require second.onPromptSubmitted != nil
    first.onPromptSubmitted(first, textPrompt("one"))
    second.onPromptSubmitted(second, textPrompt("two"))
    check sent[] == @[("first", "one"), ("second", "two")]
    provider.publishUpdate(AgentChatUpdate(sessionId: "second", revision: 1,
      kind: ChatMessageInserted, message: ChatMessage(id: "m", role: Assistant,
        blocks: @[ChatBlock(id: "b", kind: Text, text: "answer")])))
    provider.publishUpdate(AgentChatUpdate(sessionId: "first", revision: 1,
      kind: ChatActivityUpdated, activity: ChatActivityActive))
    provider.publishUpdate(AgentChatUpdate(sessionId: "second", revision: 2,
      kind: ChatStatusUpdated, presentationStatus: ChatReady, status: "Responding"))
    check service.bindings[0].lastRevision == 1
    check service.bindings[1].lastRevision == 2
    firstPending.complete(Result[void, AgentChatError].err(
      AgentChatError(code: "disconnected", message: "First disconnected")))
    secondPending.complete(Result[void, AgentChatError].ok())
    try:
      waitFor sleepAsync(20)
    except CancelledError:
      raiseAssert("Test wait was cancelled")
    check first.onPromptSubmitted == nil
    check second.onPromptSubmitted != nil
    provider.publishUpdate(AgentChatUpdate(sessionId: "second", revision: 3,
      kind: ChatActivityUpdated, activity: ChatActivityIdle))
    check service.bindings[1].lastRevision == 3
    service.unbindView(first)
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

  test "config and mode selections route to the attached session":
    let provider = newAgentChatProvider("settings", "Settings")
    provider.loadSessionImpl = emptySnapshot
    var calls: seq[tuple[session, id, value: string]]
    provider.setConfigOptionImpl = proc(provider: AgentChatProvider,
        session: AgentChatSessionRef, id, value: string): AgentChatFuture[void] =
      {.cast(gcsafe).}: calls.add (session.sessionId, id, value)
      toFuture(Result[void, AgentChatError].ok())
    provider.setModeImpl = proc(provider: AgentChatProvider,
        session: AgentChatSessionRef, value: string): AgentChatFuture[void] =
      {.cast(gcsafe).}: calls.add (session.sessionId, "mode", value)
      toFuture(Result[void, AgentChatError].ok())
    let service = AgentChatService(providers: @[provider])
    let history = ChatHistoryView.new()
    history.sessionIdentity = ChatSessionIdentity(providerId: "settings", sessionId: "one")
    service.setupChatView(history)
    history.onConfigSelected(history, "effort", "high")
    history.onModeSelected(history, "code")
    check calls == @[("one", "effort", "high"), ("one", "mode", "code")]
    service.unbindView(history)
    history.onConfigSelected(history, "effort", "low")
    check calls.len == 2
