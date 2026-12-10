#use agent_chat chat_history
import std/[json, options, os, random, strutils, tables, times]
import results
import agent_chat, chat_history
import misc/custom_async

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}

type
  DemoStream = object
    messageId: string
    content: ChatBlock
    chunkInterval: float

  DemoConversation = ref object
    sessionId: string
    location: string
    messages: seq[ChatMessage]
    revision: uint64
    nextId: int
    attachedViews: int
    nextAutonomousUpdate: float
    activeStream: DemoStream
    streamOffset: int
    lastChunkAt: float
    queuedStreams: seq[DemoStream]
    pendingInteractions: seq[string]

  DemoChatProvider = ref object of AgentChatProvider
    conversation: DemoConversation
    conversations: Table[string, DemoConversation]
    nextSessionId: int
    rng: Rand

proc thinkingExamples(): array[5, ChatBlock] =
  [
    ChatBlock(kind: Text, title: "Considering the request", isThinking: true,
      text: "Breaking the request into smaller pieces and deciding what to show next."),
    ChatBlock(kind: Output, title: "Planning the response", isThinking: true,
      text: "1. Review the request\n2. Explore a possible solution\n3. Prepare a Markdown summary"),
    ChatBlock(kind: Output, title: "Simulating a workspace search", isThinking: true,
      text: "Demo search (no files are read):\n  src/example.nim: sample entry point\n  docs/example.md: sample documentation\nFound 2 illustrative matches."),
    ChatBlock(kind: Code, title: "Sketching an example", language: "nim", isThinking: true,
      text: "proc greet(name: string): string =\n  \"Hello, \" & name & \"!\"\n\necho greet(\"Nev\")"),
    ChatBlock(kind: Output, title: "Reviewing the result", isThinking: true,
      text: "Demo review:\n  [ok] Clear structure\n  [ok] Useful examples\n  [ok] Ready to summarize")
  ]
const
  markdownExamples = [
    """# A small Markdown tour

This is a **bold idea**, with *a little emphasis* and some `inline code`.

## A few useful ingredients

- Stable message identities
- Streamed text updates
- Collapsible thinking steps

> The work is finished. Expand the steps above to inspect the demo.

""",
    """## An example in Nim

Here's a short **code example**:

```nim
proc greeting(name: string): string =
  "Hello, " & name & "!"

echo greeting("Markdown")
```

### Try it in three steps

1. Copy the snippet.
2. Save it as `hello.nim`.
3. Run `nim r hello.nim`.

---

*This is sample content, not the result of executing code.*
""",
    """# Demo status report

| Feature | What to look for |
| --- | --- |
| Thinking | Different kinds of steps |
| Timing | Steps finish at different speeds |
| Completion | The run collapses automatically |

## Review checklist

- [x] Show intermediate work
- [x] Stream a final answer
- [ ] Expand the completed run to explore its steps

> **Tip:** Individual steps can also be expanded independently.

Nothing was executed or sent over the network; this is a local demo.
"""
  ]

{.push modrtl, gcsafe, raises: [].}
proc init_module_chat_demo_provider*() {.cdecl, exportc, dynlib.}
proc shutdown_module_chat_demo_provider*() {.cdecl, exportc, dynlib.}
{.pop.}

proc ready[T](value: T): AgentChatFuture[T] =
  toFuture(Result[T, AgentChatError].ok(value))

proc readyVoid(): AgentChatFuture[void] =
  toFuture(Result[void, AgentChatError].ok())

proc cloneMessages(messages: seq[ChatMessage]): seq[ChatMessage] =
  for message in messages:
    var copy = message
    copy.blocks = @[]
    for content in message.blocks:
      copy.blocks.add content
    result.add copy

proc nextIdentity(conversation: DemoConversation, prefix: string): string =
  inc conversation.nextId
  prefix & $conversation.nextId

proc conversationId(conversation: DemoConversation): string =
  if conversation.sessionId.len == 0: "demo-streaming-session" else: conversation.sessionId

proc findConversation(provider: DemoChatProvider, session: AgentChatSessionRef): DemoConversation =
  if session.sessionId == provider.conversation.conversationId:
    return provider.conversation
  provider.conversations.getOrDefault(session.sessionId)

proc publishMessage(provider: DemoChatProvider, conversation: DemoConversation, message: ChatMessage) =
  conversation.messages.add message
  inc conversation.revision
  provider.publishUpdate(AgentChatUpdate(
    sessionId: conversation.conversationId,
    revision: conversation.revision,
    kind: ChatMessageInserted,
    message: message))

proc activity(conversation: DemoConversation): ChatActivity =
  if conversation.activeStream.messageId.len > 0 or conversation.queuedStreams.len > 0 or
      conversation.pendingInteractions.len > 0:
    ChatActivityActive
  else:
    ChatActivityIdle

proc publishActivity(provider: DemoChatProvider, conversation: DemoConversation, activity: ChatActivity) =
  inc conversation.revision
  provider.publishUpdate(AgentChatUpdate(
    sessionId: conversation.conversationId,
    revision: conversation.revision,
    kind: ChatActivityUpdated,
    activity: activity))

proc startNextStream(provider: DemoChatProvider, conversation: DemoConversation,
    now: float = epochTime()) =
  if conversation.activeStream.messageId.len == 0 and
      conversation.queuedStreams.len > 0:
    conversation.activeStream = conversation.queuedStreams[0]
    conversation.queuedStreams.delete(0)
    conversation.streamOffset = 0
    conversation.lastChunkAt = now
    var content = conversation.activeStream.content
    if content.isThinking:
      content.stepStatus = StepPending
      content.startedAt = now
      conversation.activeStream.content = content
    content.text = ""
    provider.publishMessage(conversation, ChatMessage(
      id: conversation.activeStream.messageId, role: Assistant,
      author: "Demo Agent", blocks: @[content]))

proc queueAssistant(provider: DemoChatProvider, text: string,
    selected: DemoConversation = nil, content = ChatBlock(kind: Text),
    duration: float = 0) =
  let conversation = if selected == nil: provider.conversation else: selected
  let wasIdle = conversation.activity == ChatActivityIdle
  let messageId = conversation.nextIdentity("demo-assistant-")
  var content = content
  content.id = messageId & "-text"
  content.text = text
  conversation.queuedStreams.add DemoStream(
    messageId: messageId, content: content,
    chunkInterval: if duration > 0: duration / max(1, (text.len + 4) div 5).float else: 0.06)
  if wasIdle:
    provider.publishActivity(conversation, ChatActivityActive)
    provider.startNextStream(conversation)

proc publishStreamContent(provider: DemoChatProvider, conversation: DemoConversation,
    now: float, status = StepPending) =
  let stream = conversation.activeStream
  var content = stream.content
  content.text = content.text[0 ..< conversation.streamOffset]
  if content.isThinking:
    content.stepStatus = status
    if status in {StepCompleted, StepFailed}:
      content.finishedAt = now
  for message in conversation.messages.mitems:
    if message.id == stream.messageId:
      for existing in message.blocks.mitems:
        if existing.id == content.id:
          existing = content
          inc conversation.revision
          provider.publishUpdate(AgentChatUpdate(
            sessionId: conversation.conversationId,
            revision: conversation.revision,
            kind: ChatBlockUpdated,
            messageId: message.id,
            blockId: content.id,
            content: content))
          return

proc nextUtf8Offset(text: string, offset, maxBytes: int): int =
  result = min(text.len, offset + maxBytes)
  while result < text.len and (ord(text[result]) and 0xC0) == 0x80:
    inc result

proc publishStatus(provider: DemoChatProvider, conversation: DemoConversation, status: string) =
  inc conversation.revision
  provider.publishUpdate(AgentChatUpdate(
    sessionId: conversation.conversationId,
    revision: conversation.revision,
    kind: ChatStatusUpdated,
    status: status))

proc listSessions(provider: AgentChatProvider, cursor: string,
    limit: int): AgentChatFuture[AgentChatSessionPage] =
  let demo = provider.DemoChatProvider
  var page = AgentChatSessionPage(sessions: @[
    AgentChatSession(id: "demo-streaming-session", title: "Streaming demo",
      status: "live", location: "demo://local")])
  for conversation in demo.conversations.values:
    page.sessions.add AgentChatSession(id: conversation.sessionId,
      title: "Demo " & conversation.sessionId, status: "live", location: conversation.location)
  ready(page)

proc createSession(provider: AgentChatProvider, location: string): AgentChatFuture[AgentChatSession] =
  if location.len == 0 or not location.isAbsolute:
    return toFuture(Result[AgentChatSession, AgentChatError].err(
      AgentChatError(code: "invalid-location", message: "Demo requires an absolute working directory.")))
  let demo = provider.DemoChatProvider
  inc demo.nextSessionId
  let id = "demo-session-" & $demo.nextSessionId
  demo.conversations[id] = DemoConversation(sessionId: id, location: location)
  ready(AgentChatSession(id: id, title: "Demo " & id, status: "live", location: location))

proc loadSession(provider: AgentChatProvider,
    session: AgentChatSessionRef): AgentChatFuture[AgentChatSnapshot] =
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation == nil:
    return toFuture(Result[AgentChatSnapshot, AgentChatError].err(
      AgentChatError(code: "not-found", message: "Demo session not found.")))
  ready(AgentChatSnapshot(messages: cloneMessages(conversation.messages),
    revision: conversation.revision, activity: conversation.activity))

proc addDemoInteraction(provider: DemoChatProvider, conversation: DemoConversation, form: bool) =
  let id = conversation.nextIdentity("demo-interaction-")
  var content = ChatBlock(id: id & "-block", kind: Interaction, overlay: true,
    allowReject: true, allowCancel: true)
  if form:
    content.isForm = true
    content.title = "Demo Agent: form"
    content.text = "Choose how the demo should proceed. No work will be performed."
    content.formFields = @[
      ChatFormField(id: "name", label: "Project name", kind: FormText,
        required: true, minLength: some(1), defaultValue: %"Example"),
      ChatFormField(id: "strategy", label: "Strategy", kind: FormSelect, required: true,
        choices: @[ChatInteractionChoice(id: "small", label: "Small changes"),
          ChatInteractionChoice(id: "broad", label: "Broader changes")]),
      ChatFormField(id: "tests", label: "Include tests", kind: FormBoolean,
        required: true, defaultValue: %true),
      ChatFormField(id: "iterations", label: "Iterations", kind: FormInteger,
        minimum: some(1.0), maximum: some(10.0)),
      ChatFormField(id: "confidence", label: "Confidence", kind: FormNumber,
        minimum: some(0.0), maximum: some(1.0), defaultValue: %0.75),
      ChatFormField(id: "topics", label: "Topics", kind: FormMultiSelect,
        choices: @[ChatInteractionChoice(id: "ui", label: "UI"),
          ChatInteractionChoice(id: "docs", label: "Documentation")])]
  else:
    content.title = "Demo Agent: permission"
    content.text = "Allow the simulated operation? Nothing will be executed."
    content.allowReject = false
    content.choices = @[ChatInteractionChoice(id: "allow", label: "Allow once"),
      ChatInteractionChoice(id: "deny", label: "Reject")]
  conversation.pendingInteractions.add id
  provider.publishMessage(conversation, ChatMessage(id: id, role: System,
    author: "Demo Agent", blocks: @[content]))

proc removeDemoInteraction(provider: DemoChatProvider, conversation: DemoConversation, id: string) =
  for index, pending in conversation.pendingInteractions:
    if pending == id:
      conversation.pendingInteractions.delete(index)
      break
  for index, message in conversation.messages:
    if message.id == id:
      conversation.messages.delete(index)
      inc conversation.revision
      provider.publishUpdate(AgentChatUpdate(sessionId: conversation.conversationId,
        revision: conversation.revision, kind: ChatMessageRemoved, messageId: id))
      break

proc sendPrompt(provider: AgentChatProvider, session: AgentChatSessionRef,
    typedPrompt: ChatPrompt): AgentChatFuture[void] =
  if typedPrompt.hasAttachments:
    return toFuture(Result[void, AgentChatError].err(AgentChatError(
      code: "unsupported-attachment", message: "The demo provider does not accept attachments.")))
  let prompt = typedPrompt.plainText
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation == nil:
    return toFuture(Result[void, AgentChatError].err(
      AgentChatError(code: "not-found", message: "Demo session not found.")))
  let messageId = conversation.nextIdentity("demo-user-")
  demo.publishMessage(conversation, ChatMessage(id: messageId, role: User, author: "You",
    blocks: @[ChatBlock(id: messageId & "-text", kind: Text, text: prompt)]))
  let command = prompt.strip().toLowerAscii()
  if command in ["/form", "/permission", "/interactions"]:
    let wasIdle = conversation.activity == ChatActivityIdle
    if command in ["/form", "/interactions"]:
      demo.addDemoInteraction(conversation, true)
    if command in ["/permission", "/interactions"]:
      demo.addDemoInteraction(conversation, false)
    if wasIdle:
      demo.publishActivity(conversation, ChatActivityActive)
    demo.publishStatus(conversation, "Demo is waiting for a response.")
    return readyVoid()
  let thinkingExamples = thinkingExamples()
  for i in 0 ..< demo.rng.rand(2 .. 6):
    let content = thinkingExamples[demo.rng.rand(thinkingExamples.high)]
    demo.queueAssistant(content.text, conversation, content,
      duration = demo.rng.rand(800 .. 3200).float / 1000)
  demo.queueAssistant(markdownExamples[demo.rng.rand(markdownExamples.high)], conversation)
  readyVoid()

proc cancelTurn(provider: AgentChatProvider,
    session: AgentChatSessionRef): AgentChatFuture[void] =
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation == nil:
    return toFuture(Result[void, AgentChatError].err(
      AgentChatError(code: "not-found", message: "Demo session not found.")))
  let wasActive = conversation.activity == ChatActivityActive
  if conversation.activeStream.messageId.len > 0:
    demo.publishStreamContent(conversation, epochTime(), StepFailed)
  conversation.activeStream = DemoStream()
  conversation.streamOffset = 0
  conversation.queuedStreams.setLen(0)
  while conversation.pendingInteractions.len > 0:
    demo.removeDemoInteraction(conversation, conversation.pendingInteractions[0])
  if wasActive:
    demo.publishActivity(conversation, ChatActivityIdle)
  demo.publishStatus(conversation, "Demo turn cancelled.")
  readyVoid()

proc respondToInteraction(provider: AgentChatProvider, session: AgentChatSessionRef,
    messageId, blockId: string, response: ChatInteractionResponse): AgentChatFuture[void] =
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation == nil:
    return toFuture(Result[void, AgentChatError].err(
      AgentChatError(code: "not-found", message: "Demo session not found.")))
  var content: ChatBlock
  var found = false
  if messageId in conversation.pendingInteractions:
    for message in conversation.messages:
      if message.id == messageId:
        for item in message.blocks:
          if item.id == blockId:
            content = item
            found = true
            break
  if not found:
    return toFuture(Result[void, AgentChatError].err(
      AgentChatError(code: "unknown-interaction", message: "Demo request is no longer available.")))
  var valid = false
  if response.rejected or response.cancelled:
    valid = response.rejected != response.cancelled and response.formValues == nil and
      response.choiceId.len == 0 and response.freeform.len == 0
  elif content.isForm:
    valid = response.formValues != nil and response.choiceId.len == 0 and
      response.freeform.len == 0 and validateChatForm(content.formFields, response.formValues).len == 0
  else:
    valid = response.formValues == nil and response.freeform.len == 0
    var foundChoice = false
    for choice in content.choices:
      if choice.id == response.choiceId:
        foundChoice = true
    valid = valid and foundChoice
  if not valid:
    return toFuture(Result[void, AgentChatError].err(
      AgentChatError(code: "invalid-response", message: "Invalid demo interaction response.")))
  demo.removeDemoInteraction(conversation, messageId)
  if conversation.activity == ChatActivityIdle:
    demo.publishActivity(conversation, ChatActivityIdle)
  demo.publishStatus(conversation,
    if conversation.pendingInteractions.len > 0: "Demo is waiting for a response."
    else: "Demo response received.")
  readyVoid()

proc attachSession(provider: AgentChatProvider, session: AgentChatSessionRef) =
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation != nil:
    inc conversation.attachedViews
    if conversation.attachedViews == 1:
      conversation.nextAutonomousUpdate = epochTime() + 2.0

proc detachSession(provider: AgentChatProvider, session: AgentChatSessionRef) =
  let demo = provider.DemoChatProvider
  let conversation = demo.findConversation(session)
  if conversation != nil:
    conversation.attachedViews = max(0, conversation.attachedViews - 1)

proc tickConversation(demo: DemoChatProvider, conversation: DemoConversation,
    now: float = epochTime()) =
  if conversation.attachedViews == 0:
    return

  demo.startNextStream(conversation, now)
  if conversation.activeStream.messageId.len == 0 and
      conversation.pendingInteractions.len == 0 and now >= conversation.nextAutonomousUpdate:
    demo.queueAssistant(
      "Live update: the demo provider is still connected and can stream changes.", conversation)
    conversation.nextAutonomousUpdate = now + 12.0
    demo.startNextStream(conversation, now)

  if conversation.activeStream.messageId.len == 0 or
      now - conversation.lastChunkAt < conversation.activeStream.chunkInterval:
    return

  let stream = conversation.activeStream
  conversation.streamOffset = nextUtf8Offset(stream.content.text, conversation.streamOffset, 5)
  conversation.lastChunkAt = now
  let completed = conversation.streamOffset >= stream.content.text.len
  demo.publishStreamContent(conversation, now,
    if completed: StepCompleted else: StepPending)

  if completed:
    conversation.activeStream = DemoStream()
    conversation.nextAutonomousUpdate = now + 12.0
    if conversation.activity == ChatActivityIdle:
      demo.publishActivity(conversation, ChatActivityIdle)

proc tick(provider: AgentChatProvider) =
  let demo = provider.DemoChatProvider
  demo.tickConversation(demo.conversation)
  for conversation in demo.conversations.values:
    demo.tickConversation(conversation)

proc shutdown(provider: AgentChatProvider) =
  let demo = provider.DemoChatProvider
  demo.conversation.attachedViews = 0
  for conversation in demo.conversations.values:
    conversation.attachedViews = 0

when implModule:
  import misc/custom_logger

  logCategory "chat-demo-provider"

  var gDemoProvider: AgentChatProvider

  proc init_module_chat_demo_provider*() {.cdecl, exportc, dynlib.} =
    let conversation = DemoConversation(
      messages: @[
        ChatMessage(id: "demo-welcome-user", role: User, author: "You",
          blocks: @[ChatBlock(id: "demo-welcome-user-text", kind: Text,
            text: "Can I see live updates here?")]),
        ChatMessage(id: "demo-welcome-assistant", role: Assistant,
          author: "Demo Agent", blocks: @[
            ChatBlock(id: "demo-welcome-assistant-text", kind: Text,
              text: "Yes. This conversation is supplied by a separate provider. " &
                "Select it and watch new messages and streamed text arrive.")])
      ],
      revision: 1,
      queuedStreams: @[])
    let provider = DemoChatProvider(
      rng: initRand(),
      instanceId: "nev-demo",
      source: "Demo",
      available: true,
      capabilities: {ListSessions, CreateSession, LoadSession, SendPrompt, CancelTurn,
        RespondToInteraction},
      conversation: conversation,
      listSessionsImpl: listSessions,
      createSessionImpl: createSession,
      loadSessionImpl: loadSession,
      sendPromptImpl: sendPrompt,
      cancelTurnImpl: cancelTurn,
      respondToInteractionImpl: respondToInteraction,
      attachSessionImpl: attachSession,
      detachSessionImpl: detachSession,
      tickImpl: tick,
      shutdownImpl: shutdown)
    if not provider.registerProvider():
      log lvlError, "Failed to register the streaming demo chat provider"
      return
    {.cast(gcsafe).}:
      gDemoProvider = provider

  proc shutdown_module_chat_demo_provider*() {.cdecl, exportc, dynlib.} =
    {.cast(gcsafe).}:
      if gDemoProvider != nil:
        discard gDemoProvider.instanceId.unregisterProvider()
        gDemoProvider = nil
