#use chat_history layout command_service event_service workspace session
import std/[algorithm, json, options, tables]
import results
import service, view, chat_history
import misc/[custom_async, custom_logger, event, id]
import layout/layout

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}

type
  AgentChatCapability* = enum
    ListSessions, CreateSession, LoadSession, SendPrompt, CancelTurn,
    RespondToInteraction, ForkSession, RestoreCheckpoint, SetModel, SetConfigOption, SetMode

  AgentChatError* = object
    code*: string
    message*: string

  AgentChatSession* = object
    id*: string
    title*: string
    status*: string
    location*: string
    context*: string
    updatedAt*: float64 ## Unix seconds; zero means unavailable.

  AgentChatSessionPage* = object
    sessions*: seq[AgentChatSession]
    nextCursor*: string

  AgentChatSessionRef* = object
    providerId*: string
    sessionId*: string
    title*: string
    location*: string
    context*: string

  AgentChatSnapshot* = object
    title*: string
    messages*: seq[ChatMessage]
    revision*: uint64
    activity*: ChatActivity
    status*: string
    usage*: ChatUsage
    commands*: seq[ChatCommand]
    subagents*: seq[ChatSubagent]
    parentSessionId*: string ## Set when the session is a read-only subagent transcript.
    parentTitle*: string ## Title of that parent session, when known.
    canCancel*: bool ## The agent accepts a cancel request for this subagent transcript.

  AgentChatUpdateKind* = enum
    ChatMessageInserted, ChatMessageUpdated, ChatMessageRemoved,
    ChatBlockInserted, ChatBlockUpdated, ChatBlockRemoved, ChatStatusUpdated,
    ChatActivityUpdated, ChatSessionTitleUpdated, ChatUsageUpdated, ChatCommandsUpdated,
    ChatSubagentsUpdated

  AgentChatUpdate* = object
    title*: string
    sessionId*: string
    revision*: uint64
    kind*: AgentChatUpdateKind
    message*: ChatMessage
    messageId*: string
    beforeMessageId*: string
    content*: ChatBlock
    blockId*: string
    beforeBlockId*: string
    status*: string
    presentationStatus*: ChatPresentationStatus
    activity*: ChatActivity
    usage*: ChatUsage
    commands*: seq[ChatCommand]
    subagents*: seq[ChatSubagent]

  AgentChatProvider* = ref object of RootObj
    instanceId*: string
    source*: string
    available*: bool
    capabilities*: set[AgentChatCapability]
    requiresStart*, autoStart*, started*: bool
    isStartedImpl*: proc(self: AgentChatProvider): bool {.gcsafe, raises: [].}
    onUpdate*: Event[AgentChatUpdate]
    onConnectionUpdate*: Event[AgentChatUpdate]
    listSessionsImpl*: proc(self: AgentChatProvider, cursor: string, limit: int):
      Future[Result[AgentChatSessionPage, AgentChatError]] {.gcsafe, raises: [].}
    createSessionImpl*: proc(self: AgentChatProvider, location: string):
      Future[Result[AgentChatSession, AgentChatError]] {.gcsafe, raises: [].}
    loadSessionImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[AgentChatSnapshot, AgentChatError]] {.gcsafe, raises: [].}
    sendPromptImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef,
      prompt: ChatPrompt): Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    attachmentPolicy*: ChatAttachmentPolicy ## Attachment types the provider accepts.
    cancelTurnImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef):
      Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    respondToInteractionImpl*: proc(self: AgentChatProvider,
      session: AgentChatSessionRef, messageId, blockId: string,
      response: ChatInteractionResponse): Future[Result[void, AgentChatError]]
      {.gcsafe, raises: [].}
    respondToConnectionInteractionImpl*: proc(self: AgentChatProvider,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    setModelImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef,
      modelId: string): Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    setConfigOptionImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef,
      configId, value: string): Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    setModeImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef,
      modeId: string): Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    forkSessionImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef,
      boundaryId: string): Future[Result[AgentChatSession, AgentChatError]]
      {.gcsafe, raises: [].}
    restoreCheckpointImpl*: proc(self: AgentChatProvider,
      session: AgentChatSessionRef, checkpointId: string):
      Future[Result[void, AgentChatError]] {.gcsafe, raises: [].}
    attachSessionImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef)
      {.gcsafe, raises: [].}
    detachSessionImpl*: proc(self: AgentChatProvider, session: AgentChatSessionRef)
      {.gcsafe, raises: [].}
    tickImpl*: proc(self: AgentChatProvider) {.gcsafe, raises: [].}
    shutdownImpl*: proc(self: AgentChatProvider) {.gcsafe, raises: [].}

  AgentChatFuture*[T] = Future[Result[T, AgentChatError]]

  SessionRefresh = ref object
    view: ChatHistoryView
    generation: uint64
    active: bool
    pending: int
    entries: seq[ChatSessionEntry]
    errors: Table[string, ChatSessionSourceError]
    cursors: Table[string, string]
    refs: Table[string, AgentChatSessionRef]

  SessionBinding = ref object
    view: ChatHistoryView
    provider: AgentChatProvider
    session: AgentChatSessionRef
    subscription: Id
    active: bool
    snapshotReady: bool
    snapshotLoading: bool
    lastRevision: uint64
    queuedUpdates: seq[AgentChatUpdate]
    earlyInteractions: Table[string, bool]

  SessionCreation = ref object
    view: ChatHistoryView
    provider: AgentChatProvider
    active: bool

  ConnectionInteraction = object
    provider: AgentChatProvider
    originalId: string
    message: ChatMessage

  AgentChatService = ref object of DynamicService
    providers: seq[AgentChatProvider]
    bindings: seq[SessionBinding]
    sessionLists: Table[int32, SessionRefresh]
    creations: Table[int32, SessionCreation]
    defaultLocation: string
    nextRefreshGeneration: uint64
    pendingRestores: Table[int32, ChatHistoryView]
    promptHistories: Table[string, ChatPromptHistory]
    restoreListener: Id
    views: seq[ChatHistoryView]
    interactionView: ChatHistoryView
    connectionInteractions: seq[ConnectionInteraction]
    connectionSubscriptions: Table[string, Id]
    nextConnectionInteractionId: uint64

{.push modrtl, gcsafe, raises: [].}
proc agentChatRegisterProvider(provider: AgentChatProvider): bool
proc agentChatUnregisterProvider(instanceId: string): bool
proc agentChatProviderChanged(provider: AgentChatProvider)
proc agentChatOpen(slot: string)
proc agentChatCreateSession(view: ChatHistoryView, providerId, location: string)
{.pop.}

proc newAgentChatProvider*(instanceId, source: string): AgentChatProvider =
  AgentChatProvider(instanceId: instanceId, source: source, available: true,
    onUpdate: initEvent[AgentChatUpdate]())

proc failedAgentChatFuture[T](code, message: string): AgentChatFuture[T] =
  toFuture(Result[T, AgentChatError].err(AgentChatError(code: code, message: message)))

proc listSessions*(provider: AgentChatProvider, cursor: string,
    limit: int): AgentChatFuture[AgentChatSessionPage] =
  if provider == nil or provider.listSessionsImpl == nil:
    return failedAgentChatFuture[AgentChatSessionPage]("unsupported",
      "Session listing is not supported")
  provider.listSessionsImpl(provider, cursor, limit)

proc createSession*(provider: AgentChatProvider,
    location: string): AgentChatFuture[AgentChatSession] =
  if provider == nil or provider.createSessionImpl == nil:
    return failedAgentChatFuture[AgentChatSession]("unsupported",
      "Session creation is not supported")
  provider.createSessionImpl(provider, location)

proc loadSession*(provider: AgentChatProvider,
    session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
  if provider == nil or provider.loadSessionImpl == nil:
    return failedAgentChatFuture[AgentChatSnapshot]("unsupported",
      "Loading sessions is not supported")
  provider.loadSessionImpl(provider, session)

proc sendPrompt*(provider: AgentChatProvider, session: AgentChatSessionRef,
    prompt: ChatPrompt): AgentChatFuture[void] =
  if provider == nil or provider.sendPromptImpl == nil:
    return failedAgentChatFuture[void]("unsupported",
      "Prompt submission is not supported")
  provider.sendPromptImpl(provider, session, prompt)

proc sendPrompt*(provider: AgentChatProvider, session: AgentChatSessionRef,
    prompt: string): AgentChatFuture[void] =
  provider.sendPrompt(session, textPrompt(prompt))

proc unsupportedAttachment*(provider: AgentChatProvider, prompt: ChatPrompt): bool =
  ## True if the prompt contains an attachment the provider's policy does not allow.
  for item in prompt.blocks:
    case item.kind
    of PromptText: discard
    of PromptImage:
      if not provider.attachmentPolicy.allowImages:
        return true
    of PromptFile:
      if not provider.attachmentPolicy.allowFiles:
        return true

proc cancelTurn*(provider: AgentChatProvider,
    session: AgentChatSessionRef): AgentChatFuture[void] =
  if provider == nil or provider.cancelTurnImpl == nil:
    return failedAgentChatFuture[void]("unsupported", "Turn cancellation is not supported")
  provider.cancelTurnImpl(provider, session)

proc setModel*(provider: AgentChatProvider, session: AgentChatSessionRef,
    modelId: string): AgentChatFuture[void] =
  if provider == nil or provider.setModelImpl == nil:
    return failedAgentChatFuture[void]("unsupported", "Changing the model is not supported")
  provider.setModelImpl(provider, session, modelId)

proc setConfigOption*(provider: AgentChatProvider, session: AgentChatSessionRef,
    configId, value: string): AgentChatFuture[void] =
  if provider == nil or provider.setConfigOptionImpl == nil:
    return failedAgentChatFuture[void]("unsupported", "Changing config options is not supported")
  provider.setConfigOptionImpl(provider, session, configId, value)

proc setMode*(provider: AgentChatProvider, session: AgentChatSessionRef,
    modeId: string): AgentChatFuture[void] =
  if provider == nil or provider.setModeImpl == nil:
    return failedAgentChatFuture[void]("unsupported", "Changing modes is not supported")
  provider.setModeImpl(provider, session, modeId)

proc respondToInteraction*(provider: AgentChatProvider,
    session: AgentChatSessionRef, messageId, blockId: string,
    response: ChatInteractionResponse): AgentChatFuture[void] =
  if provider == nil or provider.respondToInteractionImpl == nil:
    return failedAgentChatFuture[void]("unsupported",
      "Interactive responses are not supported")
  provider.respondToInteractionImpl(provider, session, messageId, blockId, response)

proc publishUpdate*(provider: AgentChatProvider, update: AgentChatUpdate) =
  provider.onUpdate.invoke(update)

proc publishConnectionUpdate*(provider: AgentChatProvider, update: AgentChatUpdate) =
  provider.onConnectionUpdate.invoke(update)

proc registerProvider*(provider: AgentChatProvider): bool =
  agentChatRegisterProvider(provider)

proc unregisterProvider*(instanceId: string): bool =
  agentChatUnregisterProvider(instanceId)

proc providerChanged*(provider: AgentChatProvider) =
  agentChatProviderChanged(provider)

proc createSession*(view: ChatHistoryView, providerId, location: string) =
  agentChatCreateSession(view, providerId, location)

when implModule:
  import std/[os, sequtils, strutils]
  import nuigi/debug/profiler
  import command_service
  import event_service
  import session
  import workspace
  import misc/[custom_logger]
  import layout/[layout, layouts]

  logCategory "agent-chat"

  var gAgentChatService: AgentChatService

  proc getAgentChatService(): AgentChatService =
    {.cast(gcsafe).}:
      gAgentChatService

  proc findProvider(self: AgentChatService, instanceId: string): AgentChatProvider =
    for provider in self.providers:
      if provider.instanceId == instanceId:
        return provider

  proc syncConnectionInteractions(self: AgentChatService) =
    let layout = getService(LayoutService)
    if self.interactionView != nil and layout.isSome and
        not layout.get.isViewVisible(self.interactionView):
      self.interactionView.setConnectionInteractions(@[])
      self.interactionView = nil
      for view in self.views:
        view.markDirty()
    if self.interactionView == nil:
      return
    var messages: seq[ChatMessage]
    for interaction in self.connectionInteractions:
      messages.add interaction.message
    self.interactionView.setConnectionInteractions(messages)

  proc setupChatView(self: AgentChatService, view: ChatHistoryView)

  proc connectionViewRendered(self: AgentChatService, view: ChatHistoryView) =
    if view notin self.views:
      self.setupChatView(view)
    if self.interactionView != nil and self.interactionView != view:
      let layout = getService(LayoutService)
      if layout.isSome and not layout.get.isViewVisible(self.interactionView):
        self.interactionView.setConnectionInteractions(@[])
        self.interactionView = nil
    if self.interactionView == nil:
      self.interactionView = view
      self.syncConnectionInteractions()

  proc receiveConnectionUpdate(self: AgentChatService, provider: AgentChatProvider,
      update: AgentChatUpdate) =
    case update.kind
    of ChatMessageInserted:
      for item in self.connectionInteractions:
        if item.provider == provider and item.originalId == update.message.id:
          log lvlError, "Duplicate connection interaction: ", update.message.id
          return
      inc self.nextConnectionInteractionId
      var message = update.message
      let originalId = message.id
      message.id = "connection-interaction-" & $self.nextConnectionInteractionId
      self.connectionInteractions.add ConnectionInteraction(provider: provider,
        originalId: originalId, message: message)
    of ChatMessageRemoved:
      for index, item in self.connectionInteractions:
        if item.provider == provider and item.originalId == update.messageId:
          self.connectionInteractions.delete(index)
          self.syncConnectionInteractions()
          return
      return
    else:
      log lvlError, "Unsupported connection interaction update"
      return
    self.syncConnectionInteractions()

  proc respondToConnectionAsync(self: AgentChatService, view: ChatHistoryView,
      messageId, blockId: string, response: ChatInteractionResponse) {.async: (raises: []).} =
    for item in self.connectionInteractions:
      if item.message.id == messageId:
        if item.provider.respondToConnectionInteractionImpl == nil:
          view.setPresentationStatus(ChatFailed, "Connection interaction is not supported.")
          return
        let provider = item.provider
        var outcome: Result[void, AgentChatError]
        try:
          outcome = await provider.respondToConnectionInteractionImpl(provider,
            item.originalId, blockId, response)
        except CatchableError as error:
          outcome = Result[void, AgentChatError].err(
            AgentChatError(code: "provider-exception", message: error.msg))
        if outcome.isErr and self.interactionView == view:
          view.setPresentationStatus(ChatFailed, outcome.error.message)
        return
    log lvlWarn, "Connection interaction is no longer pending: ", messageId

  proc encodePart(value: string): string =
    $value.len & ":" & value

  proc sessionEntryId(session: AgentChatSessionRef): string =
    session.providerId.encodePart() & session.sessionId.encodePart() &
      session.location.encodePart() & session.context.encodePart()

  proc promptHistory(self: AgentChatService, session: AgentChatSessionRef): ChatPromptHistory =
    let key = session.sessionEntryId()
    result = self.promptHistories.getOrDefault(key)
    if result == nil:
      result = ChatPromptHistory()
      self.promptHistories[key] = result

  proc savePromptHistories(self: AgentChatService): JsonNode =
    result = newJObject()
    for key, history in self.promptHistories:
      if history.prompts.len > 0:
        result[key] = %history.prompts

  proc restorePromptHistories(self: AgentChatService, data: JsonNode) =
    self.promptHistories.clear()
    if data == nil:
      return
    if data.kind != JObject:
      log lvlError, "Invalid saved agent chat prompt history"
      return
    for key, values in data:
      if values.kind != JArray:
        log lvlError, "Invalid saved prompt history for session ", key
        continue
      var prompts: seq[string]
      var valid = true
      for value in values:
        if value.kind != JString:
          valid = false
          break
        prompts.add value.getStr()
      if valid:
        self.promptHistories[key] = ChatPromptHistory(prompts: prompts)
      else:
        log lvlError, "Invalid saved prompt history for session ", key

  proc registerPromptHistorySessionHandlers(self: AgentChatService,
      events: EventService, sessions: SessionService) =
    events.listen(self.restoreListener, "session/save",
      proc(event, data: string) =
        sessions.setSessionData("plugins.agentChat.promptHistories", self.savePromptHistories()))
    events.listen(self.restoreListener, "session/restored",
      proc(event, data: string) =
        self.restorePromptHistories(sessions.getSessionData(
          "plugins.agentChat.promptHistories", nil))
        for view in self.views:
          let identity = view.sessionIdentity
          if identity.providerId.len > 0 and identity.sessionId.len > 0:
            view.setPromptHistory(self.promptHistory(AgentChatSessionRef(
              providerId: identity.providerId, sessionId: identity.sessionId,
              location: identity.location, context: identity.context))))

  proc hasSessionList(self: AgentChatService, state: SessionRefresh): bool =
    state != nil and state.active and
      self.sessionLists.getOrDefault(state.view.id2) == state

  proc matchesWorkspace(location: string, workspace: Workspace): bool =
    if location.len == 0 or workspace == nil:
      return false
    let path = location.normalizedPath.normalizePathEnd()
    for folder in workspace.info.folders:
      if cmpPaths(path, folder.path.normalizedPath.normalizePathEnd()) == 0:
        return true

  proc updateSessionList(self: AgentChatService, state: SessionRefresh) =
    prof("agentChat.updateSessionList")
    if not self.hasSessionList(state):
      return
    var errors: seq[ChatSessionSourceError]
    for provider in self.providers:
      if state.errors.hasKey(provider.instanceId):
        errors.add state.errors[provider.instanceId]
    if state.errors.hasKey("agent-chat"):
      errors.add state.errors["agent-chat"]
    let hasMore = toSeq(state.cursors.values).anyIt(it.len > 0)
    let currentWorkspace = getService(Workspace).get(nil)
    let entries = state.entries.filterIt(it.location.matchesWorkspace(currentWorkspace))
    state.view.setSessions(entries, state.pending > 0, errors, hasMore)
    var providers: seq[ChatSessionProvider]
    for provider in self.providers:
      if not provider.available:
        continue
      providers.add ChatSessionProvider(id: provider.instanceId,
        label: provider.source & " (" & provider.instanceId & ")",
        connected: not provider.requiresStart or provider.started,
        canCreate: CreateSession in provider.capabilities and
          provider.createSessionImpl != nil)
    state.view.setSessionProviders(providers, self.defaultLocation)

  proc sessionRefFor(self: AgentChatService, view: ChatHistoryView,
      entryId: string): Option[AgentChatSessionRef] =
    let state = self.sessionLists.getOrDefault(view.id2)
    if state != nil and state.refs.hasKey(entryId):
      return state.refs[entryId].some
    none(AgentChatSessionRef)

  proc completeSessionPage(self: AgentChatService, state: SessionRefresh,
      provider: AgentChatProvider, result: Result[AgentChatSessionPage, AgentChatError]) =
    prof("agentChat.completeSessionPage")
    if not self.hasSessionList(state):
      return
    state.pending = max(0, state.pending - 1)
    if provider.requiresStart and provider.isStartedImpl != nil:
      provider.started = provider.isStartedImpl(provider)
    if result.isOk:
      state.errors.del(provider.instanceId)
      let page = result.value
      for session in page.sessions:
        let sessionRef = AgentChatSessionRef(providerId: provider.instanceId,
          sessionId: session.id, title: session.title, location: session.location, context: session.context)
        let entryId = sessionRef.sessionEntryId()
        state.refs[entryId] = sessionRef
        var exists = false
        for entry in state.entries:
          if entry.id == entryId:
            exists = true
            break
        if not exists:
          state.entries.add ChatSessionEntry(id: entryId, title: session.title,
            source: provider.source, providerId: provider.instanceId, status: session.status,
            location: session.location, updatedAt: session.updatedAt)
      if page.nextCursor.len > 0:
        state.cursors[provider.instanceId] = page.nextCursor
      else:
        state.cursors.del(provider.instanceId)
    else:
      state.errors[provider.instanceId] = ChatSessionSourceError(
        source: provider.source, providerId: provider.instanceId,
        message: result.error.message)
      state.cursors.del(provider.instanceId)
    for list in self.sessionLists.values:
      self.updateSessionList(list)

  proc fetchSessionPage(self: AgentChatService, state: SessionRefresh,
      provider: AgentChatProvider, cursor: string) {.async: (raises: []).} =
    var result = Result[AgentChatSessionPage, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Provider request failed"))
    try:
      result = await provider.listSessions(cursor, 50)
    except CatchableError as error:
      result = Result[AgentChatSessionPage, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    self.completeSessionPage(state, provider, result)

  proc refreshSessions(self: AgentChatService, view: ChatHistoryView,
      loadMore: bool) =
    prof("agentChat.refreshSessions")
    if view == nil:
      return
    var state = self.sessionLists.getOrDefault(view.id2)
    if loadMore:
      if state == nil or state.pending > 0:
        return
    else:
      inc self.nextRefreshGeneration
      state = SessionRefresh(view: view, generation: self.nextRefreshGeneration,
        active: true, entries: @[], errors: initTable[string, ChatSessionSourceError](),
        cursors: initTable[string, string](),
        refs: initTable[string, AgentChatSessionRef]())
      self.sessionLists[view.id2] = state

    var requests: seq[tuple[provider: AgentChatProvider, cursor: string]]
    for provider in self.providers:
      if not provider.available:
        state.errors[provider.instanceId] = ChatSessionSourceError(
          source: provider.source, providerId: provider.instanceId,
          message: "Provider is unavailable")
        continue
      if provider.requiresStart and not provider.started:
        if loadMore or not provider.autoStart:
          continue
        provider.started = true
      if loadMore:
        if state.cursors.getOrDefault(provider.instanceId).len > 0:
          requests.add (provider, state.cursors[provider.instanceId])
          state.errors.del(provider.instanceId)
      else:
        requests.add (provider, "")
    if self.providers.len == 0:
      state.errors["agent-chat"] = ChatSessionSourceError(
        source: "Agent chat", message: "No providers are registered")
    state.pending = requests.len
    self.updateSessionList(state)
    for request in requests:
      asyncSpawn self.fetchSessionPage(state, request.provider, request.cursor)

  proc refreshProviderSessions(self: AgentChatService, view: ChatHistoryView,
      providerId: string) =
    let provider = self.findProvider(providerId)
    let state = self.sessionLists.getOrDefault(view.id2)
    if provider == nil or state == nil or not state.active:
      self.refreshSessions(view, false)
      return
    state.entries.keepItIf(it.providerId != providerId)
    state.errors.del(providerId)
    state.cursors.del(providerId)
    if not provider.available:
      state.errors[providerId] = ChatSessionSourceError(
        source: provider.source, providerId: providerId,
        message: "Provider is unavailable")
    elif not provider.requiresStart or provider.started:
      inc state.pending
      asyncSpawn self.fetchSessionPage(state, provider, "")
    self.updateSessionList(state)

  proc cancelCreation(self: AgentChatService, view: ChatHistoryView) =
    let creation = self.creations.getOrDefault(view.id2)
    if creation != nil:
      creation.active = false
      self.creations.del(view.id2)
      view.setSessionCreationStatus(false)

  proc unbindView(self: AgentChatService, view: ChatHistoryView) =
    if view == nil:
      return
    self.cancelCreation(view)
    view.onPromptSubmitted = nil
    self.pendingRestores.del(view.id2)
    if self.sessionLists.hasKey(view.id2):
      self.sessionLists[view.id2].active = false
      self.sessionLists.del(view.id2)
    var index = 0
    while index < self.bindings.len:
      let binding = self.bindings[index]
      if binding.view == view:
        binding.active = false
        binding.provider.onUpdate.unsubscribe(binding.subscription)
        if binding.provider.detachSessionImpl != nil:
          binding.provider.detachSessionImpl(binding.provider, binding.session)
        self.bindings.delete(index)
      else:
        inc index

  proc setSubagents(binding: SessionBinding, subagents: seq[ChatSubagent]) =
    if binding.view.subagents != subagents:
      binding.view.subagents = subagents
      binding.view.markDirty()

  proc applyUpdate(binding: SessionBinding, update: AgentChatUpdate): bool =
    prof("agentChat.applyUpdate")
    case update.kind
    of ChatMessageInserted:
      binding.view.insertMessage(update.message, update.beforeMessageId)
    of ChatMessageUpdated:
      binding.view.updateMessage(update.messageId, update.message)
    of ChatMessageRemoved:
      binding.view.removeMessage(update.messageId)
    of ChatBlockInserted:
      binding.view.insertBlock(update.messageId, update.content, update.beforeBlockId)
    of ChatBlockUpdated:
      binding.view.updateBlock(update.messageId, update.blockId, update.content)
    of ChatBlockRemoved:
      binding.view.removeBlock(update.messageId, update.blockId)
    of ChatStatusUpdated:
      binding.view.setPresentationStatus(update.presentationStatus, update.status)
      if update.presentationStatus == ChatDisconnected:
        binding.view.onPromptSubmitted = nil
        binding.view.setCommands(@[])
        binding.view.setUsage(ChatUsage())
      true
    of ChatActivityUpdated:
      binding.view.setActivity(update.activity)
      true
    of ChatUsageUpdated:
      binding.view.setUsage(update.usage)
      true
    of ChatCommandsUpdated:
      binding.view.setCommands(update.commands)
      true
    of ChatSubagentsUpdated:
      var own = false
      for agent in update.subagents:
        if agent.sessionId == binding.session.sessionId:
          # The agent's current view of this subagent, e.g. whether it can be cancelled.
          binding.view.setCancelAvailable(agent.canCancel)
          own = true
      if not own:
        binding.setSubagents(update.subagents)
      true
    of ChatSessionTitleUpdated:
      binding.view.sessionIdentity.sessionName = update.title
      binding.view.markDirty()
      true

  proc requestSnapshot(self: AgentChatService, binding: SessionBinding,
      preserveViewport: bool) {.async: (raises: []).}
  proc setPromptSubmission(self: AgentChatService, view: ChatHistoryView,
      available: bool)
  proc forkSessionAsync(self: AgentChatService, view: ChatHistoryView,
      message: ChatMessage): Future[void] {.async: (raises: []).}
  proc restoreCheckpointAsync(self: AgentChatService, view: ChatHistoryView,
      message: ChatMessage): Future[void] {.async: (raises: []).}

  proc drainUpdates(self: AgentChatService, binding: SessionBinding) =
    prof("agentChat.drainUpdates")
    binding.queuedUpdates.sort(proc(a, b: AgentChatUpdate): int =
      cmp(a.revision, b.revision))
    let queued = move(binding.queuedUpdates)
    binding.queuedUpdates = @[]
    for update in queued:
      if update.revision <= binding.lastRevision:
        continue
      if update.revision != binding.lastRevision + 1 or
          not binding.applyUpdate(update):
        binding.queuedUpdates.add update
        binding.snapshotReady = false
        binding.view.setPresentationStatus(ChatFailed,
          "Live update gap detected; reloading the session.")
        asyncSpawn self.requestSnapshot(binding, true)
        return
      binding.lastRevision = update.revision

  proc receiveUpdate(self: AgentChatService, binding: SessionBinding,
      update: AgentChatUpdate) =
    prof("agentChat.receiveUpdate")
    if not binding.active or update.sessionId != binding.session.sessionId:
      return
    if not binding.snapshotReady:
      if update.kind == ChatMessageInserted and update.message.blocks.len > 0 and
          update.message.blocks[0].kind == Interaction and update.message.blocks[0].overlay:
        if binding.view.insertMessage(update.message):
          binding.earlyInteractions[update.message.id] = true
      elif update.kind == ChatMessageRemoved and binding.earlyInteractions.hasKey(update.messageId):
        discard binding.view.removeMessage(update.messageId)
        binding.earlyInteractions.del(update.messageId)
      binding.queuedUpdates.add update
      if not binding.snapshotLoading:
        binding.snapshotLoading = true
        asyncSpawn self.requestSnapshot(binding, true)
      return
    if update.revision <= binding.lastRevision:
      return
    if update.revision != binding.lastRevision + 1 or not binding.applyUpdate(update):
      binding.queuedUpdates.add update
      binding.snapshotReady = false
      binding.view.setPresentationStatus(ChatFailed,
        "Live update gap detected; reloading the session.")
      asyncSpawn self.requestSnapshot(binding, true)
      return
    binding.lastRevision = update.revision

  proc requestSnapshot(self: AgentChatService, binding: SessionBinding,
      preserveViewport: bool) {.async: (raises: []).} =
    binding.snapshotLoading = true
    self.setPromptSubmission(binding.view, false)
    var result = Result[AgentChatSnapshot, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Provider request failed"))
    try:
      result = await binding.provider.loadSession(binding.session)
    except CatchableError as error:
      result = Result[AgentChatSnapshot, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    binding.snapshotLoading = false
    if not binding.active:
      return
    if binding.provider.requiresStart and binding.provider.isStartedImpl != nil:
      binding.provider.started = binding.provider.isStartedImpl(binding.provider)
      for state in self.sessionLists.values:
        self.updateSessionList(state)
    if result.isErr:
      binding.snapshotReady = false
      binding.view.setPresentationStatus(ChatFailed, result.error.message)
      return
    let snapshot = result.value
    if snapshot.title.len > 0:
      binding.view.sessionIdentity.sessionName = snapshot.title
    if preserveViewport:
      binding.view.syncMessages(snapshot.messages)
    else:
      binding.view.setMessages(snapshot.messages)
    binding.lastRevision = snapshot.revision
    binding.earlyInteractions.clear()
    binding.snapshotReady = true
    binding.view.setPresentationStatus(ChatReady, snapshot.status)
    binding.view.setActivity(snapshot.activity)
    binding.view.setUsage(snapshot.usage)
    binding.view.setCommands(snapshot.commands)
    binding.view.parentSessionId = snapshot.parentSessionId
    binding.view.parentTitle = snapshot.parentTitle
    if snapshot.parentSessionId.len > 0:
      binding.view.setCancelAvailable(snapshot.canCancel)
    binding.setSubagents(snapshot.subagents)
    self.setPromptSubmission(binding.view, snapshot.parentSessionId.len == 0 and
      SendPrompt in binding.provider.capabilities and binding.provider.sendPromptImpl != nil)
    if binding.view.onPromptSubmitted != nil:
      binding.view.setAttachmentPolicy(binding.provider.attachmentPolicy)
    self.drainUpdates(binding)

  proc submitPromptAsync(self: AgentChatService, binding: SessionBinding,
      prompt: ChatPrompt): Future[void] {.async: (raises: []).}

  proc openSession(self: AgentChatService, view: ChatHistoryView,
      session: AgentChatSessionRef) =
    prof("agentChat.openSession")
    let provider = self.findProvider(session.providerId)
    if provider == nil or not provider.available:
      view.setPresentationStatus(ChatDisconnected, "The session provider is unavailable.")
      view.setActivity(ChatActivityUnknown)
      return
    self.unbindView(view)
    view.managedByAgentChat = true
    view.setPromptHistory(self.promptHistory(session))
    view.sessionIdentity = ChatSessionIdentity(providerId: session.providerId,
      sessionId: session.sessionId, location: session.location, context: session.context,
      providerName: provider.source, sessionName: session.title)
    view.setMessages(@[])
    view.parentSessionId = ""
    view.parentTitle = ""
    view.subagents = @[]
    view.setCommands(@[])
    view.setUsage(ChatUsage())
    view.setActivity(ChatActivityUnknown)
    view.setCancelAvailable(CancelTurn in provider.capabilities)
    self.setPromptSubmission(view, false)
    view.setPresentationStatus(ChatLoading, "Loading session...")
    let binding = SessionBinding(view: view, provider: provider, session: session,
      active: true, queuedUpdates: @[])
    self.bindings.add binding
    binding.subscription = provider.onUpdate.subscribe(
      proc(update: AgentChatUpdate) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          self.receiveUpdate(binding, update))
    if provider.attachSessionImpl != nil:
      provider.attachSessionImpl(provider, session)
    if ForkSession in provider.capabilities and provider.forkSessionImpl != nil:
      view.onForkRequested = proc(v: ChatHistoryView, messageIndex: int,
          message: ChatMessage) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          asyncSpawn self.forkSessionAsync(v, message)
    else:
      view.onForkRequested = nil
    if RestoreCheckpoint in provider.capabilities and
        provider.restoreCheckpointImpl != nil:
      view.onRestoreCheckpointRequested = proc(v: ChatHistoryView,
          messageIndex: int, message: ChatMessage) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          asyncSpawn self.restoreCheckpointAsync(v, message)
    else:
      view.onRestoreCheckpointRequested = nil
    asyncSpawn self.requestSnapshot(binding, false)

  proc restorePendingSessions(self: AgentChatService, provider: AgentChatProvider) =
    prof("agentChat.restorePendingSessions")
    if not provider.available or
        (provider.requiresStart and not provider.started and not provider.autoStart):
      return
    var pending: seq[ChatHistoryView]
    for view in self.pendingRestores.values:
      if view.sessionIdentity.providerId == provider.instanceId:
        pending.add view
    if pending.len == 0:
      return
    if provider.requiresStart:
      provider.started = true
    for view in pending:
      let saved = view.sessionIdentity
      self.openSession(view, AgentChatSessionRef(providerId: saved.providerId,
        sessionId: saved.sessionId, title: saved.sessionName,
        location: saved.location, context: saved.context))

  proc routeSession(self: AgentChatService, view: ChatHistoryView, entryId: string) =
    let reference = self.sessionRefFor(view, entryId)
    if reference.isNone:
      log lvlError, "Selected agent chat session is no longer available"
      view.setPresentationStatus(ChatFailed, "Selected session is no longer available.")
      return
    self.openSession(view, reference.get)

  proc submitPrompt(self: AgentChatService, view: ChatHistoryView,
      prompt: ChatPrompt) =
    for binding in self.bindings:
      if binding.view == view and binding.active:
        if binding.provider.unsupportedAttachment(prompt):
          view.restorePrompt(prompt)
          view.setPresentationStatus(ChatFailed,
            "This agent does not accept the attached content.")
          return
        asyncSpawn self.submitPromptAsync(binding, prompt)
        return
    view.restorePrompt(prompt)
    view.setPresentationStatus(ChatDisconnected, "No session is open.")

  proc setPromptSubmission(self: AgentChatService, view: ChatHistoryView,
      available: bool) =
    if not available:
      view.onPromptSubmitted = nil
      view.setAttachmentPolicy(ChatAttachmentPolicy())
      return
    view.onPromptSubmitted = proc(v: ChatHistoryView, prompt: ChatPrompt)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.submitPrompt(v, prompt)

  proc setModelAsync(self: AgentChatService, binding: SessionBinding,
      modelId: string): Future[void] {.async: (raises: []).} =
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Changing the model failed"))
    try:
      result = await binding.provider.setModel(binding.session, modelId)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if result.isErr and binding.active:
      binding.view.setPresentationStatus(ChatFailed, result.error.message)

  proc setConfigAsync(self: AgentChatService, binding: SessionBinding,
      configId, value: string, mode: bool): Future[void] {.async: (raises: []).} =
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Changing the option failed"))
    try:
      if mode:
        result = await binding.provider.setMode(binding.session, value)
      else:
        result = await binding.provider.setConfigOption(binding.session, configId, value)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if result.isErr and binding.active:
      binding.view.setPresentationStatus(ChatFailed, result.error.message)

  proc cancelTurnAsync(self: AgentChatService,
      binding: SessionBinding): Future[void] {.async: (raises: []).}
  proc respondToInteractionAsync(self: AgentChatService, binding: SessionBinding,
      messageId, blockId: string, response: ChatInteractionResponse):
      Future[void] {.async: (raises: []).}
  proc createSessionAsync(self: AgentChatService, creation: SessionCreation,
      location: string): Future[void]
      {.async: (raises: []).}

  proc startSessionCreation(self: AgentChatService, view: ChatHistoryView,
      providerId, location: string) =
    if view == nil:
      log lvlError, "Cannot create a session without a chat view"
      return
    if self.creations.hasKey(view.id2):
      return
    let provider = self.findProvider(providerId)
    if provider == nil or not provider.available or
        (provider.requiresStart and not provider.started) or
        CreateSession notin provider.capabilities or provider.createSessionImpl == nil:
      view.setSessionCreationStatus(false, "Session creation is not available for this provider.")
      return
    let creation = SessionCreation(view: view, provider: provider, active: true)
    self.creations[view.id2] = creation
    view.setSessionCreationStatus(true)
    asyncSpawn self.createSessionAsync(creation, location)

  proc setupChatView(self: AgentChatService, view: ChatHistoryView) =
    for binding in self.bindings:
      if binding.view == view and binding.active:
        return
    if view notin self.views:
      self.views.add view
    view.managedByAgentChat = true
    view.onRendered = proc(v: ChatHistoryView) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.connectionViewRendered(v)
    view.onConnectionInteractionResponded = proc(v: ChatHistoryView,
        messageId, blockId: string, response: ChatInteractionResponse) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        asyncSpawn self.respondToConnectionAsync(v, messageId, blockId, response)
    view.setCancelAvailable(false)
    self.setPromptSubmission(view, false)
    view.setPresentationStatus(ChatDisconnected, "Choose a session to begin.")
    view.onSessionsRequested = proc(v: ChatHistoryView, loadMore: bool)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.refreshSessions(v, loadMore)
    view.onProviderSessionsRequested = proc(v: ChatHistoryView, providerId: string)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.refreshProviderSessions(v, providerId)
    view.onSessionProviderStartRequested = proc(v: ChatHistoryView, providerId: string)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        let provider = self.findProvider(providerId)
        if provider == nil or not provider.available or not provider.requiresStart:
          log lvlError, "Cannot start unknown or unavailable agent chat provider: ", providerId
          return
        provider.started = true
        var lists: seq[ChatHistoryView]
        for state in self.sessionLists.values:
          lists.add state.view
        for list in lists:
          self.refreshSessions(list, false)
    view.onSessionListClosed = proc(v: ChatHistoryView) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        if self.pendingRestores.hasKey(v.id2):
          let saved = v.sessionIdentity
          let provider = self.findProvider(saved.providerId)
          if provider != nil and provider.available and
              (not provider.requiresStart or provider.started):
            self.openSession(v, AgentChatSessionRef(providerId: saved.providerId,
              sessionId: saved.sessionId, title: saved.sessionName,
              location: saved.location, context: saved.context))
    view.onSessionSelected = proc(v: ChatHistoryView, entryId: string)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.routeSession(v, entryId)
    view.onOpenSessionRequested = proc(v: ChatHistoryView, sessionId: string)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        var current: SessionBinding
        for binding in self.bindings:
          if binding.view == v and binding.active:
            current = binding
            break
        if current != nil:
          var target = current.session
          target.sessionId = sessionId
          self.openSession(v, target)
    view.onSessionCreateRequested = proc(v: ChatHistoryView, providerId, location: string)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.startSessionCreation(v, providerId, location)
    view.onSessionCreateCancelled = proc(v: ChatHistoryView) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        self.cancelCreation(v)
    view.onCancelRequested = proc(v: ChatHistoryView) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        for binding in self.bindings:
          if binding.view == v and binding.active:
            asyncSpawn self.cancelTurnAsync(binding)
            break
    view.onModelSelected = proc(v: ChatHistoryView, modelId: string) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        for binding in self.bindings:
          if binding.view == v and binding.active and v.parentSessionId.len == 0:
            asyncSpawn self.setModelAsync(binding, modelId)
            break
    view.onConfigSelected = proc(v: ChatHistoryView, configId, value: string) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        for binding in self.bindings:
          if binding.view == v and binding.active and v.parentSessionId.len == 0:
            asyncSpawn self.setConfigAsync(binding, configId, value, false)
            break
    view.onModeSelected = proc(v: ChatHistoryView, modeId: string) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        for binding in self.bindings:
          if binding.view == v and binding.active and v.parentSessionId.len == 0:
            asyncSpawn self.setConfigAsync(binding, "", modeId, true)
            break
    view.onInteractionResponded = proc(v: ChatHistoryView, messageId, blockId: string,
        response: ChatInteractionResponse) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        for binding in self.bindings:
          if binding.view == v and binding.active:
            asyncSpawn self.respondToInteractionAsync(binding, messageId, blockId, response)
            break
    view.closeImpl = proc(base: View) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        let closed = base.ChatHistoryView
        self.unbindView(closed)
        self.views.keepItIf(it != closed)
        if self.interactionView == closed:
          self.interactionView = nil
          for candidate in self.views:
            candidate.markDirty()
    if view.sessionIdentity.providerId.len == 0:
      view.showSessionList()
    else:
      let saved = view.sessionIdentity
      view.setPromptHistory(self.promptHistory(AgentChatSessionRef(
        providerId: saved.providerId, sessionId: saved.sessionId,
        location: saved.location, context: saved.context)))
      let provider = self.findProvider(saved.providerId)
      if provider == nil or not provider.available or
          (provider.requiresStart and not provider.started and not provider.autoStart):
        self.pendingRestores[view.id2] = view
        view.setPresentationStatus(ChatDisconnected,
          if provider != nil and provider.available:
            "Start the session provider from the session list."
          else: "The saved session provider is unavailable.")
      else:
        if provider.requiresStart:
          provider.started = true
        self.openSession(view, AgentChatSessionRef(providerId: saved.providerId,
          sessionId: saved.sessionId, title: saved.sessionName, location: saved.location, context: saved.context))

  proc submitPromptAsync(self: AgentChatService, binding: SessionBinding,
      prompt: ChatPrompt) {.async: (raises: []).} =
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Prompt submission failed"))
    try:
      result = await binding.provider.sendPrompt(binding.session, prompt)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if not binding.active:
      return
    if result.isErr:
      if result.error.code notin ["timeout", "untracked-turn"]:
        binding.view.restorePrompt(prompt)
      if result.error.code == "disconnected":
        binding.view.onPromptSubmitted = nil
      binding.view.setPresentationStatus(
        if result.error.code == "disconnected": ChatDisconnected else: ChatFailed,
        result.error.message)

  proc cancelTurnAsync(self: AgentChatService, binding: SessionBinding)
      {.async: (raises: []).} =
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Cancellation failed"))
    try:
      result = await binding.provider.cancelTurn(binding.session)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if result.isErr and binding.active:
      binding.view.setPresentationStatus(ChatFailed, result.error.message)

  proc respondToInteractionAsync(self: AgentChatService, binding: SessionBinding,
      messageId, blockId: string, response: ChatInteractionResponse)
      {.async: (raises: []).} =
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Interaction response failed"))
    try:
      result = await binding.provider.respondToInteraction(binding.session,
        messageId, blockId, response)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if result.isErr and binding.active:
      binding.view.setPresentationStatus(ChatFailed, result.error.message)

  proc forkSessionAsync(self: AgentChatService, view: ChatHistoryView,
      message: ChatMessage) {.async: (raises: []).} =
    var binding: SessionBinding
    for candidate in self.bindings:
      if candidate.view == view and candidate.active:
        binding = candidate
        break
    if binding == nil or ForkSession notin binding.provider.capabilities or
        message.checkpointId.len == 0 or
        binding.provider.forkSessionImpl == nil:
      view.setPresentationStatus(ChatFailed, "This session cannot be forked here.")
      return
    var result = Result[AgentChatSession, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Fork failed"))
    try:
      result = await binding.provider.forkSessionImpl(binding.provider,
        binding.session, message.checkpointId)
    except CatchableError as error:
      result = Result[AgentChatSession, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if not binding.active:
      return
    if result.isErr:
      view.setPresentationStatus(ChatFailed, result.error.message)
      return
    let session = result.value
    self.openSession(view, AgentChatSessionRef(providerId: binding.provider.instanceId,
      sessionId: session.id, title: session.title, location: session.location, context: session.context))

  proc restoreCheckpointAsync(self: AgentChatService, view: ChatHistoryView,
      message: ChatMessage) {.async: (raises: []).} =
    var binding: SessionBinding
    for candidate in self.bindings:
      if candidate.view == view and candidate.active:
        binding = candidate
        break
    if binding == nil or RestoreCheckpoint notin binding.provider.capabilities or
        message.checkpointId.len == 0 or
        binding.provider.restoreCheckpointImpl == nil:
      view.setPresentationStatus(ChatFailed, "This session cannot restore that checkpoint.")
      return
    var result = Result[void, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Checkpoint restore failed"))
    try:
      result = await binding.provider.restoreCheckpointImpl(binding.provider,
        binding.session, message.checkpointId)
    except CatchableError as error:
      result = Result[void, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if not binding.active:
      return
    if result.isErr:
      view.setPresentationStatus(ChatFailed, result.error.message)
    elif binding.active:
      binding.snapshotReady = false
      asyncSpawn self.requestSnapshot(binding, true)

  proc registerProviderImpl(self: AgentChatService,
      provider: AgentChatProvider): bool =
    if provider == nil or provider.instanceId.len == 0 or provider.source.len == 0:
      log lvlError, "Cannot register agent chat provider without an instance ID and source"
      return false
    if self.findProvider(provider.instanceId) != nil:
      log lvlError, "Duplicate agent chat provider instance ID: ", provider.instanceId
      return false
    provider.onUpdate = initEvent[AgentChatUpdate]()
    provider.onConnectionUpdate = initEvent[AgentChatUpdate]()
    self.providers.add provider
    self.connectionSubscriptions[provider.instanceId] =
      provider.onConnectionUpdate.subscribe(proc(update: AgentChatUpdate) =
        {.cast(gcsafe).}:
          self.receiveConnectionUpdate(provider, update))
    var lists: seq[ChatHistoryView]
    for state in self.sessionLists.values:
      lists.add state.view
    for view in lists:
      self.refreshSessions(view, false)
    self.restorePendingSessions(provider)
    true

  proc unregisterProviderImpl(self: AgentChatService, instanceId: string): bool =
    let provider = self.findProvider(instanceId)
    if provider == nil:
      log lvlError, "Cannot unregister unknown agent chat provider: ", instanceId
      return false
    var creatingViews: seq[ChatHistoryView]
    for creation in self.creations.values:
      if creation.provider == provider:
        creatingViews.add creation.view
    for view in creatingViews:
      self.cancelCreation(view)
      view.setSessionCreationStatus(false, "The session provider was unregistered.")
    var index = 0
    while index < self.bindings.len:
      let binding = self.bindings[index]
      if binding.provider == provider:
        binding.view.setCancelAvailable(false)
        binding.view.setPresentationStatus(ChatDisconnected,
          "The session provider was unregistered.")
        binding.view.setActivity(ChatActivityUnknown)
        self.unbindView(binding.view)
        self.pendingRestores[binding.view.id2] = binding.view
      else:
        inc index
    if provider.shutdownImpl != nil:
      provider.shutdownImpl(provider)
    if self.connectionSubscriptions.hasKey(instanceId):
      provider.onConnectionUpdate.unsubscribe(self.connectionSubscriptions[instanceId])
      self.connectionSubscriptions.del(instanceId)
    self.connectionInteractions.keepItIf(it.provider != provider)
    self.syncConnectionInteractions()
    self.providers.keepItIf(it != provider)
    var lists: seq[ChatHistoryView]
    for state in self.sessionLists.values:
      lists.add state.view
    for view in lists:
      self.refreshSessions(view, false)
    true

  proc agentChatRegisterProvider(provider: AgentChatProvider): bool =
    let service = getAgentChatService()
    if service == nil:
      log lvlError, "Agent chat service has not been initialized"
      return false
    service.registerProviderImpl(provider)

  proc agentChatUnregisterProvider(instanceId: string): bool =
    let service = getAgentChatService()
    if service == nil:
      log lvlError, "Agent chat service has not been initialized"
      return false
    service.unregisterProviderImpl(instanceId)

  proc agentChatProviderChanged(provider: AgentChatProvider) =
    let service = getAgentChatService()
    if service == nil or provider == nil or service.findProvider(provider.instanceId) != provider:
      return
    service.restorePendingSessions(provider)
    var lists: seq[ChatHistoryView]
    for state in service.sessionLists.values:
      lists.add state.view
    for view in lists:
      service.refreshSessions(view, false)

  proc agentChatCreateSession(view: ChatHistoryView, providerId,
      location: string) =
    let service = getAgentChatService()
    if service == nil:
      log lvlError, "Agent chat service has not been initialized"
      return
    service.startSessionCreation(view, providerId, location)

  proc createSessionAsync(self: AgentChatService, creation: SessionCreation,
      location: string) {.async: (raises: []).} =
    let provider = creation.provider
    let view = creation.view
    var result = Result[AgentChatSession, AgentChatError].err(
      AgentChatError(code: "provider-error", message: "Session creation failed"))
    try:
      result = await provider.createSession(location)
    except CatchableError as error:
      result = Result[AgentChatSession, AgentChatError].err(
        AgentChatError(code: "provider-exception", message: error.msg))
    if not creation.active:
      if result.isOk:
        log lvlInfo, "Session created after the view stopped waiting; refresh the session list."
      return
    self.creations.del(view.id2)
    if result.isErr:
      view.setSessionCreationStatus(false, result.error.message &
        " If the request reached the provider, refresh the list before retrying.")
      return
    let session = result.value
    if session.id.len == 0:
      view.setSessionCreationStatus(false, "Provider returned an invalid session ID.")
      return
    view.showConversation()
    self.openSession(view, AgentChatSessionRef(providerId: provider.instanceId,
      sessionId: session.id, title: session.title, location: session.location, context: session.context))

  proc agentChatOpen(slot: string) =
    let service = getAgentChatService()
    if service == nil:
      log lvlError, "Agent chat service has not been initialized"
      return
    let currentWorkspace = getService(Workspace)
    if currentWorkspace.isSome:
      service.defaultLocation = currentWorkspace.get.getWorkspacePath()
    let view = ChatHistoryView.new()
    service.setupChatView(view)
    getServiceChecked(LayoutService).addView(view, slot = slot, focus = true)

  include generated/agent_chat_commands

  proc init_module_agent_chat*() {.cdecl, exportc, dynlib.} =
    let self = AgentChatService(
      providers: @[],
      bindings: @[],
      sessionLists: initTable[int32, SessionRefresh](),
      creations: initTable[int32, SessionCreation](),
      pendingRestores: initTable[int32, ChatHistoryView](),
      restoreListener: newId(),
      tickImpl: proc(base: Service) {.gcsafe, raises: [].} =
        let service = base.AgentChatService
        for provider in service.providers:
          if provider.available and provider.tickImpl != nil:
            provider.tickImpl(provider))
    {.cast(gcsafe).}:
      gAgentChatService = self
    getServices().addService("AgentChatService", self)
    for event in ["workspace/added", "workspace/removed"]:
      getServiceChecked(EventService).listen(self.restoreListener, event,
        proc(event, data: string) =
          let currentWorkspace = getService(Workspace)
          self.defaultLocation = if currentWorkspace.isSome:
            currentWorkspace.get.getWorkspacePath() else: ""
          for state in self.sessionLists.values:
            self.updateSessionList(state))
    self.registerPromptHistorySessionHandlers(getServiceChecked(EventService),
      getServiceChecked(SessionService))
    getServiceChecked(EventService).listen(self.restoreListener, "session/restored",
      proc(event, data: string) =
        let currentWorkspace = getService(Workspace)
        if currentWorkspace.isSome:
          self.defaultLocation = currentWorkspace.get.getWorkspacePath()
        for view in getServiceChecked(LayoutService).allViews:
          if view of ChatHistoryView and view.ChatHistoryView.managedByAgentChat:
            self.setupChatView(view.ChatHistoryView))
    registerCommands(getServiceChecked(CommandService))

  proc shutdown_module_agent_chat*() {.cdecl, exportc, dynlib.} =
    {.cast(gcsafe).}:
      if gAgentChatService != nil:
        getServiceChecked(EventService).stopListen(gAgentChatService.restoreListener)
        for creation in gAgentChatService.creations.values:
          creation.active = false
        gAgentChatService.creations.clear()
        for provider in gAgentChatService.providers:
          if provider.shutdownImpl != nil:
            provider.shutdownImpl(provider)
          if gAgentChatService.connectionSubscriptions.hasKey(provider.instanceId):
            provider.onConnectionUpdate.unsubscribe(
              gAgentChatService.connectionSubscriptions[provider.instanceId])
        for binding in gAgentChatService.bindings:
          binding.active = false
          binding.provider.onUpdate.unsubscribe(binding.subscription)
        gAgentChatService.providers.setLen(0)
        gAgentChatService.bindings.setLen(0)

